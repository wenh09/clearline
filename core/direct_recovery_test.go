package main

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"slices"
	"syscall"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

type directFamilyDialer struct {
	calls []string
	fail6 error
}

func (*directFamilyDialer) Close() {}
func (d *directFamilyDialer) DialContext(_ context.Context, network, address string) (net.Conn, error) {
	d.calls = append(d.calls, network+" "+address)
	if netip.MustParseAddrPort(address).Addr().Is6() && d.fail6 != nil {
		return nil, &net.OpError{Op: "dial", Net: network, Err: d.fail6}
	}
	a, b := net.Pipe()
	b.Close()
	return a, nil
}

func TestDirectIPv6Recovery(t *testing.T) {
	for _, tc := range []struct {
		name           string
		err            error
		noA, ok, retry bool
	}{
		{"native IPv6", nil, false, true, false},
		{"no host route", syscall.EHOSTUNREACH, false, true, true},
		{"no default route", syscall.ENETUNREACH, false, true, true},
		{"stale uplink address", syscall.EADDRNOTAVAIL, false, true, true},
		{"IPv6 only", syscall.EHOSTUNREACH, true, false, false},
		{"refused", syscall.ECONNREFUSED, false, false, false},
		{"local policy", syscall.EACCES, false, false, false},
	} {
		for _, network := range []string{"tcp", "udp"} {
			t.Run(tc.name+"/"+network, func(t *testing.T) {
				r, remote, _, dns := fullFixture(t)
				d := &directFamilyDialer{fail6: tc.err}
				r.original.outbound = d
				dns.noA = tc.noA
				ctx := context.Background()
				const name = "login.corp.example"
				if _, err := r.dns(ctx, remote, splitQuestion(t, name, dnsmessage.TypeAAAA)); err != nil {
					t.Fatal(err)
				}
				mapped := r.names.existingAddress(name, true)
				c, err := r.dial(ctx, remote, network, netip.AddrPortFrom(mapped, 443).String())
				if c != nil {
					c.Close()
				}
				want := []string{network + " [2001:db8::23]:443"}
				if tc.retry {
					want = append(want, network+" 198.51.100.23:443")
				}
				if (err == nil) != tc.ok || !slices.Equal(d.calls, want) || len(remote.calls) != 0 {
					t.Fatalf("err=%v direct=%v remote=%v", err, d.calls, remote.calls)
				}
			})
		}
	}
}
func TestResolverPriorityDuringVPNSwitch(t *testing.T) {
	const own = "resolver #1\n nameserver[0] : 198.18.0.2\n order : 1\n"
	const vpn = "resolver #2\n nameserver[0] : 192.0.2.88\n order : 5000\n"
	for _, tc := range []struct {
		name      string
		responses []string
		ok        bool
		reads     int
	}{
		{"new company DNS", []string{own + vpn}, true, 1},
		{"slow macOS publication", []string{vpn, vpn, own + vpn}, true, 3},
		{"still missing", []string{vpn}, false, 4},
		{"priority collision", []string{own + vpn + "resolver #3\n nameserver[0] : 192.0.2.88\n order : 1\n"}, false, 4},
		{"another default", []string{own + vpn + "resolver #3\n nameserver[0] : 203.0.113.53\n order : 3000\n"}, false, 4},
		{"other domain override", []string{own + vpn + "resolver #3\n domain : remote.example\n nameserver[0] : 192.0.2.88\n order : 5000\n"}, false, 4},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r, _, _, _ := fullFixture(t)
			loads, reads := 0, 0
			r.original.watch = &dnsWatch{active: r.original, next: time.Now().Add(time.Hour), load: func(context.Context) (*originalDNS, error) {
				loads++
				return &originalDNS{servers: []string{"192.0.2.88:53"}, path: &packetTestTunnel{}, pathID: "utun4"}, nil
			}}
			err := verifyResolverPriority(context.Background(), r, func(context.Context) (string, error) {
				reads++
				return tc.responses[min(reads, len(tc.responses))-1], nil
			}, 0)
			if (err == nil) != tc.ok || reads != tc.reads || loads != reads {
				t.Fatalf("err=%v reads=%d loads=%d", err, reads, loads)
			}
		})
	}
}
func TestResolverPriorityCancellation(t *testing.T) {
	r, _, _, _ := fullFixture(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	reads := 0
	err := verifyResolverPriority(ctx, r, func(context.Context) (string, error) {
		reads++
		cancel()
		return "", errors.New("transient")
	}, time.Hour)
	if reads != 1 || !errors.Is(err, context.Canceled) {
		t.Fatal(reads, err)
	}
}
