package main

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

// macOS proxy exceptions distinguish a host from *.host. Preserve that
// distinction, including when only one form was deliberately configured.
type systemExceptions struct {
	hosts    map[string]bool
	suffixes []string
	networks []netip.Prefix
}

func parseExceptions(values []string) (*systemExceptions, error) {
	rules := &systemExceptions{hosts: make(map[string]bool)}
	for _, v := range values {
		s := strings.TrimSuffix(strings.ToLower(strings.TrimSpace(v)), ".")
		if s == "" || s == "<local>" {
			continue
		}
		if ip, err := netip.ParseAddr(s); err == nil {
			rules.networks = append(rules.networks, netip.PrefixFrom(ip, ip.BitLen()))
			continue
		}
		if addr, bits, found := strings.Cut(s, "/"); found {
			// Apple also writes abbreviated IPv4 prefixes such as 169.254/16.
			if !strings.Contains(addr, ":") && strings.Count(addr, ".") < 3 {
				addr += strings.Repeat(".0", 3-strings.Count(addr, "."))
			}
			prefix, err := netip.ParsePrefix(addr + "/" + bits)
			if err != nil || prefix.Bits() == 0 {
				return nil, errors.New("直连白名单包含无效网段，请检查代理例外")
			}
			rules.networks = append(rules.networks, prefix.Masked())
			continue
		}
		suffix := strings.HasPrefix(s, "*.")
		host := strings.TrimPrefix(s, "*.")
		if host == "local" && suffix {
			continue
		}
		if strings.ContainsAny(host, "* /:") || strings.HasPrefix(host, ".") || host == "" || host == "*" {
			return nil, errors.New("直连白名单包含不支持的通配规则，请检查代理例外")
		}
		if suffix {
			rules.suffixes = append(rules.suffixes, "."+host)
		} else {
			rules.hosts[host] = true
		}
	}
	return rules, nil
}

func (e *systemExceptions) match(host string) bool {
	if ip, err := netip.ParseAddr(host); err == nil {
		ip = ip.Unmap()
		if privateDestination(ip) {
			return true
		}
		for _, prefix := range e.networks {
			if prefix.Contains(ip) {
				return true
			}
		}
		return false
	}
	if !strings.Contains(host, ".") || strings.HasSuffix(host, ".local") || e.hosts[host] {
		return true
	}
	for _, suffix := range e.suffixes {
		if strings.HasSuffix(host, suffix) {
			return true
		}
	}
	return false
}
func privateDestination(ip netip.Addr) bool {
	return ip.IsPrivate() || ip.IsLoopback() || ip.IsLinkLocalUnicast() || ip.IsUnspecified()
}

// Capture DNS *before* installing routes. Never use this resolver as a
// fallback for a failed proxied lookup. Only local DNS rules reach it.
type originalDNS struct {
	watch    *dnsWatch
	pathID   string
	outbound Tunnel
	servers  []string
	path     Tunnel
	probes   sync.Map // Uncached resolver checks active during startup only.
	answers  sync.Map // synthetic IP -> directAnswer; never key by a shared CDN IP
}
type directAnswer struct {
	ip    netip.Addr
	until time.Time
}

// Return only addresses reachable from this exact question. Publishing the
// synthetic IP under a shared CNAME target lets a system resolver cache one
// customer's routing decision for another. Keep the shortest TTL in the chain.
func flattenException(m *dnsmessage.Message, q dnsmessage.Question) error {
	current := q.Name.String()
	ttl := uint32(60)
	visited := map[string]bool{}
	for {
		key := strings.ToLower(current)
		if visited[key] || len(visited) > 16 {
			return errors.New("白名单 DNS 别名链无效")
		}
		visited[key] = true
		var target string
		for _, rr := range m.Answers {
			if rr.Header.Class != q.Class || !strings.EqualFold(rr.Header.Name.String(), current) {
				continue
			}
			if cn, ok := rr.Body.(*dnsmessage.CNAMEResource); ok {
				if target != "" && !strings.EqualFold(target, cn.CNAME.String()) {
					return errors.New("白名单 DNS 别名冲突")
				}
				target = cn.CNAME.String()
				ttl = min(ttl, rr.Header.TTL)
			}
		}
		if target == "" {
			break
		}
		current = target
	}
	addrs := m.Answers[:0]
	for _, rr := range m.Answers {
		if rr.Header.Class == q.Class && rr.Header.Type == q.Type && strings.EqualFold(rr.Header.Name.String(), current) {
			rr.Header.Name = q.Name
			rr.Header.TTL = min(ttl, rr.Header.TTL)
			addrs = append(addrs, rr)
		}
	}
	m.Answers = addrs
	m.Additionals = nil
	m.Header.AuthenticData = false
	return nil
}

