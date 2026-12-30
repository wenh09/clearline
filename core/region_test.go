package main

import (
	"context"
	"io"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

func TestRegionDataset(t *testing.T) {
	r, err := loadRegion()
	if err != nil {
		t.Fatal(err)
	}
	if len(r.prefixes) < 2400 || len(r.suffix) < 3000 || len(r.exact) == 0 {
		t.Fatal("incomplete snapshot")
	}
	for _, p := range r.prefixes {
		if !r.domestic(p.Addr()) {
			t.Fatal("prefix boundary not found")
		}
		if p.Bits() == 0 || p.Addr().IsMulticast() || p.Addr().IsPrivate() {
			t.Fatal("nonpublic prefix")
		}
	}
	for _, name := range []string{"qq.com", "www.baidu.com", "a.feishu.cn", "a.cn"} {
		if !r.localName(name) {
			t.Fatal(name)
		}
	}
	for _, name := range []string{"qq.com.example", "unknown.example", "www.google.com", "api.openai.com", "example.com", "www.anthropic.com"} {
		if r.localName(name) {
			t.Fatal(name)
		}
	}
	for _, invalid := range []string{"invalid", "192.0.2.0/24\n192.0.2.0/25", "2001:db8::/32\n192.0.2.0/24", "0.0.0.0/0"} {
		if _, err = parseRegion(invalid); err == nil {
			t.Fatal("accepted invalid dataset")
		}
	}
}

func regionFixture(t *testing.T) (*packetRouting, *packetTestTunnel, *packetTestTunnel, *packetTestTunnel) {
	t.Helper()
	r, remote, direct, dns := fullFixture(t)
	var err error
	r.policy, err = NewRoutingPolicy("full", nil, []string{"*.corp.example", "*.chatgpt.com", "*.openai.com", "*.anthropic.com"})
	if err != nil {
		t.Fatal(err)
	}
	r.policy.region, err = parseRegion("198.51.100.0/25\n2001:db8::/64\ndomain:cn\ndomain:china.example\nfull:one.example\ndomain:claude.ai")
	if err != nil {
		t.Fatal(err)
	}
	return r, remote, direct, dns
}

func TestRegionBothFamiliesAndDirectIPMedia(t *testing.T) {
	r, remote, direct, _ := regionFixture(t)
	for _, tc := range []struct {
		host   string
		direct bool
	}{
		{"198.51.100.0", true}, {"198.51.100.127", true}, {"198.51.100.128", false},
		{"::ffff:198.51.100.22", true}, {"2001:db8::1", true}, {"2001:db8:0:1::1", false},
		{"203.0.113.9", false}, {"192.0.2.50", false},
	} {
		for _, network := range []string{"tcp", "udp"} {
			before := len(direct.calls)
			through := len(remote.calls)
			c, err := r.dial(context.Background(), remote, network, net.JoinHostPort(tc.host, "3478"))
			if err != nil {
				t.Fatal(err)
			}
			c.Close()
			if (len(direct.calls) > before) != tc.direct || (len(remote.calls) > through) == tc.direct {
				t.Fatal(tc, network)
			}
		}
	}
	for _, v := range []struct{ host, route string }{
		{"one.example", "direct"}, {"a.one.example", "tunnel"}, {"v.China.Example.", "direct"},
		{"otherchina.example", "tunnel"}, {"call.example.cn", "direct"}, {"a.corp.example", "direct"},
		{"app.chatgpt.com", "tunnel"}, {"api.OPENAI.com.", "tunnel"}, {"api.anthropic.com", "tunnel"}, {"claude.ai", "tunnel"},
	} {
		if got := r.policy.Route(v.host); got != v.route {
			t.Fatal(v, got)
		}
	}
	count := len(direct.calls)
	c, err := r.dial(context.Background(), remote, "tcp", "198.51.100.2:853")
	if err != nil {
		t.Fatal(err)
	}
	c.Close()
	if len(direct.calls) != count {
		t.Fatal("DoT sent directly")
	}
}

func TestRegionDNSAndSharedCDN(t *testing.T) {
	r, remote, direct, dns := regionFixture(t)
	ctx := context.Background()
	lookup := func(name string, kind dnsmessage.Type) dnsmessage.Message {
		t.Helper()
		raw, err := r.dns(ctx, remote, splitQuestion(t, name, kind))
		var m dnsmessage.Message
		if err != nil || m.Unpack(raw) != nil || m.Header.ID != 321 {
			t.Fatal(name, err)
		}
		return m
	}
	for _, kind := range []dnsmessage.Type{dnsmessage.TypeA, dnsmessage.TypeAAAA} {
		ip := func(name string) netip.Addr {
			t.Helper()
			m := lookup(name, kind)
			if len(m.Answers) != 1 {
				t.Fatal(name)
			}
			if kind == dnsmessage.TypeA {
				return netip.AddrFrom4(m.Answers[0].Body.(*dnsmessage.AResource).A)
			}
			return netip.AddrFrom16(m.Answers[0].Body.(*dnsmessage.AAAAResource).AAAA)
		}
		localBefore, remoteBefore := len(dns.calls), len(remote.calls)
		localIP := ip("call.china.example")
		if len(dns.calls) != localBefore+1 || len(remote.calls) != remoteBefore || !r.policy.region.domestic(localIP) {
			t.Fatal("wrong domestic resolver")
		}
		protected := ip("api.openai.com")
		if len(dns.calls) != localBefore+1 || len(remote.calls) != remoteBefore+1 || protected == localIP {
			t.Fatal("forced address shared")
		}
		if name, ok := r.names.lookup(protected); !ok || name != "api.openai.com" {
			t.Fatal("lost protected identity")
		}
		for _, proto := range []string{"udp", "tcp"} {
			for _, dst := range []netip.Addr{localIP, protected} {
				c, err := r.dial(ctx, remote, proto, netip.AddrPortFrom(dst, 443).String())
				if err != nil {
					t.Fatal(err)
				}
				c.Close()
			}
			if remote.calls[len(remote.calls)-1] != proto+" api.openai.com:443" || direct.calls[len(direct.calls)-1] != proto+" "+netip.AddrPortFrom(localIP, 443).String() {
				t.Fatal("shared IP escaped routing")
			}
		}
	}
	for _, name := range []string{"api.openai.com", "call.china.example"} {
		if m := lookup(name, dnsmessage.TypeHTTPS); len(m.Answers) != 0 {
			t.Fatal("unfiltered address hints")
		}
	}
	before := len(dns.calls)
	lookup("unknown.example", dnsmessage.TypeA)
	remote.fail = true
	for _, name := range []string{"api.openai.com", "unknown.example"} {
		if _, err := r.dns(ctx, remote, splitQuestion(t, name, dnsmessage.TypeA)); err == nil || len(dns.calls) != before {
			t.Fatal("unprotected DNS fallback")
		}
	}
	before = len(direct.calls)
	if _, err := r.dial(ctx, remote, "udp", "203.0.113.9:3478"); err == nil || len(direct.calls) != before {
		t.Fatal("unprotected UDP fallback")
	}
}

func TestRegionProxyAndOverseasCDN(t *testing.T) {
	r, remote, direct, dns := regionFixture(t)
	p := &Proxy{policy: r.policy, tunnel: remote, direct: localProxyPath{r, remote}}
	dial := func(host string) {
		t.Helper()
		c, err := p.dial(context.Background(), host+":443")
		if err != nil {
			t.Fatal(err)
		}
		c.Close()
	}
	dial("call.china.example")
	if len(direct.calls) != 1 || len(remote.calls) != 0 || len(dns.calls) != 1 {
		t.Fatal("domestic proxy")
	}
	r.policy.region.prefixes = nil // The same resolver now returns an out-of-region IP.
	dial("call.china.example")
	if len(direct.calls) != 1 || len(remote.calls) != 1 || len(dns.calls) != 2 {
		t.Fatal("overseas exemption")
	}
	dial("call.corp.example")
	if len(direct.calls) != 2 || len(remote.calls) != 1 || len(dns.calls) != 3 {
		t.Fatal("explicit bypass")
	}
	dial("api.openai.com")
	if len(remote.calls) != 2 || len(dns.calls) != 3 {
		t.Fatal("mandatory route")
	}
}

func TestRegionCachedHTTPSProtection(t *testing.T) {
	r, remote, direct, dns := regionFixture(t)
	dst := netip.MustParseAddrPort("198.51.100.23:443")
	if !r.inspectHTTPS(dst) {
		t.Fatal("missing inspection")
	}
	a, b := net.Pipe()
	defer a.Close()
	hello := fixtureHello(t, "api.openai.com")
	go func() { defer b.Close(); b.Write(hello) }()
	c, rd, err := r.dialHTTPS(context.Background(), remote, a, dst)
	if err != nil {
		t.Fatal(err)
	}
	c.Close()
	data, err := io.ReadAll(rd)
	if err != nil || string(data) != string(hello) || len(remote.calls) != 1 || len(direct.calls)+len(dns.calls) != 0 {
		t.Fatal("cached HTTPS routed directly")
	}
}

type changingResolver struct {
	*packetTestTunnel
	changed func()
}

func (s changingResolver) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	s.changed()
	return s.packetTestTunnel.DialContext(ctx, network, address)
}
func TestRegionRetiredDNSResponse(t *testing.T) {
	r, remote, _, home := regionFixture(t)
	old := r.original
	old.path = changingResolver{home, r.networkChanged}
	next := &originalDNS{servers: []string{"192.0.2.80:53"}, path: splitViewDNS{vpn: true}, pathID: "new"}
	old.watch = &dnsWatch{active: old, next: time.Now().Add(time.Hour), load: func(context.Context) (*originalDNS, error) { return next, nil }}
	raw, err := r.dns(context.Background(), remote, splitQuestion(t, "meeting.china.example", dnsmessage.TypeA))
	var msg dnsmessage.Message
	if err != nil || msg.Unpack(raw) != nil || len(msg.Answers) != 2 || len(remote.calls) != 0 {
		t.Fatal("retired DNS used", err)
	}
	for _, answer := range msg.Answers {
		if !strings.HasPrefix(netip.AddrFrom4(answer.Body.(*dnsmessage.AResource).A).String(), "10.") {
			t.Fatal("wrong interface")
		}
	}
}
