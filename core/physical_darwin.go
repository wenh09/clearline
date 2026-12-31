package main

import (
	"context"
	"errors"
	"net"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

type physicalTunnel struct{ dialer net.Dialer }

func (p *physicalTunnel) Close() {}
func (p *physicalTunnel) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	// AI mode may only send ordinary IPv4 TCP directly. IPv6 is protected by
	// the packet policy; do not let a hostname dial pick a physical AAAA path.
	if host, _, _ := net.SplitHostPort(address); network == "tcp" && net.ParseIP(host) == nil {
		network = "tcp4"
	}
	return p.dialer.DialContext(ctx, network, address)
}
func capturePhysicalTunnel(ctx context.Context) (*physicalTunnel, error) {
	data, err := exec.CommandContext(ctx, "/sbin/route", "-n", "get", "default").Output()
	if err != nil {
		return nil, errors.New("无法读取本地直连入口")
	}
	var name string
	for _, line := range strings.Split(string(data), "\n") {
		parts := strings.Fields(line)
		if len(parts) == 2 && parts[0] == "interface:" {
			name = parts[1]
		}
	}
	if name == "" {
		return nil, errors.New("正在等待 Wi-Fi 或以太网恢复")
	}
	if !regexp.MustCompile(`^(en|bridge|bond)[0-9]+$`).MatchString(name) {
		return nil, connectionError{message: "系统隧道需要可用的物理网络入口，请检查其他 VPN"}
	}
	iface, err := net.InterfaceByName(name)
	if err != nil {
		return nil, errors.New("本地直连网卡不可用")
	}
	return boundInterface(iface.Index), nil
}
func boundInterface(index int) *physicalTunnel {
	p := &physicalTunnel{}
	p.dialer = net.Dialer{Timeout: 12 * time.Second, KeepAlive: 30 * time.Second, Control: func(network, address string, raw syscall.RawConn) error {
		var failure error
		err := raw.Control(func(fd uintptr) {
			if strings.HasSuffix(network, "6") {
				failure = unix.SetsockoptInt(int(fd), unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF, index)
			} else {
				failure = unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF, index)
			}
		})
		if err != nil {
			return err
		}
		return failure
	}}
	return p
}

func (p *physicalTunnel) useTunnelDNS(t Tunnel) { p.dialer.Resolver = resolverThroughTunnel(t) }

// Bind each original resolver to its pre-tunnel interface. For company
// VPNs this can be a utun rather than the physical default interface.
type dnsPaths map[string]*physicalTunnel

func (p dnsPaths) Close() {}
func (p dnsPaths) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	t := p[address]
	if t == nil {
		return nil, errors.New("原 DNS 路由不可用")
	}
	return t.DialContext(ctx, network, address)
}
func captureOriginalDNS(ctx context.Context) (*originalDNS, error) {
	load := func(ctx context.Context) (*originalDNS, error) {
		run := func(command string, args ...string) (string, error) {
			b, err := exec.CommandContext(ctx, command, args...).Output()
			return string(b), err
		}
		return readNetworkDNS(run, net.InterfaceByName)
	}
	initial, err := load(ctx)
	if err != nil {
		return nil, err
	}
	initial.watch = &dnsWatch{load: load, active: initial}
	return initial, nil
}

// Read the active resolver AND its route. A VPN can change just one of them.
// During the full tunnel, a public DNS route can point back to our own utun.
// Bind only that case to the current physical default, keeping other VPNs.
func readNetworkDNS(run func(string, ...string) (string, error), lookup func(string) (*net.Interface, error)) (*originalDNS, error) {
	config, err := run("/usr/sbin/scutil", "--dns")
	if err != nil {
		return nil, errors.New("无法读取系统 DNS")
	}
	route := func(host string) string {
		args := []string{"-n", "get"}
		if host != "default" {
			family := "-inet"
			if strings.Contains(host, ":") {
				family = "-inet6"
			}
			args = append(args, family)
		}
		data, e := run("/sbin/route", append(args, host)...)
		if e != nil {
			return ""
		}
		for _, line := range strings.Split(data, "\n") {
			f := strings.Fields(line)
			if len(f) == 2 && f[0] == "interface:" {
				return f[1]
			}
		}
		return ""
	}
	physical := route("default")
	if !regexp.MustCompile(`^(en|bridge|bond)[0-9]+$`).MatchString(physical) {
		return nil, errors.New("无法确认物理网卡")
	}
	iface, err := lookup(physical)
	if err != nil {
		return nil, err
	}
	own := ""
	if hasTunnelResolver(config) {
		own = route("198.18.0.2")
		if !strings.HasPrefix(own, "utun") {
			return nil, errors.New("「去美国」 DNS 路由尚未就绪")
		}
	}
	paths := dnsPaths{}
	result := &originalDNS{path: paths, outbound: boundInterface(iface.Index), pathID: physical + "#" + strconv.Itoa(iface.Index)}
	for _, server := range originalServers(config) {
		host, _, _ := net.SplitHostPort(server)
		name := route(host)
		if name == "" {
			continue
		}
		if name == own {
			name = physical
		}
		device, e := lookup(name)
		if e != nil {
			continue
		}
		paths[server] = boundInterface(device.Index)
		result.servers = append(result.servers, server)
		result.pathID += "|" + name + "#" + strconv.Itoa(device.Index)
	}
	if len(result.servers) == 0 {
		return nil, errors.New("无法确认白名单 DNS 的网络路径")
	}
	return result, nil
}

func hasTunnelResolver(config string) bool {
	for _, line := range strings.Split(config, "\n") {
		f := strings.Fields(line)
		if len(f) == 3 && strings.HasPrefix(f[0], "nameserver[") && f[1] == ":" && f[2] == "198.18.0.2" {
			return true
		}
	}
	return false
}