func (r *packetRouting) exceptionDNS(ctx context.Context, query []byte, question dnsmessage.Question) ([]byte, error) {
	if r.original == nil {
		return nil, errors.New("原网络 DNS 不可用")
	}
	snapshot, reply, err := r.original.resolve(ctx, query)
	if err != nil {
		return nil, err
	}
	var response dnsmessage.Message
	if err = response.Unpack(reply); err != nil {
		return nil, err
	}
	// A name may not exist on the home network but become available
	// immediately after a corporate VPN connects. Limit negative caching.
	if response.Header.RCode == dnsmessage.RCodeNameError {
		for i := range response.Authorities {
			rr := &response.Authorities[i]
			if rr.Header.Type == dnsmessage.TypeSOA && rr.Header.TTL > 3 {
				rr.Header.TTL = 3
				response.Header.AuthenticData = false
			}
		}
		return response.Pack()
	}
	if response.Header.RCode != dnsmessage.RCodeSuccess {
		return reply, nil
	}
	if question.Type == 64 || question.Type == 65 {
		// Prevent HTTPS/SVCB address hints from bypassing the per-name mapping.
		response.Answers, response.Authorities, response.Additionals = nil, nil, nil
		response.Header.AuthenticData = false
		return response.Pack()
	}
	if question.Type != dnsmessage.TypeA && question.Type != dnsmessage.TypeAAAA {
		return reply, nil
	}
	if err := flattenException(&response, question); err != nil {
		return nil, err
	}
	// DNS locality does not entitle an overseas CDN to a direct connection.
	// Only explicit exceptions can override the destination IP rule.
	explicit := r.policy.exceptions.match(canonicalHost(question.Name.String()))
	var mapped bool
	kept := response.Answers[:0]
	for i := range response.Answers {
		a := &response.Answers[i]
		var ip netip.Addr
		switch body := a.Body.(type) {
		case *dnsmessage.AResource:
			ip = netip.AddrFrom4(body.A)
		case *dnsmessage.AAAAResource:
			ip = netip.AddrFrom16(body.AAAA)
		default:
			continue
		}
		// Return real private destinations so the OS's more-specific LAN/VPN
		// routes are used. Never point a public exception back into our own TUN.
		if fakeIPv4.Contains(ip.Unmap()) || fakeIPv6.Contains(ip) || tunnelSubnet.Contains(ip.Unmap()) {
			return nil, errors.New("原网络 DNS 地址与虚拟网卡冲突")
		}
		if privateDestination(ip.Unmap()) || (!explicit && ip.Unmap().IsGlobalUnicast()) {
			kept = append(kept, *a)
			continue
		}
		if mapped || !ip.Unmap().IsGlobalUnicast() {
			continue
		}
		synthetic, err := r.names.address(question.Name.String(), ip.Is6())
		if err != nil {
			return nil, err
		}
		snapshot.answers.Store(synthetic, directAnswer{ip, time.Now().Add(time.Duration(max(a.Header.TTL, 1)) * time.Second)})
		mapped = true
		switch body := a.Body.(type) {
		case *dnsmessage.AResource:
			body.A = synthetic.As4()
		case *dnsmessage.AAAAResource:
			body.AAAA = synthetic.As16()
		}
		kept = append(kept, *a)
	}
	response.Answers = kept
	return response.Pack()
}

