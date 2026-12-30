package main

import (
	"context"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"io"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

func TestFlowBudgetReservations(t *testing.T) {
	var b flowBudget
	dns := stack.TransportEndpointID{LocalPort: 53}
	data := stack.TransportEndpointID{LocalPort: 443}
	for i := 0; i < maxTCP; i++ {
		if !b.allow(data, false) {
			t.Fatal("early TCP refusal")
		}
	}
	if b.allow(data, false) {
		t.Fatal("missing UDP reserve")
	}
	for i := 0; i < maxData-maxTCP; i++ {
		data.RemotePort = uint16(i + 1)
		if !b.allow(data, true) {
			t.Fatal("reserved UDP lost")
		}
	}
	if b.allow(data, true) {
		t.Fatal("shared data cap exceeded")
	}
	for i := 0; i < maxDNSUDP; i++ {
		if !b.allow(dns, true) {
			t.Fatal("UDP DNS blocked")
		}
	}
	for i := 0; i < maxDNSTCP; i++ {
		if !b.allow(dns, false) {
			t.Fatal("TCP DNS blocked")
		}
	}
	if b.allow(dns, false) || b.allow(dns, true) {
		t.Fatal("DNS cap exceeded")
	}
	if s := b.snapshot(); s.Peak != 1024 || s.LimitedDNS != 2 || s.RefusedTCP != 1 || s.LimitedUDP != 1 {
		t.Fatal(s)
	}
	for i := 0; i < maxData-maxTCP; i++ {
		data.RemotePort = uint16(i + 1)
		b.release(data, true)
	}
	if len(b.sources) != 0 {
		t.Fatal("source counts leaked")
	}
}

type silentBurst struct{ packetTestTunnel }

func (t *silentBurst) DialContext(ctx context.Context, network, target string) (net.Conn, error) {
	if network != "udp" || strings.HasSuffix(target, ":443") || strings.HasSuffix(target, ":53") {
		return t.packetTestTunnel.DialContext(ctx, network, target)
	}
	a, b := net.Pipe()
	go func() { defer b.Close(); _, _ = io.Copy(io.Discard, b) }()
	return a, nil
}

// Fully in-memory. The 1,203 data packets use distinct destinations; neither
// the real tunnel nor a remote resolver participates.
func TestBurstKeepsOtherConnectionsAvailable(t *testing.T) {
	for _, sources := range []int{1, 12, 64} {
		t.Run(strconv.Itoa(sources), func(t *testing.T) {
			client, p := startPacketFixture(t, &silentBurst{})
			dial := func(network, addr string) net.Conn {
				ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
				defer cancel()
				c, e := client.DialContext(ctx, network, addr)
				if e != nil {
					t.Fatal(e)
				}
				t.Cleanup(func() { c.Close() })
				return c
			}
			echo := func(c net.Conn) {
				c.SetDeadline(time.Now().Add(2 * time.Second))
				if _, err := c.Write([]byte("ping")); err != nil {
					t.Fatal(err)
				}
				var msg [4]byte
				if _, err := io.ReadFull(c, msg[:]); err != nil || string(msg[:]) != "ping" {
					t.Fatalf("echo %q %v", msg, err)
				}
			}
			existing := dial("udp", "198.51.100.7:443")
			echo(existing)
			var senders []net.PacketConn
			for i := 0; i < sources; i++ {
				c, err := client.ListenUDPAddrPort(netip.AddrPortFrom(netip.MustParseAddr("192.0.2.2"), uint16(39000+i)))
				if err != nil {
					t.Fatal(err)
				}
				defer c.Close()
				senders = append(senders, c)
			}
			for i := 0; i < 1203; i++ {
				_, err := senders[i%sources].WriteTo(make([]byte, 33), &net.UDPAddr{IP: net.IPv4(198, 51, 100, 6), Port: 11000 + i})
				if err != nil {
					t.Fatal(err)
				}
			}
			until := time.Now().Add(time.Second)
			for time.Now().Before(until) {
				s := p.flows.snapshot()
				if s.LimitedUDP+uint64(s.UDP)+s.ReclaimedUDP >= 1204 {
					break
				}
				time.Sleep(time.Millisecond)
			}
			echo(existing)
			echo(dial("udp", "198.51.100.8:443"))
			echo(dial("tcp", "198.51.100.2:443"))
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			if ips, err := client.LookupContextHost(ctx, "burst.example"); err != nil || len(ips) == 0 {
				t.Fatal(ips, err)
			}
			s := p.flows.snapshot()
			t.Logf("after burst: %+v", s)
			if s.LimitedUDP == 0 || s.LimitedDNS != 0 || s.RefusedTCP != 0 || s.UDP > maxUDP {
				t.Fatal(s)
			}
		})
	}
}

func TestOneWayUDPStaysActiveAndIdleExpires(t *testing.T) {
	for _, reverse := range []bool{true, false} {
		synctest.Test(t, func(t *testing.T) {
			a, c := net.Pipe()
			b, d := net.Pipe()
			defer c.Close()
			defer d.Close()
			done := make(chan struct{})
			go func() { defer close(done); relayUDP(a, b, func() bool { return true }) }()
			if reverse {
				c, d = d, c
			}
			for i := 0; i < 12; i++ {
				time.Sleep(10 * time.Second)
				if _, err := c.Write([]byte{1}); err != nil {
					t.Fatal(err)
				}
				if _, err := d.Read(make([]byte, 8)); err != nil {
					t.Fatal(err)
				}
			}
			time.Sleep(udpIdle - time.Second)
			synctest.Wait()
			select {
			case <-done:
				t.Fatal("active relay cut off")
			default:
			}
			time.Sleep(time.Second)
			synctest.Wait()
			select {
			case <-done:
			default:
				t.Fatal("idle relay retained")
			}
		})
	}
}

func TestOnlyPressureReclaimsUnansweredPacketEarly(t *testing.T) {
	for _, busy := range []bool{true, false} {
		synctest.Test(t, func(t *testing.T) {
			a, c := net.Pipe()
			b, d := net.Pipe()
			defer c.Close()
			defer d.Close()
			done := make(chan struct{})
			go func() { defer close(done); relayUDP(a, b, func() bool { return busy }) }()
			if _, err := c.Write([]byte{1}); err != nil {
				t.Fatal(err)
			}
			if _, err := d.Read(make([]byte, 8)); err != nil {
				t.Fatal(err)
			}
			time.Sleep(udpOneShotIdle + time.Millisecond)
			synctest.Wait()
			select {
			case <-done:
				if !busy {
					t.Fatal("early close")
				}
			default:
				if busy {
					t.Fatal("not reclaimed")
				}
			}
		})
	}
}

func TestHalfCloseIdleLimitDoesNotCutLiveTCP(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		local, app := net.Pipe()
		remote, peer := net.Pipe()
		defer app.Close()
		defer peer.Close()
		done := make(chan struct{})
		go func() {
			defer close(done)
			defer local.Close()
			defer remote.Close()
			relayTCP(nil, local, local, remote, nil, nil)
		}()
		time.Sleep(10 * time.Minute)
		select {
		case <-done:
			t.Fatal("idle bidirectional connection dropped")
		default:
		}
		app.Close()
		synctest.Wait()
		time.Sleep(halfCloseIdle)
		synctest.Wait()
		select {
		case <-done:
		default:
			t.Fatal("half-closed connection retained")
		}
	})
}

