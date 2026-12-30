package main

import (
	"bufio"
	"context"
	"crypto/subtle"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type Proxy struct {
	internalToken string
	tunnel        Tunnel
	direct        Tunnel
	policy        RoutingPolicy
	audit         func(string, string)
	httpListener  net.Listener
	socksListener net.Listener
	httpServer    *http.Server
	httpTransport *http.Transport
	connections   sync.Map
	closed        chan struct{}
	once          sync.Once
	up            atomic.Int64
	down          atomic.Int64
}

func (p *Proxy) dial(ctx context.Context, address string) (net.Conn, error) {
	host, port, e := net.SplitHostPort(address)
	if e != nil {
		return nil, errors.New("invalid address")
	}
	route := p.policy.Route(host)
	if p.direct != nil {
		ip, _ := netip.ParseAddr(host)
		if (p.policy.Mode != "full" && ip.Is6()) || protectedDNSAddress(ip.Unmap()) || port == "853" {
			route = "tunnel"
		}
	}
	if p.audit != nil {
		p.audit(host, route)
	}
	direct := route == "direct"
	if direct {
		if p.direct != nil {
			return p.direct.DialContext(ctx, "tcp", address)
		}
		return (&net.Dialer{Timeout: 12 * time.Second, KeepAlive: 30 * time.Second}).DialContext(ctx, "tcp", address)
	}
	return p.tunnel.DialContext(ctx, "tcp", address)
}

func NewProxy(t Tunnel, policy RoutingPolicy, audit func(string, string), tokens ...string) (*Proxy, error) {
	return newProxy(t, policy, audit, nil, tokens...)
}
func newProxy(t Tunnel, policy RoutingPolicy, audit func(string, string), direct Tunnel, tokens ...string) (*Proxy, error) {
	h, e := net.Listen("tcp4", "127.0.0.1:0")
	if e != nil {
		return nil, e
	}
	s, e := net.Listen("tcp4", "127.0.0.1:0")
	if e != nil {
		h.Close()
		return nil, e
	}
	token := ""
	if len(tokens) != 0 {
		token = tokens[0]
	}
	p := &Proxy{internalToken: token, tunnel: t, direct: direct, policy: policy, audit: audit, httpListener: h, socksListener: s, closed: make(chan struct{})}
	p.httpTransport = &http.Transport{DialContext: func(ctx context.Context, _, address string) (net.Conn, error) { return p.dial(ctx, address) }, ResponseHeaderTimeout: 20 * time.Second, MaxIdleConns: 32, MaxIdleConnsPerHost: 4, IdleConnTimeout: 30 * time.Second}
	p.httpServer = &http.Server{Handler: http.HandlerFunc(p.handleHTTP), ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 60 * time.Second, MaxHeaderBytes: 32768}
	go p.httpServer.Serve(h)
	go func() {
		for {
			c, e := s.Accept()
			if e != nil {
				return
			}
			p.connections.Store(c, true)
			go func() { defer p.connections.Delete(c); defer c.Close(); p.handleSOCKS(c) }()
		}
	}()
	return p, nil
}
func (p *Proxy) ports() (int, int) {
	return p.httpListener.Addr().(*net.TCPAddr).Port, p.socksListener.Addr().(*net.TCPAddr).Port
}
func (p *Proxy) Close() {
	p.once.Do(func() {
		close(p.closed)
		p.httpServer.Close()
		p.httpTransport.CloseIdleConnections()
		p.httpListener.Close()
		p.socksListener.Close()
		p.connections.Range(func(k, v any) bool { k.(net.Conn).Close(); return true })
		p.tunnel.Close()
	})
}

type countWriter struct {
	io.Writer
	counter *atomic.Int64
}

func (w countWriter) Write(b []byte) (int, error) {
	n, e := w.Writer.Write(b)
	w.counter.Add(int64(n))
	return n, e
}

// A CONNECT passes through two relays in each direction. Reuse scratch
// space across streams without retaining any payload after a stream ends.
// A reader-only wrapper prevents TCPConn.WriteTo from allocating its own
// fallback buffer when the destination is a counting writer.
type relayBuffer [32 * 1024]byte

var relayBuffers = sync.Pool{New: func() any { return new(relayBuffer) }}

func relayBytes(dst io.Writer, src io.Reader, count *atomic.Int64) (int64, error) {
	b := relayBuffers.Get().(*relayBuffer)
	defer func() { clear(b[:]); relayBuffers.Put(b) }()
	return io.CopyBuffer(countWriter{dst, count}, struct{ io.Reader }{src}, b[:])
}

func (p *Proxy) bridge(client net.Conn, reader io.Reader, upstream net.Conn) {
	p.connections.Store(client, true)
	p.connections.Store(upstream, true)
	defer p.connections.Delete(client)
	defer p.connections.Delete(upstream)
	defer client.Close()
	defer upstream.Close()
	relayTCP(p.closed, client, reader, upstream, &p.up, &p.down)
}

const halfCloseIdle = 60 * time.Second

// The caller owns both ends and closes them on return. A FIN is not a
// signal to discard a response still in transit. Only start the quiet
// timer after one direction has ended, never on a healthy idle WebSocket.
func relayTCP(stop <-chan struct{}, local net.Conn, reader io.Reader, remote net.Conn, up, down *atomic.Int64) {
	var progress atomic.Int64
	done := make(chan error, 2)
	copyHalf := func(dst net.Conn, src io.Reader, bytes *atomic.Int64) {
		var out io.Writer = dst
		if bytes != nil {
			out = countWriter{dst, bytes}
		}
		_, err := relayBytes(out, src, &progress)
		if err == nil {
			if x, ok := dst.(interface{ CloseWrite() error }); ok {
				_ = x.CloseWrite()
			}
		}
		done <- err
	}
	go copyHalf(remote, reader, up)
	go copyHalf(local, remote, down)
	select {
	case err := <-done:
		if err != nil {
			return
		}
	case <-stop:
		return
	}
	previous := progress.Load()
	t := time.NewTimer(halfCloseIdle)
	defer t.Stop()
	for {
		select {
		case <-done:
			return
		case <-stop:
			return
		case <-t.C:
			current := progress.Load()
			if current == previous {
				return
			}
			previous = current
			t.Reset(halfCloseIdle)
		}
	}
}
func stripHop(h http.Header) {
	for _, s := range strings.Split(h.Get("Connection"), ",") {
		h.Del(strings.TrimSpace(s))
	}
	for _, s := range []string{"Connection", "Proxy-Connection", "Proxy-Authenticate", "Proxy-Authorization", "Keep-Alive", "TE", "Trailer", "Transfer-Encoding", "Upgrade"} {
		h.Del(s)
	}
}
func (p *Proxy) handleHTTP(w http.ResponseWriter, r *http.Request) {
	if p.internalToken != "" {
		expected := "Basic " + base64.StdEncoding.EncodeToString([]byte("clearline:"+p.internalToken))
		if subtle.ConstantTimeCompare([]byte(r.Header.Get("Proxy-Authorization")), []byte(expected)) != 1 {
			w.Header().Set("Proxy-Authenticate", "Basic realm=clearline")
			http.Error(w, "内部连接需要认证", http.StatusProxyAuthRequired)
			return
		}
	}
	if r.Method == http.MethodConnect {
		dest := r.Host
		if _, _, e := net.SplitHostPort(dest); e != nil {
			dest = net.JoinHostPort(dest, "443")
		}
		ctx, cancel := context.WithTimeout(r.Context(), 15*time.Second)
		up, e := p.dial(ctx, dest)
		cancel()
		if e != nil {
			http.Error(w, "连接失败", http.StatusBadGateway)
			return
		}
		client, buf, e := w.(http.Hijacker).Hijack()
		if e != nil {
			up.Close()
			return
		}
		if _, e = buf.WriteString("HTTP/1.1 200 Connection Established\r\n\r\n"); e != nil {
			client.Close()
			up.Close()
			return
		}
		buf.Flush()
		p.bridge(client, buf, up)
		return
	}
	if r.URL.Scheme != "http" || r.URL.Host == "" {
		http.Error(w, "absolute HTTP URL required", 400)
		return
	}
	clone := r.Clone(r.Context())
	clone.RequestURI = ""
	stripHop(clone.Header)
	resp, e := p.httpTransport.RoundTrip(clone)
	if e != nil {
		http.Error(w, "连接失败", 502)
		return
	}
	defer resp.Body.Close()
	stripHop(resp.Header)
	for k, vs := range resp.Header {
		for _, v := range vs {
			w.Header().Add(k, v)
		}
	}
	w.WriteHeader(resp.StatusCode)
	io.Copy(countWriter{w, &p.down}, resp.Body)
}

func (p *Proxy) handleSOCKS(c net.Conn) {
	c.SetDeadline(time.Now().Add(15 * time.Second))
	b := bufio.NewReader(c)
	v, e := b.ReadByte()
	if e != nil || v != 5 {
		return
	}
	n, e := b.ReadByte()
	if e != nil {
		return
	}
	methods := make([]byte, int(n))
	if _, e = io.ReadFull(b, methods); e != nil {
		return
	}
	method := byte(255)
	for _, m := range methods {
		if p.internalToken == "" && m == 0 {
			method = 0
		}
		if p.internalToken != "" && m == 2 {
			method = 2
		}
	}
	if _, e = c.Write([]byte{5, method}); e != nil || method == 255 {
		return
	}
	if method == 2 {
		version, e := b.ReadByte()
		if e != nil || version != 1 {
			return
		}
		length, e := b.ReadByte()
		if e != nil {
			return
		}
		user := make([]byte, int(length))
		if _, e = io.ReadFull(b, user); e != nil {
			return
		}
		length, e = b.ReadByte()
		if e != nil {
			return
		}
		password := make([]byte, int(length))
		if _, e = io.ReadFull(b, password); e != nil {
			return
		}
		if string(user) != "clearline" || subtle.ConstantTimeCompare(password, []byte(p.internalToken)) != 1 {
			c.Write([]byte{1, 1})
			return
		}
		if _, e = c.Write([]byte{1, 0}); e != nil {
			return
		}
	}

	header := make([]byte, 4)
	if _, e = io.ReadFull(b, header); e != nil || header[0] != 5 || header[2] != 0 {
		return
	}
	packetMode := header[1] == workerUDPCommand && p.internalToken != ""
	if header[1] != 1 && !packetMode {
		c.Write([]byte{5, 7, 0, 1, 0, 0, 0, 0, 0, 0})
		return
	}
	var host string
	switch header[3] {
	case 1:
		x := make([]byte, 4)
		if _, e = io.ReadFull(b, x); e != nil {
			return
		}
		host = net.IP(x).String()
	case 4:
		x := make([]byte, 16)
		if _, e = io.ReadFull(b, x); e != nil {
			return
		}
		host = net.IP(x).String()
	case 3:
		n, e := b.ReadByte()
		if e != nil || n == 0 {
			return
		}
		x := make([]byte, n)
		if _, e = io.ReadFull(b, x); e != nil {
			return
		}
		host = string(x)
	default:
		return
	}
	pb := make([]byte, 2)
	if _, e = io.ReadFull(b, pb); e != nil {
		return
	}
	port := binary.BigEndian.Uint16(pb)
	if port == 0 {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	var up net.Conn
	if packetMode {
		up, e = p.tunnel.DialContext(ctx, "udp", net.JoinHostPort(host, strconv.Itoa(int(port))))
	} else {
		up, e = p.dial(ctx, net.JoinHostPort(host, strconv.Itoa(int(port))))
	}
	cancel()
	if e != nil {
		c.Write([]byte{5, 4, 0, 1, 0, 0, 0, 0, 0, 0})
		return
	}
	if _, e = c.Write([]byte{5, 0, 0, 1, 0, 0, 0, 0, 0, 0}); e != nil {
		up.Close()
		return
	}
	c.SetDeadline(time.Time{})
	if packetMode {
		relayDatagrams(&datagramStream{Conn: &bufferedConn{Conn: c, reader: b}}, up)
		return
	}
	p.bridge(c, b, up)
}

type bufferedConn struct {
	net.Conn
	reader io.Reader
}

func (c *bufferedConn) Read(b []byte) (int, error) { return c.reader.Read(b) }
