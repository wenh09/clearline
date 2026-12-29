package main

import (
	"context"
	"errors"
	"net"
	"os/exec"
	"regexp"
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
	if !regexp.MustCompile(`^(en|bridge|bond)[0-9]+$`).MatchString(name) {
		return nil, errors.New("系统隧道需要可用的物理网络入口")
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
	raw, err := exec.CommandContext(ctx, "/usr/sbin/scutil", "--dns").Output()
	if err != nil {
		return nil, errors.New("无法读取原网络 DNS")
	}
	paths := dnsPaths{}
	result := &originalDNS{path: paths}
	for _, server := range originalServers(string(raw)) {
		host, _, _ := net.SplitHostPort(server)
		family := "-inet"
		if strings.Contains(host, ":") {
			family = "-inet6"
		}
		data, err := exec.CommandContext(ctx, "/sbin/route", "-n", "get", family, host).Output()
		if err != nil {
			continue
		}
		for _, line := range strings.Split(string(data), "\n") {
			fields := strings.Fields(line)
			if len(fields) != 2 || fields[0] != "interface:" {
				continue
			}
			iface, err := net.InterfaceByName(fields[1])
			if err != nil {
				continue
			}
			paths[server] = boundInterface(iface.Index)
			result.servers = append(result.servers, server)
			break
		}
	}
	if len(result.servers) == 0 {
		return nil, errors.New("无法确认白名单 DNS 原有路由，已取消全局代理")
	}
	return result, nil
}
