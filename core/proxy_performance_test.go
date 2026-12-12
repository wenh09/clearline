package main

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// Exercise both local hops used by ordinary HTTPS traffic: HTTP CONNECT
// through the frontend and authenticated SOCKS to its worker. The last hop
// is a loopback fixture, with no WAN delay or downloaded content.
func BenchmarkProxyRelay(b *testing.B) {
	for _, size := range []int{8192, 1000000} {
		b.Run(fmt.Sprintf("%d", size), func(b *testing.B) {
			payload := make([]byte, size)
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Length", fmt.Sprint(len(payload)))
				w.Write(payload)
			}))
			defer server.Close()
			worker, err := NewProxy(&routeTestTunnel{target: server.Listener.Addr().String()}, RoutingPolicy{Mode: "all"}, nil, strings.Repeat("t", 64))
			if err != nil {
				b.Fatal(err)
			}
			defer worker.Close()
			channel, err := newWorkerTunnel(context.Background(), worker.socksListener.Addr().String(), strings.Repeat("t", 64))
			if err != nil {
				b.Fatal(err)
			}
			front, err := NewProxy(channel, RoutingPolicy{Mode: "all"}, nil)
			if err != nil {
				b.Fatal(err)
			}
			defer front.Close()
			address := front.httpListener.Addr().String()
			b.SetBytes(int64(size))
			b.ReportAllocs()
			b.ResetTimer()
			b.RunParallel(func(pb *testing.PB) {
				for pb.Next() {
					if err := exchangeRelay(address, size); err != nil {
						b.Error(err)
						return
					}
				}
			})
		})
	}
}
func exchangeRelay(address string, size int) error {
	c, e := net.DialTimeout("tcp", address, 3*time.Second)
	if e != nil {
		return e
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(5 * time.Second))
	r := bufio.NewReader(c)
	_, e = io.WriteString(c, "CONNECT files.example:443 HTTP/1.1\r\nHost: files.example:443\r\n\r\n")
	if e != nil {
		return e
	}
	res, e := http.ReadResponse(r, &http.Request{Method: "CONNECT"})
	if e != nil {
		return e
	}
	if res.StatusCode != 200 {
		return fmt.Errorf("CONNECT failed: %d", res.StatusCode)
	}
	_, e = io.WriteString(c, "GET / HTTP/1.1\r\nHost: files.example\r\n\r\n")
	if e != nil {
		return e
	}
	res, e = http.ReadResponse(r, &http.Request{Method: "GET"})
	if e != nil {
		return e
	}
	n, e := io.Copy(io.Discard, res.Body)
	res.Body.Close()
	if e != nil {
		return e
	}
	if n != int64(size) {
		return fmt.Errorf("received %d bytes, expected %d", n, size)
	}
	return nil
}

func TestRelayBufferedAndParallel(t *testing.T) {
	for i := 1; i <= 12; i++ {
		t.Run(fmt.Sprint(i), func(t *testing.T) {
			t.Parallel()
			payload := bytes.Repeat([]byte{byte(i)}, i*8192+1)
			src := bufio.NewReaderSize(bytes.NewReader(payload), 4096)
			if _, err := src.Peek(17); err != nil {
				t.Fatal(err)
			}
			var out bytes.Buffer
			var counter atomic.Int64
			n, err := relayBytes(&out, src, &counter)
			if err != nil || n != int64(len(payload)) || counter.Load() != n || !bytes.Equal(payload, out.Bytes()) {
				t.Fatalf("relay mismatch: %d %v", n, err)
			}
		})
	}
}

type partialRelayWriter struct{}

func (partialRelayWriter) Write(p []byte) (int, error) { return len(p) / 2, nil }
func TestRelayShortWrite(t *testing.T) {
	var counter atomic.Int64
	n, err := relayBytes(partialRelayWriter{}, strings.NewReader("fixture!"), &counter)
	if !errors.Is(err, io.ErrShortWrite) || n != 4 || counter.Load() != 4 {
		t.Fatalf("invalid short write: %d %v", n, err)
	}
}
