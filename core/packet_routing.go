package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

// Stable, private mappings keep browser DNS caches usable across reconnects.
// Never recycle a slot: a stale browser entry must not connect to another host.
type fakeIPCache struct {
	mu    sync.Mutex
	path  string
	hosts []string
	ids   map[string]int
}

const packetTraceAddress = "198.19.255.254"

var fakeIPv4 = netip.MustParsePrefix("198.19.0.0/16")
var fakeIPv6 = netip.MustParsePrefix("fd7a:115c:a1e0:1::/112")

func openFakeIPCache(path string) (*fakeIPCache, error) {
	c := &fakeIPCache{path: path, ids: map[string]int{}}
	data, err := os.ReadFile(path)
	if err != nil && !os.IsNotExist(err) {
		return nil, errors.New("无法读取分流 DNS 缓存")
	}
	if err == nil {
		if len(data) > 8<<20 || json.Unmarshal(data, &c.hosts) != nil || len(c.hosts) > 65000 {
			return nil, errors.New("分流 DNS 缓存无效")
		}
		for i, host := range c.hosts {
			if _, e := normalizeDomains([]string{host}); e != nil || host == "" {
				return nil, errors.New("分流 DNS 缓存无效")
			}
			if _, exists := c.ids[host]; exists {
				return nil, errors.New("分流 DNS 缓存重复")
			}
			c.ids[host] = i + 1
		}
	}
	return c, nil
}
func (c *fakeIPCache) address(host string, ipv6 bool) (netip.Addr, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	host = strings.TrimSuffix(strings.ToLower(host), ".")
	id := c.ids[host]
	if id == 0 {
		if _, err := normalizeDomains([]string{host}); err != nil || host == "" {
			return netip.Addr{}, errors.New("分流域名无效")
		}
		if len(c.hosts) >= 65000 {
			return netip.Addr{}, errors.New("分流 DNS 缓存已满")
		}
		if c.path != "" {
			if err := os.MkdirAll(filepath.Dir(c.path), 0700); err != nil {
				return netip.Addr{}, err
			}
			data, _ := json.Marshal(append(append([]string(nil), c.hosts...), host))
			f, err := os.CreateTemp(filepath.Dir(c.path), ".dns-map-")
			if err != nil {
				return netip.Addr{}, err
			}
			name := f.Name()
			defer os.Remove(name)
			if _, err = f.Write(data); err == nil {
				err = f.Sync()
			}
			closeErr := f.Close()
			if err == nil {
				err = closeErr
			}
			if err == nil {
				err = os.Rename(name, c.path)
			}
			if err == nil {
				var directory *os.File
				directory, err = os.Open(filepath.Dir(c.path))
				if err == nil {
					err = directory.Sync()
					directory.Close()
				}
			}
			if err != nil {
				return netip.Addr{}, errors.New("无法保存分流 DNS 缓存")
			}
		}
		c.hosts = append(c.hosts, host)
		id = len(c.hosts)
		c.ids[host] = id
	}
	return mappedAddress(id, ipv6), nil
}

