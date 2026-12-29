package main

import (
	"context"
	"errors"
	"slices"
	"sync"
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
