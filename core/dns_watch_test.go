package main

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"slices"
	"sync"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

func TestDefaultDNSAfterTunnelStarts(t *testing.T) {
	own := "resolver #1\n nameserver[0] : 198.18.0.2\n order : 1\n"
	scoped := "resolver #2\n domain : other.example\n nameserver[0] : 192.0.2.15\n"
	vpn := "resolver #3\n nameserver[0] : 192.0.2.53\n nameserver[1] : 2001:db8::53\n order : 5000\n"
	last := "DNS configuration (for scoped queries)\nresolver #1\n nameserver[0] : 203.0.113.53\n"
	for _, tc := range []struct {
		in   string
		want []string
	}{
		{own + scoped + vpn + last, []string{"192.0.2.53:53", "[2001:db8::53]:53"}},
		{own + scoped + last, nil},
		{own + "resolver #2\n nameserver[0] : 198.19.2.5\n", nil},
		{own + "resolver #2\n nameserver[0] : 192.0.2.5\n flags : Scoped, Request A records\n", nil},
	} {
		if got := originalServers(tc.in); !slices.Equal(got, tc.want) {
			t.Fatal(got)
		}
	}
}

func expireDNS(w *dnsWatch) { w.mu.Lock(); w.next = time.Time{}; w.mu.Unlock() }

func TestAllowlistDNSNetworkChanges(t *testing.T) {
	r, remote, direct, home := fullFixture(t)
	initial := r.original
	initial.pathID = "en0"
	vpnDNS := &packetTestTunnel{}
	vpn := &originalDNS{servers: []string{"192.0.2.88:53"}, path: vpnDNS, pathID: "utun3"}
	next := vpn
	var loadErr error
	calls := 0
	w := &dnsWatch{active: initial, load: func(context.Context) (*originalDNS, error) { calls++; return next, loadErr }}
	initial.watch = w
	w.next = time.Now().Add(time.Hour)
	query := splitQuestion(t, "app.corp.example", dnsmessage.TypeA)
	ctx := context.Background()
	resolve := func() {
		t.Helper()
		if _, err := r.dns(ctx, remote, query); err != nil {
			t.Fatal(err)
		}
	}
	resolve()
	synthetic := r.names.existingAddress("app.corp.example", false)
	if len(home.calls) != 1 || !synthetic.IsValid() {
		t.Fatal(home.calls)
	}
	expireDNS(w)
	// A cached synthetic address must re-resolve, even without a new OS query.
	dial := func() {
		t.Helper()
		c, err := r.dial(ctx, remote, "tcp", netip.AddrPortFrom(synthetic, 443).String())
		if err != nil {
			t.Fatal(err)
		}
		c.Close()
	}
	dial()
	if calls != 1 || len(vpnDNS.calls) != 1 || len(direct.calls) != 1 || len(home.calls) != 1 {
		t.Fatal("stale cached address", vpnDNS.calls)
	}
	// An unchanged refresh must not discard the current TTL.
	next = &originalDNS{path: vpnDNS, servers: vpn.servers, pathID: "utun3"}
	expireDNS(w)
	dial()
	if len(vpnDNS.calls) != 1 {
		t.Fatal("unnecessary DNS query")
	}
	// A recreated VPN may reuse the resolver IP on a new interface.
	newPath := &packetTestTunnel{}
	next = &originalDNS{path: newPath, servers: vpn.servers, pathID: "utun5"}
	expireDNS(w)
	dial()
	if len(newPath.calls) != 1 {
		t.Fatal("stale interface")
	}
	// A retired reply can only enter its own cache.
	vpn.answers.Store(synthetic, directAnswer{netip.MustParseAddr("203.0.113.79"), time.Now().Add(time.Minute)})
	dial()
	if direct.calls[len(direct.calls)-1] != "tcp 198.51.100.23:443" {
		t.Fatal("late reply was reused")
	}
	loadErr = errors.New("network switching")
	expireDNS(w)
	if _, err := r.dns(ctx, remote, query); err == nil || len(remote.calls) != 0 {
		t.Fatal("allowlisted name sent to tunnel")
	}
	before := calls
	if _, err := r.dns(ctx, remote, splitQuestion(t, "outside.example", dnsmessage.TypeA)); err != nil || calls != before || len(remote.calls) != 1 {
		t.Fatal("public DNS used original network")
	}
	next = &originalDNS{servers: initial.servers, path: home, pathID: "en0"}
	loadErr = nil
	expireDNS(w)
	resolve()
	if len(home.calls) != 2 {
		t.Fatal("home DNS not restored")
	}
}

