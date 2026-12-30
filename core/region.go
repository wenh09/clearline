package main

import (
	"context"
	"crypto/rand"
	_ "embed"
	"encoding/binary"
	"errors"
	"net"
	"net/netip"
	"sort"
	"strings"
	"sync"

	"golang.org/x/net/dns/dnsmessage"
)

// Compiled into the signed core. Addresses and names are never sent to a
// geolocation service. scripts/update-region.py supplies disjoint sorted CIDRs.
//
//go:embed region/mainland.txt
var mainlandSnapshot string

type regionRules struct {
	prefixes      []netip.Prefix
	exact, suffix map[string]bool
}

var loadRegion = sync.OnceValues(func() (*regionRules, error) {
	return parseRegion(mainlandSnapshot)
})

func parseRegion(text string) (*regionRules, error) {
	rules := &regionRules{exact: make(map[string]bool), suffix: make(map[string]bool)}
	for line := range strings.SplitSeq(text, "\n") {
		switch {
		case line == "" || strings.HasPrefix(line, "#"):
		case strings.HasPrefix(line, "domain:"):
			rules.suffix[strings.TrimPrefix(line, "domain:")] = true
		case strings.HasPrefix(line, "full:"):
			rules.exact[strings.TrimPrefix(line, "full:")] = true
		default:
			p, err := netip.ParsePrefix(line)
			if err != nil || p.Masked() != p || p.Bits() < 8 || p.Addr().Is4In6() || (p.Addr().Is6() && p.Bits() < 16) {
				return nil, errors.New("无效的分流网段")
			}
			if n := len(rules.prefixes); n > 0 {
				prev := rules.prefixes[n-1]
				if !prev.Addr().Less(p.Addr()) || prev.Overlaps(p) {
					return nil, errors.New("分流网段重叠或顺序错误")
				}
			}
			rules.prefixes = append(rules.prefixes, p)
		}
	}
	if len(rules.prefixes) == 0 || rules.suffix[""] || rules.exact[""] {
		return nil, errors.New("分流规则无效")
	}
	return rules, nil
}

func (r *regionRules) domestic(ip netip.Addr) bool {
	ip = ip.Unmap()
	if r == nil || !ip.IsGlobalUnicast() || ip.IsPrivate() || ip.Zone() != "" {
		return false
	}
	i := sort.Search(len(r.prefixes), func(i int) bool { return ip.Less(r.prefixes[i].Addr()) })
	return i > 0 && r.prefixes[i-1].Contains(ip)
}

func (r *regionRules) localName(host string) bool {
	if r == nil {
		return false
	}
	if r.exact[host] {
		return true
	}
	for host != "" {
		if r.suffix[host] {
			return true
		}
		_, host, _ = strings.Cut(host, ".")
	}
	return false
}

func canonicalHost(host string) string {
	return strings.TrimSuffix(strings.ToLower(strings.TrimSpace(host)), ".")
}

func (p RoutingPolicy) forced(host string) bool {
	return p.Mode == "full" && matchesDomain(canonicalHost(host), p.Domains)
}

// A domestic name selects the local resolver, not a blanket exemption for
// every IP that resolver might return. Explicit exceptions keep their own
// per-name synthetic mappings. A literal IP never inherits a CDN peer's rule.
func (p RoutingPolicy) fullRoute(host string) string {
	if p.forced(host) {
		return "tunnel"
	}
	if p.exceptions != nil && p.exceptions.match(host) {
		return "direct"
	}
	if ip, err := netip.ParseAddr(host); err == nil {
		if !protectedDNSAddress(ip.Unmap()) && p.region.domestic(ip) {
			return "direct"
		}
	} else if p.region.localName(host) {
		return "direct"
	}
	return "tunnel"
}

// A protected name may resolve to a domestic CDN IP. Keep its identity
// through both TCP and QUIC without changing routing for any other customer.
func (r *packetRouting) protectName(reply []byte, q dnsmessage.Question) ([]byte, error) {
	var m dnsmessage.Message
	if err := m.Unpack(reply); err != nil {
		return nil, err
	}
	if m.Header.RCode != dnsmessage.RCodeSuccess {
		return reply, nil
	}
	m.Header.AuthenticData = false
	m.Additionals = nil
	switch q.Type {
	case dnsmessage.TypeHTTPS, dnsmessage.TypeSVCB:
		m.Answers, m.Authorities = nil, nil
	case dnsmessage.TypeA, dnsmessage.TypeAAAA:
		if err := flattenException(&m, q); err != nil {
			return nil, err
		}
		if len(m.Answers) > 0 {
			if r.names == nil {
				return nil, errors.New("隧道 DNS 映射不可用")
			}
			ip, err := r.names.address(q.Name.String(), q.Type == dnsmessage.TypeAAAA)
			if err != nil {
				return nil, err
			}
			m.Answers = m.Answers[:1]
			if ip.Is4() {
				m.Answers[0].Body = &dnsmessage.AResource{A: ip.As4()}
			} else {
				m.Answers[0].Body = &dnsmessage.AAAAResource{AAAA: ip.As16()}
			}
		}
	}
	return m.Pack()
}

// The loopback HTTP/SOCKS proxy also receives hostnames. Resolve domestic
// names via the same interface and run the returned IP through the packet
// policy before connecting. Never send a synthetic IP to the physical NIC.
type localProxyPath struct {
	routing *packetRouting
	tunnel  Tunnel
}

func (p localProxyPath) Close() {}
func (p localProxyPath) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	host, port, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	if _, err := netip.ParseAddr(host); err == nil {
		return p.routing.dial(ctx, p.tunnel, network, address)
	}
	name, err := dnsmessage.NewName(canonicalHost(host) + ".")
	if err != nil {
		return nil, err
	}
	for _, kind := range []dnsmessage.Type{dnsmessage.TypeA, dnsmessage.TypeAAAA} {
		q := dnsmessage.Question{Name: name, Class: dnsmessage.ClassINET, Type: kind}
		var id [2]byte
		if _, err = rand.Read(id[:]); err != nil {
			return nil, err
		}
		msg := dnsmessage.Message{Header: dnsmessage.Header{ID: binary.BigEndian.Uint16(id[:]), RecursionDesired: true}, Questions: []dnsmessage.Question{q}}
		raw, err := msg.Pack()
		if err != nil {
			return nil, err
		}
		reply, err := p.routing.dns(ctx, p.tunnel, raw)
		if err != nil {
			return nil, err
		}
		if err = msg.Unpack(reply); err != nil {
			return nil, err
		}
		for _, a := range msg.Answers {
			var ip netip.Addr
			switch b := a.Body.(type) {
			case *dnsmessage.AResource:
				ip = netip.AddrFrom4(b.A)
			case *dnsmessage.AAAAResource:
				ip = netip.AddrFrom16(b.AAAA)
			default:
				continue
			}
			return p.routing.dial(ctx, p.tunnel, network, net.JoinHostPort(ip.String(), port))
		}
	}
	return nil, errors.New("原网络 DNS 未返回地址")
}
