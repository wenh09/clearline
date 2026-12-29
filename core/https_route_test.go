package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
	"golang.org/x/net/dns/dnsmessage"
	"io"
	"net"
	"net/netip"
	"slices"
	"testing"
	"time"
)

// Generate a real first TLS record, without connecting to the network.
func fixtureHello(t *testing.T, name string) []byte {
	t.Helper()
	a, b := net.Pipe()
	defer b.Close()
	b.SetDeadline(time.Now().Add(2 * time.Second))
	go func() {
		defer a.Close()
		c := tls.Client(a, &tls.Config{ServerName: name})
		_ = c.Handshake()
	}()
	buf := make([]byte, 16389)
	if _, err := io.ReadFull(b, buf[:5]); err != nil {
		t.Fatal(err)
	}
	n := int(binary.BigEndian.Uint16(buf[3:5])) + 5
	if _, err := io.ReadFull(b, buf[5:n]); err != nil {
		t.Fatal(err)
	}
	return buf[:n]
}

func TestHTTPSRouteWithCachedPublicIP(t *testing.T) {
	for _, tc := range []struct {
		name, dst, want string
		allow           bool
	}{
		{"Files.CORP.example", "203.0.113.24:443", "198.51.100.23:443", true},
		{"only.example", "[2001:db8::987]:443", "[2001:db8::23]:443", true},
		{"other.example", "203.0.113.24:443", "203.0.113.24:443", false},
		{"a.corp.example.evil.example", "203.0.113.24:443", "203.0.113.24:443", false},
		{"notcorp.example", "203.0.113.24:443", "203.0.113.24:443", false},
		{"sub.only.example", "203.0.113.24:443", "203.0.113.24:443", false},
		{"203.0.113.24", "203.0.113.24:443", "203.0.113.24:443", false},
	} {
		r, remote, direct, dns := fullFixture(t)
		dst := netip.MustParseAddrPort(tc.dst)
		if !r.inspectHTTPS(dst) {
			t.Fatal("not inspected", tc.dst)
		}
		local, app := net.Pipe()
		hello := append(fixtureHello(t, tc.name), []byte("payload follows")...)
		go func() { defer app.Close(); app.Write(hello[:3]); app.Write(hello[3:]) }()
		c, reader, err := r.dialHTTPS(context.Background(), remote, local, dst)
		if err != nil {
			t.Fatal(tc.name, err)
		}
		got, err := io.ReadAll(reader)
		local.Close()
		c.Close()
		if err != nil || !bytes.Equal(got, hello) {
			t.Fatal("modified bytes", tc.name, err)
		}
		picked, unused := remote, direct
		if tc.allow {
			picked, unused = direct, remote
		}
		if !slices.Equal(picked.calls, []string{"tcp " + tc.want}) || len(unused.calls) != 0 || (len(dns.calls) > 0) != tc.allow {
			t.Fatal(tc.name, remote.calls, direct.calls, dns.calls)
		}
	}
}

func TestHTTPSNoInspectionOfMappedPrivateOrOtherPorts(t *testing.T) {
	r, _, _, _ := fullFixture(t)
	for _, addr := range []string{"198.19.1.1:443", "[fd7a:115c:a1e0:1::1]:443", "192.0.2.12:443", "203.0.113.2:22", "198.18.0.2:443", "[::1]:443"} {
		if r.inspectHTTPS(netip.MustParseAddrPort(addr)) {
			t.Fatal(addr)
		}
	}
	r.policy.Mode = "all"
	if r.inspectHTTPS(netip.MustParseAddrPort("203.0.113.5:443")) {
		t.Fatal("honour mode")
	}
}

