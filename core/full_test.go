package main

import (
	"context"
	"net"
	"net/netip"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

func fullFixture(t *testing.T) (*packetRouting, *packetTestTunnel, *packetTestTunnel, *packetTestTunnel) {
	t.Helper()
	r, remote, direct := splitFixture(t)
	var err error
	r.policy, err = NewRoutingPolicy("full", nil, []string{"*.corp.example", "only.example", "*.local", "169.254/16", "192.0.2.0/25"})
	if err != nil {
		t.Fatal(err)
	}
	dns := &packetTestTunnel{}
	r.original = &originalDNS{servers: []string{"192.0.2.53:53"}, path: dns}
	return r, remote, direct, dns
}

func TestFullPolicy(t *testing.T) {
	r, _, _, _ := fullFixture(t)
	for _, name := range []string{"a.corp.example", "B.a.CORP.Example.", "only.example", "device.local", "192.0.2.10"} {
		if r.policy.Route(name) != "direct" {
			t.Fatal(name)
		}
	}
	for _, name := range []string{"corp.example", "othercorp.example", "sub.only.example", "remote.example", "192.0.2.200", "2001:db8::a"} {
		if r.policy.Route(name) != "tunnel" {
			t.Fatal(name)
		}
	}
	for _, v := range []string{"*", "*.", "192.0.2.0/0", "a*bc.example"} {
		if _, err := NewRoutingPolicy("full", nil, []string{v}); err == nil {
			t.Fatal("accepted invalid exception", v)
		}
	}
}
func TestFullSharedAddressAndNoFallback(t *testing.T) {
	r, remote, direct, local := fullFixture(t)
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	lookup := func(name string, kind dnsmessage.Type) netip.Addr {
		t.Helper()
		reply, err := r.dns(ctx, remote, splitQuestion(t, name, kind))
		if err != nil {
			t.Fatal(err)
		}
		var m dnsmessage.Message
		if err = m.Unpack(reply); err != nil || len(m.Answers) != 1 {
			t.Fatal(err)
		}
		if kind == dnsmessage.TypeA {
			return netip.AddrFrom4(m.Answers[0].Body.(*dnsmessage.AResource).A)
		}
		return netip.AddrFrom16(m.Answers[0].Body.(*dnsmessage.AAAAResource).AAAA)
	}
	for _, kind := range []dnsmessage.Type{dnsmessage.TypeA, dnsmessage.TypeAAAA} {
		allowed := lookup("service.corp.example", kind)
		public := lookup("remote.example", kind)
		if allowed == public || (!fakeIPv4.Contains(allowed) && !fakeIPv6.Contains(allowed)) {
			t.Fatal("lost hostname distinction")
		}
		r.original.answers.Delete(allowed)
		for _, network := range []string{"tcp", "udp"} {
			for _, dst := range []netip.Addr{allowed, public} {
				c, err := r.dial(ctx, remote, network, netip.AddrPortFrom(dst, 443).String())
				if err != nil {
					t.Fatal(err)
				}
				c.Close()
			}
			target := network + " " + net.JoinHostPort(public.String(), "443")
			if remote.calls[len(remote.calls)-1] != target || direct.calls[len(direct.calls)-1] != target {
				t.Fatal(remote.calls, direct.calls)
			}
		}
	}
	if len(local.calls) != 4 || len(direct.calls) != 4 || len(remote.calls) != 6 {
		t.Fatal(local.calls, direct.calls, remote.calls)
	}
	remote.fail = true
	if _, err := r.dns(ctx, remote, splitQuestion(t, "remote.example", dnsmessage.TypeA)); err == nil {
		t.Fatal("failed public query used local DNS")
	}
	if _, err := r.dial(ctx, remote, "tcp", "198.51.100.23:443"); err == nil {
		t.Fatal("direct fallback")
	}
	if len(local.calls) != 4 || len(direct.calls) != 4 {
		t.Fatal("leaked public traffic")
	}
	local.fail = true
	before := len(remote.calls)
	if _, err := r.dns(ctx, remote, splitQuestion(t, "service.corp.example", dnsmessage.TypeA)); err == nil || len(remote.calls) != before {
		t.Fatal("company DNS sent to server")
	}
}
func TestFullResolverCapture(t *testing.T) {
	list := originalServers("resolver #1\n nameserver[0] : 192.0.2.53\n nameserver[1] : 2001:db8::2\nresolver #2\n nameserver[0] : 203.0.113.53")
	if len(list) != 2 || list[0] != "192.0.2.53:53" || list[1] != "[2001:db8::2]:53" {
		t.Fatal(list)
	}
}

func TestFullResolverPrioritiesAndProbe(t *testing.T) {
	r, remote, _, _ := fullFixture(t)
	vpn := "resolver #1\n nameserver[0] : 192.0.2.53\n order : 5000\n"
	own := "resolver #2\n nameserver[0] : 198.18.0.2\n order : 1\n"
	owns := func(config string) bool { return r.ownsFullDNS(config, r.original) }
	if !owns(vpn+own) || owns(vpn) || owns(own+"resolver #3\n nameserver[0] : 203.0.113.53\n") || owns(own+"resolver #3\n nameserver[0] : 192.0.2.53\n order : 1\n") {
		t.Fatal("resolver validation")
	}
	seen := make(chan struct{}, 1)
	r.original.probes.Store("probe.example.", seen)
	if _, err := r.dns(context.Background(), remote, splitQuestion(t, "probe.example", dnsmessage.TypeA)); err != nil {
		t.Fatal(err)
	}
	select {
	case <-seen:
	default:
		t.Fatal("missing proof of actual tunneled lookup")
	}
}