// A client-provided TLS name must not allocate persistent mappings. Only a
// successful lookup by the trusted resolver can allocate a new slot.
func (c *fakeIPCache) existingAddress(host string, ipv6 bool) netip.Addr {
	c.mu.Lock()
	id := c.ids[host]
	c.mu.Unlock()
	if id == 0 {
		return netip.Addr{}
	}
	return mappedAddress(id, ipv6)
}
func mappedAddress(id int, ipv6 bool) netip.Addr {
	if ipv6 {
		a := fakeIPv6.Addr().As16()
		a[14], a[15] = byte(id>>8), byte(id)
		return netip.AddrFrom16(a)
	}
	return netip.AddrFrom4([4]byte{198, 19, byte(id >> 8), byte(id)})
}
func (c *fakeIPCache) lookup(ip netip.Addr) (string, bool) {
	if !fakeIPv4.Contains(ip) && !fakeIPv6.Contains(ip) {
		return "", false
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	var id int
	if ip.Is4() {
		a := ip.As4()
		id = int(a[2])<<8 | int(a[3])
	} else {
		a := ip.As16()
		id = int(a[14])<<8 | int(a[15])
	}
	if id < 1 || id > len(c.hosts) {
		return "", true
	}
	return c.hosts[id-1], true
}

type packetRouting struct {
	family   atomic.Pointer[exitFamily]
	policy   RoutingPolicy
	direct   Tunnel
	names    *fakeIPCache
	scoped   bool
	original *originalDNS
}

func (r *packetRouting) dial(ctx context.Context, tunnel Tunnel, network, address string) (net.Conn, error) {
	host, port, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	ip, err := netip.ParseAddr(host)
	if err != nil {
		return nil, err
	}
	if host == packetTraceAddress {
		if r.scoped && network == "udp" && port == "3478" {
			return tunnel.DialContext(ctx, network, "stun.cloudflare.com:3478")
		}
		return tunnel.DialContext(ctx, network, net.JoinHostPort("1.1.1.1", port))
	}
	if r.names != nil {
		if name, fake := r.names.lookup(ip); fake {
			if name == "" {
				return nil, errors.New("分流 DNS 缓存已变化，请重新解析域名")
			}
			if r.policy.Mode == "full" && !r.policy.forced(name) && r.policy.exceptions.match(name) {
				return r.directMapped(ctx, name, ip.Is6(), network, port)
			}
			if r.scoped && r.policy.Route(name) != "tunnel" {
				return nil, errors.New("缓存域名已移出 AI 分流，请重新解析")
			}
			return tunnel.DialContext(ctx, network, net.JoinHostPort(name, port))
		}
	}
	if r.policy.Mode == "full" {
		if port == "853" {
			return tunnel.DialContext(ctx, network, address)
		}
		if r.policy.Route(host) == "direct" {
			if r.direct == nil {
				return nil, errors.New("白名单直连不可用")
			}
			return r.direct.DialContext(ctx, network, address)
		}
		return tunnel.DialContext(ctx, network, address)
	}
	if r.policy.Mode == "all" {
		return tunnel.DialContext(ctx, network, address)
	}
	if r.scoped {
		return nil, errors.New("目标不属于 AI 分流")
	}
	if r.direct == nil {
		return nil, errors.New("本地直连入口不可用")
	}
	// DNS, all UDP and IPv6 share the server exit even when a page uses
	// unrelated probe domains, cached addresses or encrypted DNS.
	if network == "udp" || ip.Is6() || port == "853" || protectedDNSAddress(ip) {
		return tunnel.DialContext(ctx, network, address)
	}
	return r.direct.DialContext(ctx, network, address)
}
func (r *packetRouting) dns(ctx context.Context, tunnel Tunnel, query []byte) ([]byte, error) {
	var message dnsmessage.Message
	if message.Unpack(query) != nil || message.Header.Response || len(message.Questions) != 1 {
		return nil, errors.New("DNS 查询无效")
	}
	question := message.Questions[0]
	ai := r.policy.Route(question.Name.String()) == "tunnel"
	if r.policy.Mode == "full" {
		if !ai {
			return r.exceptionDNS(ctx, query, question)
		}
		family := r.family.Load()
		reply, err := dnsThroughTunnel(ctx, tunnel, query)
		if err == nil && family != nil && !family.ipv6.Load() {
			reply = family.preferIPv4(ctx, tunnel, question, reply)
		}
		if err == nil && r.policy.forced(question.Name.String()) {
			return r.protectName(reply, question)
		}
		if err == nil && r.original != nil {
			if ch, ok := r.original.probes.Load(strings.ToLower(question.Name.String())); ok {
				select {
				case ch.(chan struct{}) <- struct{}{}:
				default:
				}
			}
		}
		return reply, err
	}
	if r.scoped && !ai {
		return nil, errors.New("DNS 查询不属于 AI 分流")
	}
	reply, err := dnsThroughTunnel(ctx, tunnel, query)
	if err != nil {
		return nil, err
	}
	if r.policy.Mode == "all" {
		return reply, nil
	}
	var response dnsmessage.Message
	if response.Unpack(reply) != nil {
		return nil, errors.New("DNS 响应无效")
	}
	// QQ Mail and its login frames can close the tunneled IPv6 connection
	// during TLS, after the browser has committed to that address.
	if !ai && question.Type == dnsmessage.TypeAAAA && question.Class == dnsmessage.ClassINET &&
		preferIPv4ForMailLogin(question.Name) &&
		response.Header.RCode == dnsmessage.RCodeSuccess && hasDNSAnswer(response, dnsmessage.TypeAAAA) {
		message.Questions[0].Type = dnsmessage.TypeA
		if ipv4Query, e := message.Pack(); e == nil {
			check, cancel := context.WithTimeout(ctx, time.Second)
			ipv4Reply, e := dnsThroughTunnel(check, tunnel, ipv4Query)
			cancel()
			var ipv4 dnsmessage.Message
			if e == nil && ipv4.Unpack(ipv4Reply) == nil && ipv4.Header.RCode == dnsmessage.RCodeSuccess && hasDNSAnswer(ipv4, dnsmessage.TypeA) {
				response.Answers, response.Authorities, response.Additionals = nil, nil, nil
				response.Header.AuthenticData = false
				return response.Pack()
			}
		}
	}
	if ai {
		if question.Type == 64 || question.Type == 65 {
			// HTTPS/SVCB address hints can bypass synthetic A/AAAA routing.
			// A no-data answer makes clients use the protected address queries.
			response.Answers, response.Authorities, response.Additionals = nil, nil, nil
			response.Header.RCode = dnsmessage.RCodeSuccess
		} else {
			for i := range response.Answers {
				a := &response.Answers[i]
				switch body := a.Body.(type) {
				case *dnsmessage.AResource:
					ip, e := r.names.address(question.Name.String(), false)
					if e != nil {
						return nil, e
					}
					body.A = ip.As4()
					a.Header.TTL = min(a.Header.TTL, 60)
				case *dnsmessage.AAAAResource:
					ip, e := r.names.address(question.Name.String(), true)
					if e != nil {
						return nil, e
					}
					body.AAAA = ip.As16()
					a.Header.TTL = min(a.Header.TTL, 60)
				}
			}
			response.Additionals = nil
		}
		response.Header.AuthenticData = false // Synthetic addresses are not DNSSEC signatures.
		return response.Pack()
	}
	return reply, nil
}

func preferIPv4ForMailLogin(name dnsmessage.Name) bool {
	switch strings.ToLower(name.String()) {
	case "wx.mail.qq.com.", "graph.qq.com.", "open.weixin.qq.com.":
		return true
	default:
		return false
	}
}

func hasDNSAnswer(message dnsmessage.Message, kind dnsmessage.Type) bool {
	for _, answer := range message.Answers {
		if answer.Header.Type == kind && answer.Header.Class == dnsmessage.ClassINET {
			return true
		}
	}
	return false
}

// Keep common literal encrypted-DNS endpoints inside the AI tunnel as well.
func protectedDNSAddress(ip netip.Addr) bool {
	for _, text := range []string{"1.1.1.1", "1.0.0.1", "8.8.8.8", "8.8.4.4", "9.9.9.9", "149.112.112.112"} {
		if ip == netip.MustParseAddr(text) {
			return true
		}
	}
	return false
}
func resolverThroughTunnel(tunnel Tunnel) *net.Resolver {
	return &net.Resolver{PreferGo: true, Dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
		var last error
		// Go's resolver uses DNS TCP framing for a non-PacketConn stream.
		for _, address := range []string{"1.1.1.1:53", "9.9.9.9:53"} {
			c, err := tunnel.DialContext(ctx, "tcp", address)
			if err == nil {
				return c, nil
			}
			last = err
		}
		return nil, last
	}}
}
