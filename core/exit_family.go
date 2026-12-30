package main

import (
	"context"
	"encoding/binary"
	"net"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

// An accepted TCP connection to the local packet stack doesn't establish
// reachability from the exit. A browser can commit to IPv6 before TLS fails.
type exitFamily struct {
	ipv6   atomic.Bool
	mu     sync.Mutex
	recent map[string]time.Time
}

type ipv6Only struct{ Tunnel }

func (v ipv6Only) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	host, port, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	ips, err := resolverThroughTunnel(v.Tunnel).LookupNetIP(ctx, "ip6", host)
	if err != nil {
		return nil, err
	}
	for _, ip := range ips {
		if ip.Is6() && !ip.Is4In6() && ip.IsGlobalUnicast() && !ip.IsPrivate() {
			return v.Tunnel.DialContext(ctx, network, net.JoinHostPort(ip.String(), port))
		}
	}
	return nil, &net.DNSError{Err: "no public IPv6 address", Name: host, IsNotFound: true}
}

func (f *exitFamily) check(ctx context.Context, tunnel Tunnel) {
	// Reuse the existing HTTPS health checks, including certificate and
	// response validation. Never block connection startup or use local DNS.
	_, err := probe(ctx, ipv6Only{tunnel})
	f.ipv6.Store(err == nil)
}

// A and AAAA requests normally arrive together. Remember only affirmative
// evidence, in memory, for at most five seconds and never beyond the TTL.
func (f *exitFamily) remember(q dnsmessage.Question, m dnsmessage.Message) bool {
	m.Answers = append([]dnsmessage.Resource(nil), m.Answers...)
	if m.Header.RCode != dnsmessage.RCodeSuccess || flattenException(&m, q) != nil {
		return false
	}
	for _, a := range m.Answers {
		body, ok := a.Body.(*dnsmessage.AResource)
		if !ok {
			continue
		}
		ip := netip.AddrFrom4(body.A)
		if !ip.IsGlobalUnicast() || ip.IsPrivate() || fakeIPv4.Contains(ip) || tunnelSubnet.Contains(ip) {
			continue
		}
		if a.Header.TTL > 0 {
			f.mu.Lock()
			if f.recent == nil || len(f.recent) >= 512 {
				f.recent = make(map[string]time.Time)
			}
			f.recent[strings.ToLower(q.Name.String())] = time.Now().Add(time.Duration(min(a.Header.TTL, 5)) * time.Second)
			f.mu.Unlock()
		}
		return true
	}
	return false
}

func (f *exitFamily) hasIPv4(ctx context.Context, t Tunnel, name dnsmessage.Name) bool {
	f.mu.Lock()
	until := f.recent[strings.ToLower(name.String())]
	f.mu.Unlock()
	if time.Now().Before(until) {
		return true
	}
	query, err := dnsProbeQuery(name.String())
	if err != nil {
		return false
	}
	timeout, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	data, err := dnsThroughTunnel(timeout, t, query)
	var m dnsmessage.Message
	return err == nil && m.Unpack(data) == nil && len(m.Questions) == 1 && f.remember(m.Questions[0], m)
}

func (f *exitFamily) preferIPv4(ctx context.Context, t Tunnel, q dnsmessage.Question, raw []byte) []byte {
	var m dnsmessage.Message
	if q.Class != dnsmessage.ClassINET || m.Unpack(raw) != nil || m.Header.RCode != dnsmessage.RCodeSuccess {
		return raw
	}
	switch q.Type {
	case dnsmessage.TypeA:
		f.remember(q, m)
		return raw
	case dnsmessage.TypeAAAA:
		if !hasDNSAnswer(m, dnsmessage.TypeAAAA) || !f.hasIPv4(ctx, t, q.Name) {
			return raw
		}
		// NOERROR/NODATA, not NXDOMAIN. The name still has a usable A record.
		m.Answers, m.Authorities, m.Additionals = nil, nil, nil
	case dnsmessage.TypeHTTPS, dnsmessage.TypeSVCB:
		changed := false
		for i := range m.Answers {
			var svc *dnsmessage.SVCBResource
			switch body := m.Answers[i].Body.(type) {
			case *dnsmessage.HTTPSResource:
				svc = &body.SVCBResource
			case *dnsmessage.SVCBResource:
				svc = body
			default:
				continue
			}
			if svc.Priority == 0 || (svc.Target.String() != "." && !strings.EqualFold(svc.Target.String(), q.Name.String())) {
				continue
			}
			if _, ok := svc.GetParam(dnsmessage.SVCParamIPv6Hint); !ok {
				continue
			}
			// Preserve ALPN, ECH and mandatory keys. Never delete an entire
			// HTTPS record to suppress an optional IP address hint.
			required, _ := svc.GetParam(dnsmessage.SVCParamMandatory)
			if len(required)%2 != 0 {
				return raw
			}
			for len(required) > 0 {
				if dnsmessage.SVCParamKey(binary.BigEndian.Uint16(required)) == dnsmessage.SVCParamIPv6Hint {
					return raw
				}
				required = required[2:]
			}
			if !changed && !f.hasIPv4(ctx, t, q.Name) {
				return raw
			}
			svc.DeleteParam(dnsmessage.SVCParamIPv6Hint)
			changed = true
		}
		if !changed {
			return raw
		}
	default:
		return raw
	}
	if f.ipv6.Load() {
		return raw
	}
	m.Header.AuthenticData = false
	out, err := m.Pack()
	if err != nil {
		return raw
	}
	return out
}
