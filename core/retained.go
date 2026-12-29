package main

import (
	"context"
	"errors"
	"net"
	"sync"

	"golang.org/x/net/proxy"
)

// Local listeners outlive individual encrypted transports. Only the tunnel
// branch waits during recovery; ordinary direct requests keep their own path.
type retainedTunnel struct {
	mu      sync.Mutex
	active  Tunnel
	changed chan struct{}
	closed  bool
}

func newRetainedTunnel() *retainedTunnel { return &retainedTunnel{changed: make(chan struct{})} }
func (t *retainedTunnel) set(active Tunnel) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		if active != nil {
			active.Close()
		}
		return
	}
	if t.active != nil {
		t.active.Close()
	}
	t.active = active
	close(t.changed)
	t.changed = make(chan struct{})
}
func (t *retainedTunnel) snapshot() Tunnel { t.mu.Lock(); defer t.mu.Unlock(); return t.active }
func (t *retainedTunnel) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	for {
		t.mu.Lock()
		active, changed, closed := t.active, t.changed, t.closed
		t.mu.Unlock()
		if closed {
			return nil, errors.New("连接已停止")
		}
		if active != nil {
			return active.DialContext(ctx, network, address)
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-changed:
		}
	}
}
func (t *retainedTunnel) Close() {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		return
	}
	t.closed = true
	if t.active != nil {
		t.active.Close()
		t.active = nil
	}
	close(t.changed)
}

type workerTunnel struct {
	ctx            context.Context
	cancel         context.CancelFunc
	address, token string
}

func newWorkerTunnel(parent context.Context, address, token string) (*workerTunnel, error) {
	if token == "" {
		return nil, errors.New("转发模块未授权")
	}
	ctx, cancel := context.WithCancel(parent)
	return &workerTunnel{ctx: ctx, cancel: cancel, address: address, token: token}, nil
}

// x/net's SOCKS Conn embeds net.Conn and hides CloseWrite. Keep the
// loopback TCP half-close from this particular authenticated dial; never
// share the capture across concurrent connections or skip the handshake.
type workerSocket struct {
	net.Dialer
	tcp *net.TCPConn
}

func (s *workerSocket) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	c, e := s.Dialer.DialContext(ctx, network, address)
	if e == nil {
		s.tcp, _ = c.(*net.TCPConn)
	}
	return c, e
}

type workerStream struct {
	net.Conn
	tcp *net.TCPConn
}

func (c *workerStream) CloseWrite() error { return c.tcp.CloseWrite() }

func (t *workerTunnel) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	request, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(t.ctx, cancel)
	defer stop()
	defer cancel()
	if t.ctx.Err() != nil {
		return nil, t.ctx.Err()
	}
	if network == "udp" {
		return dialWorkerUDP(request, t.address, t.token, address)
	}
	sock := new(workerSocket)
	dialer, err := proxy.SOCKS5("tcp", t.address, &proxy.Auth{User: "clearline", Password: t.token}, sock)
	if err != nil {
		return nil, err
	}
	c, err := dialer.(proxy.ContextDialer).DialContext(request, network, address)
	if err != nil || sock.tcp == nil {
		return c, err
	}
	return &workerStream{Conn: c, tcp: sock.tcp}, nil
}
func (t *workerTunnel) Close() { t.cancel() }