func TestWorkerSupportsTCPHalfClose(t *testing.T) {
	policy, _ := NewRoutingPolicy("all", nil, nil)
	proxy, err := NewProxy(&packetTestTunnel{}, policy, nil, "test-worker-token")
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	_, port := proxy.ports()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	w, err := newWorkerTunnel(ctx, net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), "test-worker-token")
	if err != nil {
		t.Fatal(err)
	}
	defer w.Close()
	c, err := w.DialContext(ctx, "tcp", "192.0.2.8:443")
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(2 * time.Second))
	half, ok := c.(interface{ CloseWrite() error })
	if !ok {
		t.Fatal("SOCKS wrapper hides FIN")
	}
	if _, err = c.Write([]byte("ping")); err != nil {
		t.Fatal(err)
	}
	if err = half.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	var msg [4]byte
	if _, err = io.ReadFull(c, msg[:]); err != nil || string(msg[:]) != "ping" {
		t.Fatal("reply lost", err)
	}
}

func TestLaunchRejectsLegacyModesBeforeAnyNetworkOperation(t *testing.T) {
	for _, r := range []Request{{}, {RoutingMode: "ai", PacketTunnel: true}, {RoutingMode: "all"}, {RoutingMode: "full"}} {
		if run(r, nil) == nil {
			t.Fatal("accepted a legacy session")
		}
	}
}

// Use a virtual clock and local pipes. Each one-off DNS lookup opens a
// separate UDP endpoint, as clients randomizing source ports do.
func TestDNSBurstReleasesFinishedSockets(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		p := &packetStack{ctx: ctx, tunnel: &packetTestTunnel{}, dnsSlots: make(chan struct{}, maxConcurrentDNSQueries)}
		var budget flowBudget
		id := stack.TransportEndpointID{LocalPort: 53}
		for i := 0; i < maxDNSUDP; i++ {
			id.RemotePort = uint16(i + 1)
			if !budget.allow(id, true) {
				t.Fatal("early limit")
			}
			a, b := net.Pipe()
			defer a.Close()
			go func(id stack.TransportEndpointID) {
				defer budget.release(id, true)
				p.serveDNS(&datagramStream{Conn: b}, "udp")
			}(id)
			if err := writeDatagram(a, dnsConcurrencyQuery(t, "dual.example.", uint16(i))); err != nil {
				t.Fatal(err)
			}
			if _, err := readDatagram(a); err != nil {
				t.Fatal(err)
			}
		}
		synctest.Wait()
		if budget.snapshot().DNSUDP != maxDNSUDP {
			t.Fatal("fixture did not fill DNS budget")
		}
		time.Sleep(3 * time.Second)
		synctest.Wait()
		if n := budget.snapshot().DNSUDP; n != 0 {
			t.Fatalf("%d completed DNS sockets still taking slots after 3 seconds", n)
		}
		if !budget.allow(id, true) {
			t.Fatal("next lookup blocked")
		}
		budget.release(id, true)
	})
}

func TestDNSIdleDeadlineKeepsPendingReply(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		upstream := &gatedDNSTunnel{entered: make(chan string, 1), release: make(chan struct{})}
		p := &packetStack{ctx: context.Background(), tunnel: upstream, dnsSlots: make(chan struct{}, maxConcurrentDNSQueries)}
		a, b := net.Pipe()
		defer a.Close()
		go p.serveDNS(&datagramStream{Conn: b}, "udp")
		if err := writeDatagram(a, dnsConcurrencyQuery(t, "slow.example.", 7)); err != nil {
			t.Fatal(err)
		}
		<-upstream.entered
		time.Sleep(3 * time.Second)
		close(upstream.release)
		if _, err := readDatagram(a); err != nil {
			t.Fatalf("in-flight response cancelled: %v", err)
		}
	})
}