func (r *packetRouting) directMapped(ctx context.Context, name string, ipv6 bool, network, port string) (net.Conn, error) {
	if r.direct == nil || r.original == nil {
		return nil, errors.New("白名单直连不可用")
	}
	// An address may outlive an application reconnect. Re-query using the
	// captured resolver rather than following the current virtual DNS.
	for attempt := 0; attempt < 2; attempt++ {
		snapshot, err := r.original.current(ctx)
		if err != nil {
			return nil, err
		}
		ip := r.names.existingAddress(name, ipv6)
		if v, ok := snapshot.answers.Load(ip); ok {
			a := v.(directAnswer)
			if time.Now().Before(a.until) {
				out := snapshot.outbound
				if out == nil {
					out = r.direct
				}
				conn, err := out.DialContext(ctx, network, net.JoinHostPort(a.ip.String(), port))
				// A cached AAAA mapping may survive a change to an IPv4-only
				// uplink. Retry the same name once before sending any data.
				// Only a verified public A mapping can be dialed here.
				if err != nil && ipv6 && a.ip.Is6() && ctx.Err() == nil &&
					(errors.Is(err, syscall.EHOSTUNREACH) || errors.Is(err, syscall.ENETUNREACH) || errors.Is(err, syscall.EADDRNOTAVAIL)) {
					return r.directMapped(ctx, name, false, network, port)
				}
				return conn, err
			}
		}
		if attempt == 1 {
			break
		}
		n, err := dnsmessage.NewName(name + ".")
		if err != nil {
			return nil, err
		}
		q := dnsmessage.Question{Name: n, Type: dnsmessage.TypeA, Class: dnsmessage.ClassINET}
		if ipv6 {
			q.Type = dnsmessage.TypeAAAA
		}
		m := dnsmessage.Message{Header: dnsmessage.Header{ID: uint16(time.Now().UnixNano()), RecursionDesired: true}, Questions: []dnsmessage.Question{q}}
		data, err := m.Pack()
		if err != nil {
			return nil, err
		}
		if _, err = r.exceptionDNS(ctx, data, q); err != nil {
			return nil, err
		}
	}
	return nil, errors.New("白名单地址已变化，请重新解析域名")
}

// Select the first unscoped default other than our own supplemental resolver.
// Never pick a domain-specific, mDNS or per-interface resolver as a default.
func originalServers(output string) []string {
	primary, _, _ := strings.Cut(output, "DNS configuration (for scoped queries)")
	for _, block := range strings.Split(primary, "resolver #")[1:] {
		skip := false
		var servers []string
		for _, line := range strings.Split(block, "\n") {
			f := strings.Fields(line)
			if len(f) < 3 || f[1] != ":" {
				continue
			}
			if f[0] == "domain" || f[0] == "options" && strings.Contains(line, "mdns") || f[0] == "flags" && strings.Contains(line, "Scoped") {
				skip = true
				break
			}
			if !strings.HasPrefix(f[0], "nameserver[") {
				continue
			}
			ip, err := netip.ParseAddr(f[2])
			if err != nil || ip.IsUnspecified() || ip.IsMulticast() || fakeIPv4.Contains(ip.Unmap()) || fakeIPv6.Contains(ip) || tunnelSubnet.Contains(ip.Unmap()) {
				skip = true
				break
			}
			servers = append(servers, net.JoinHostPort(ip.String(), "53"))
		}
		if !skip && len(servers) > 0 {
			return servers
		}
	}
	return nil
}

// Permit the pre-existing VPN resolver to coexist with the temporary
// resolver, but reject an unrelated resolver, an equal-priority default,
// or a competing route for domains outside the exception list.
func (r *packetRouting) ownsFullDNS(config string, snapshot *originalDNS) bool {
	if snapshot == nil {
		return false
	}
	var owned bool
	for _, block := range strings.Split(config, "resolver #")[1:] {
		var domain string
		var servers []string
		var order int
		for _, line := range strings.Split(block, "\n") {
			f := strings.Fields(line)
			if len(f) != 3 || f[1] != ":" {
				continue
			}
			switch {
			case f[0] == "domain":
				domain = f[2]
			case f[0] == "order":
				order, _ = strconv.Atoi(f[2])
			case strings.HasPrefix(f[0], "nameserver["):
				servers = append(servers, f[2])
			}
		}
		if len(servers) == 0 {
			continue
		}
		if len(servers) == 1 && servers[0] == "198.18.0.2" {
			if domain == "" && order == 1 {
				owned = true
			}
			continue
		}
		for _, ip := range servers {
			if !slices.Contains(snapshot.servers, net.JoinHostPort(ip, "53")) {
				return false
			}
		}
		if domain != "" && r.policy.Route(domain) != "direct" {
			return false
		}
		if order == 1 {
			return false
		}
	}
	return owned
}
