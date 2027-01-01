package main

import (
	"context"
	"errors"
	"slices"
	"sync"
	"sync/atomic"
	"time"
)

// Consulted only for direct exceptions. Each network snapshot owns its own
// answers so a late reply on a retired interface cannot poison the new cache.
type dnsWatch struct {
	mu      sync.Mutex
	load    func(context.Context) (*originalDNS, error)
	active  *originalDNS
	next    time.Time
	lastErr error
	dirty   atomic.Bool
}

func (o *originalDNS) current(ctx context.Context) (*originalDNS, error) {
	w := o.watch
	if w == nil {
		return o, nil
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if w.dirty.Swap(false) {
		// The same interface name and resolver can belong to a new network.
		w.active = nil
		w.next = time.Time{}
	}
	if time.Now().Before(w.next) {
		return w.active, w.lastErr
	}
	probe, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	candidate, err := w.load(probe)
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if err == nil && (candidate == nil || len(candidate.servers) == 0 || candidate.path == nil) {
		err = errors.New("未找到可用的直连 DNS")
	}
	if err != nil {
		w.active = nil
		w.next = time.Now().Add(500 * time.Millisecond)
		w.lastErr = err
		return nil, err
	}
	if w.active == nil || w.active.pathID != candidate.pathID || !slices.Equal(w.active.servers, candidate.servers) {
		w.active = candidate
	}
	w.lastErr = nil
	w.next = time.Now().Add(2 * time.Second)
	return w.active, nil
}

// Do not block the control loop on a scutil/route subprocess. The next
// local lookup refreshes the path, even inside the usual two-second window.
func (r *packetRouting) networkChanged() {
	if r != nil && r.original != nil && r.original.watch != nil {
		r.original.watch.dirty.Store(true)
	}
}

// A VPN can disappear while a request is in flight. Retry once on a *new*
// resolver snapshot only. Never send a private name to the overseas resolver.
func (o *originalDNS) resolve(ctx context.Context, query []byte) (*originalDNS, []byte, error) {
	snapshot, err := o.current(ctx)
	if err != nil {
		return nil, nil, err
	}
	for attempt := 0; attempt < 2; attempt++ {
		reply, e := dnsThroughServers(ctx, snapshot.path, query, snapshot.servers, true)
		if ctx.Err() != nil {
			return nil, nil, ctx.Err()
		}
		if o.watch == nil {
			return snapshot, reply, e
		}
		current, err := o.current(ctx)
		if err != nil {
			return nil, nil, err
		}
		if current == snapshot {
			return snapshot, reply, e
		}
		snapshot = current
	}
	return nil, nil, errors.New("网络切换中，请重新解析域名")
}

// macOS publishes the supplemental resolver and a newly attached VPN's
// default resolver separately. Re-read both the DNS path and its priority
// within the existing verification deadline. Never modify another resolver.
func verifyResolverPriority(ctx context.Context, r *packetRouting, read func(context.Context) (string, error), delay time.Duration) error {
	failure := errors.New("全局验证：临时 DNS 未取得优先级")
	if r == nil || r.original == nil {
		return failure
	}
	for attempt := 0; attempt < 4; attempt++ {
		if attempt > 0 {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(delay):
			}
			delay *= 2
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		r.networkChanged()
		current, err := r.original.current(ctx)
		if err != nil {
			continue
		}
		config, err := read(ctx)
		if err == nil && r.ownsFullDNS(config, current) {
			return ctx.Err()
		}
	}
	return failure
}