func TestHTTPSProbeDoesNotDropSlowOrInvalidTraffic(t *testing.T) {
	for _, pre := range [][]byte{{22, 3, 1, 0, 77, 1}, []byte("non tls on port 443")} {
		x, y := net.Pipe()
		go func() { y.Write(pre) }()
		name, reader := readServerName(x)
		if name != "" {
			t.Fatal(name)
		}
		go func() { defer y.Close(); y.Write([]byte("late")) }()
		got, err := io.ReadAll(reader)
		x.Close()
		if err != nil || !bytes.Equal(got, append(pre, "late"...)) {
			t.Fatal(err, got)
		}
	}
}
func TestHTTPSAllowedNameNeverAuthorizesArbitraryIP(t *testing.T) {
	r, remote, direct, dns := fullFixture(t)
	dns.fail = true
	local, app := net.Pipe()
	defer local.Close()
	hello := fixtureHello(t, "files.corp.example")
	go func() { defer app.Close(); app.Write(hello) }()
	_, _, err := r.dialHTTPS(context.Background(), remote, local, netip.MustParseAddrPort("203.0.113.24:443"))
	if err == nil || len(direct.calls) > 0 || len(remote.calls) > 0 || len(r.names.hosts) != 0 {
		t.Fatal("dialed unverified address")
	}
}
func TestSharedAliasIsolation(t *testing.T) {
	q := dnsmessage.Question{Name: dnsmessage.MustNewName("files.corp.example."), Class: dnsmessage.ClassINET, Type: dnsmessage.TypeA}
	rr := func(name string, ttl uint32, kind dnsmessage.Type) dnsmessage.ResourceHeader {
		return dnsmessage.ResourceHeader{Name: dnsmessage.MustNewName(name + "."), TTL: ttl, Type: kind, Class: q.Class}
	}
	cn := func(name, target string, ttl uint32) dnsmessage.Resource {
		return dnsmessage.Resource{Header: rr(name, ttl, dnsmessage.TypeCNAME), Body: &dnsmessage.CNAMEResource{CNAME: dnsmessage.MustNewName(target + ".")}}
	}
	a := func(host string) dnsmessage.Resource {
		return dnsmessage.Resource{Header: rr(host, 300, q.Type), Body: &dnsmessage.AResource{A: [4]byte{203, 0, 113, 99}}}
	}
	m := dnsmessage.Message{Answers: []dnsmessage.Resource{a("unrelated.example"), cn("FILES.CORP.example", "edge.example", 70), a("shared.example"), cn("edge.example", "shared.example", 9)}, Additionals: []dnsmessage.Resource{a("extra.example")}}
	if err := flattenException(&m, q); err != nil || len(m.Answers) != 1 || m.Answers[0].Header.Name != q.Name || m.Answers[0].Header.TTL != 9 || len(m.Additionals) > 0 {
		t.Fatal(err, m.Answers)
	}
	m.Answers = []dnsmessage.Resource{cn("files.corp.example", "files.corp.example", 5)}
	if flattenException(&m, q) == nil {
		t.Fatal("alias loop accepted")
	}
}

// Two names can share a cached IP. Exercise the full in-memory TUN, not only
// the policy, and verify that its byte stream remains untouched both ways.
func TestHTTPSVirtualStackSharedAddress(t *testing.T) {
	r, remote, direct, localDNS := fullFixture(t)
	client, _ := startPacketFixture(t, remote, r)
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	for _, test := range []struct{ host, network string }{
		{"files.corp.example", "tcp"}, {"public.example", "tcp"}, {"files.corp.example", "udp"},
	} {
		c, err := client.DialContext(ctx, test.network, "203.0.113.24:443")
		if err != nil {
			t.Fatal(err)
		}
		c.SetDeadline(time.Now().Add(3 * time.Second))
		want := []byte("unmapped datagram")
		if test.network == "tcp" {
			want = fixtureHello(t, test.host)
		}
		if _, err = c.Write(want); err != nil {
			t.Fatal(err)
		}
		got := make([]byte, len(want))
		_, err = io.ReadFull(c, got)
		c.Close()
		if err != nil || !bytes.Equal(got, want) {
			t.Fatal(test, "relay", err)
		}
	}
	for tunnel, want := range map[*packetTestTunnel][]string{
		localDNS: {"udp 192.0.2.53:53"},
		direct:   {"tcp 198.51.100.23:443"},
		remote:   {"tcp 203.0.113.24:443", "udp 203.0.113.24:443"},
	} {
		tunnel.mu.Lock()
		got := slices.Clone(tunnel.calls)
		tunnel.mu.Unlock()
		if !slices.Equal(got, want) {
			t.Fatal("routes", got, want)
		}
	}
}
