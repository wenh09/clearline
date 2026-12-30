package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/netip"
	"slices"
	"strings"
	"time"
)

var tunnelSubnet = netip.MustParsePrefix("198.18.0.0/24")

// Only an unmapped public TLS connection needs a second chance to match
// a domain exception. Synthetic addresses already have a trusted DNS name.
func (r *packetRouting) inspectHTTPS(dst netip.AddrPort) bool {
	if r.policy.Mode != "full" || r.policy.exceptions == nil || dst.Port() != 443 ||
		r.original == nil || r.names == nil || r.direct == nil {
		return false
	}
	e := r.policy.exceptions
	ip := dst.Addr().Unmap()
	return (len(e.hosts) > 0 || len(e.suffixes) > 0 || r.policy.region.domestic(ip)) && ip.IsGlobalUnicast() &&
		!fakeIPv4.Contains(ip) && !fakeIPv6.Contains(ip) &&
		!tunnelSubnet.Contains(ip) && !e.match(ip.String())
}

// The TLS parser only gets an input stream. Its alerts go to a sink, never
// to the application. Abort before negotiating any session or certificate.
type helloInput struct {
	net.Conn
	in io.Reader
}

func (h helloInput) Read(b []byte) (int, error) { return h.in.Read(b) }
func (helloInput) Write(b []byte) (int, error)  { return len(b), nil }
func (helloInput) Close() error                 { return nil }

func readServerName(local net.Conn) (string, io.Reader) {
	const maxHello = 32 << 10
	if local.SetReadDeadline(time.Now().Add(150*time.Millisecond)) != nil {
		return "", local
	}
	defer local.SetReadDeadline(time.Time{})
	var prefix bytes.Buffer
	src := helloInput{local, io.TeeReader(io.LimitReader(local, maxHello), &prefix)}
	var name string
	parser := tls.Server(src, &tls.Config{GetConfigForClient: func(info *tls.ClientHelloInfo) (*tls.Config, error) {
		// An ECH outer name may be shared by unrelated sites.
		if !slices.Contains(info.Extensions, uint16(0xfe0d)) {
			raw := strings.ToLower(info.ServerName)
			if ns, err := normalizeDomains([]string{raw}); err == nil && len(ns) == 1 && ns[0] == raw && !strings.HasSuffix(raw, ".local") {
				name = raw
			}
		}
		return nil, errors.New("routing inspection complete")
	}})
	_ = parser.Handshake()
	// Replay all original bytes even for malformed, incomplete, timed out or
	// non-TLS records. Do not retain the prefix for the life of a WebSocket.
	return name, io.MultiReader(&prefix, local)
}

func (r *packetRouting) dialHTTPS(ctx context.Context, t Tunnel, local net.Conn, dst netip.AddrPort) (net.Conn, io.Reader, error) {
	name, reader := readServerName(local)
	if name != "" && r.policy.forced(name) {
		c, err := t.DialContext(ctx, "tcp", dst.String())
		return c, reader, err
	}
	if name != "" && r.policy.exceptions.match(name) {
		// Never exempt the original IP based on a client-supplied name.
		// Only dial the allowlisted host's own address from the original DNS.
		c, err := r.directMapped(ctx, name, dst.Addr().Unmap().Is6(), "tcp", "443")
		return c, reader, err
	}
	c, err := r.dial(ctx, t, "tcp", dst.String())
	return c, reader, err
}