func TestDNSProbeCoalesced(t *testing.T) {
	current := &originalDNS{servers: []string{"192.0.2.53:53"}, path: &packetTestTunnel{}}
	calls := 0
	current.watch = &dnsWatch{active: current, load: func(context.Context) (*originalDNS, error) { calls++; return current, nil }}
	var wg sync.WaitGroup
	for i := 0; i < 48; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			o, e := current.current(context.Background())
			if e != nil || o != current {
				t.Error(e)
			}
		}()
	}
	wg.Wait()
	if calls != 1 {
		t.Fatal("duplicate probes", calls)
	}
}

// A split-horizon DNS fixture: home returns NXDOMAIN, and the VPN gives an
// alias with private addresses. No machine settings or network calls involved.
type splitViewDNS struct{ vpn bool }

func (splitViewDNS) Close() {}
func (s splitViewDNS) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	if network != "udp" {
		return nil, errors.New("unexpected protocol")
	}
	a, b := net.Pipe()
	go func() {
		defer b.Close()
		buf := make([]byte, 1024)
		n, err := b.Read(buf)
		if err != nil {
			return
		}
		var m dnsmessage.Message
		if m.Unpack(buf[:n]) != nil || len(m.Questions) != 1 {
			return
		}
		q := m.Questions[0]
		m.Header.Response = true
		m.Header.RecursionAvailable = true
		h := dnsmessage.ResourceHeader{Name: q.Name, Class: q.Class, TTL: 60}
		if !s.vpn {
			m.Header.RCode = dnsmessage.RCodeNameError
			h.Type = dnsmessage.TypeSOA
			m.Authorities = []dnsmessage.Resource{{Header: h, Body: &dnsmessage.SOAResource{NS: dnsmessage.MustNewName("ns.example."), MBox: dnsmessage.MustNewName("admin.example."), MinTTL: 60}}}
		} else {
			alias := dnsmessage.MustNewName("backend.example.")
			h.Type = dnsmessage.TypeCNAME
			m.Answers = []dnsmessage.Resource{{Header: h, Body: &dnsmessage.CNAMEResource{CNAME: alias}}}
			h.Name = alias
			h.Type = dnsmessage.TypeA
			for _, id := range []byte{42, 43} {
				m.Answers = append(m.Answers, dnsmessage.Resource{Header: h, Body: &dnsmessage.AResource{A: [4]byte{10, 0, 0, id}}})
			}
		}
		if data, e := m.Pack(); e == nil {
			b.Write(data)
		}
	}()
	return a, nil
}

func TestPrivateZoneAppearsAfterVPNAttach(t *testing.T) {
	r, remote, _, _ := fullFixture(t)
	w := &dnsWatch{}
	vpn := false
	w.load = func(context.Context) (*originalDNS, error) {
		id := "en0"
		if vpn {
			id = "utun3"
		}
		return &originalDNS{pathID: id, servers: []string{"192.0.2.53:53"}, path: splitViewDNS{vpn: vpn}}, nil
	}
	r.original.watch = w
	for _, active := range []bool{false, true, false, true} {
		vpn = active
		expireDNS(w)
		data, err := r.dns(context.Background(), remote, splitQuestion(t, "portal.corp.example", dnsmessage.TypeA))
		if err != nil {
			t.Fatal(err)
		}
		var m dnsmessage.Message
		if e := m.Unpack(data); e != nil {
			t.Fatal(e)
		}
		if !vpn {
			if m.RCode != dnsmessage.RCodeNameError || len(m.Authorities) != 1 || m.Authorities[0].Header.TTL > 3 {
				t.Fatal("negative response persisted", m.RCode)
			}
			continue
		}
		if len(m.Answers) != 2 || m.RCode != dnsmessage.RCodeSuccess {
			t.Fatal("VPN did not resolve", m.RCode)
		}
		for _, rr := range m.Answers {
			if rr.Header.Name != m.Questions[0].Name || !netip.AddrFrom4(rr.Body.(*dnsmessage.AResource).A).IsPrivate() {
				t.Fatal("lost private route")
			}
		}
	}
	if len(remote.calls) != 0 {
		t.Fatal("private name sent through the public tunnel")
	}
}
