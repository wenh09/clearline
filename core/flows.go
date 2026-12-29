package main

import (
	"sync"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

// Stay inside the previous 1024-socket ceiling. DNS has its own admission
// budget in addition to the existing limit on in-flight DNS questions.
// Data slots are shared, with headroom in each direction even at saturation.
const (
	maxDNSUDP     = 128
	maxDNSTCP     = 32
	maxData       = 1024 - maxDNSUDP - maxDNSTCP
	maxTCP        = maxData - 128
	maxUDP        = maxData - 224
	udpBusy       = maxUDP - 128
	udpSourceMax  = 128
	udpSourceBusy = 4
)

// A TUN packet carries no process identity. Bound fan-out by the sender's
// local socket (which is the remote endpoint from the stack's perspective).
type udpSender struct {
	address tcpip.Address
	port    uint16
}

type flowStats struct {
	TCP, UDP, DNSUDP, DNSTCP                         int
	Peak                                             int
	RefusedTCP, LimitedUDP, LimitedDNS, ReclaimedUDP uint64
}

type flowBudget struct {
	mu      sync.Mutex
	stats   flowStats
	sources map[udpSender]int
}

func (b *flowBudget) snapshot() flowStats {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.stats
}

func (b *flowBudget) allow(id stack.TransportEndpointID, udp bool) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	s := &b.stats
	switch {
	case id.LocalPort == 53:
		if udp {
			if s.DNSUDP >= maxDNSUDP {
				s.LimitedDNS++
				return false
			}
			s.DNSUDP++
		} else {
			if s.DNSTCP >= maxDNSTCP {
				s.LimitedDNS++
				return false
			}
			s.DNSTCP++
		}
	case udp:
		src := udpSender{id.RemoteAddress, id.RemotePort}
		n := b.sources[src]
		if s.UDP >= maxUDP || s.TCP+s.UDP >= maxData || n >= udpSourceMax ||
			((s.UDP >= udpBusy || s.TCP+s.UDP >= maxData-64) && n >= udpSourceBusy) {
			s.LimitedUDP++
			return false
		}
		if b.sources == nil {
			b.sources = make(map[udpSender]int)
		}
		b.sources[src] = n + 1
		s.UDP++
	default:
		if s.TCP >= maxTCP || s.TCP+s.UDP >= maxData {
			s.RefusedTCP++
			return false
		}
		s.TCP++
	}
	s.Peak = max(s.Peak, s.UDP+s.TCP+s.DNSUDP+s.DNSTCP)
	return true
}

func (b *flowBudget) release(id stack.TransportEndpointID, udp bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	switch {
	case id.LocalPort == 53:
		if udp {
			b.stats.DNSUDP--
		} else {
			b.stats.DNSTCP--
		}
	case udp:
		src := udpSender{id.RemoteAddress, id.RemotePort}
		b.sources[src]--
		if b.sources[src] == 0 {
			delete(b.sources, src)
		}
		b.stats.UDP--
	default:
		b.stats.TCP--
	}
}

// Consulted only for a single unanswered outbound packet. Never evict
// an established UDP conversation to make space for a new one.
func (b *flowBudget) reclaimOneShot(src udpSender) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.stats.UDP < udpBusy/2 && b.stats.TCP+b.stats.UDP < maxData-128 && b.sources[src] < udpSourceMax/2 {
		return false
	}
	b.stats.ReclaimedUDP++
	return true
}

const (
	udpIdle        = 90 * time.Second
	udpOneShotIdle = 20 * time.Second
)
