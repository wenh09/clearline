package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"os/exec"
	"time"
)

func checkEffectiveDNS(ctx context.Context) error {
	output, err := exec.CommandContext(ctx, "/usr/sbin/scutil", "--dns").Output()
	if err != nil || !effectiveDNSOwned(string(output)) {
		return errors.New("全局验证：其他系统 DNS 仍在生效")
	}
	return nil
}

func checkScopedDNS(ctx context.Context, domains []string) error {
	output, err := exec.CommandContext(ctx, "/usr/sbin/scutil", "--dns").Output()
	if err != nil || !effectiveSplitDNS(string(output), domains) {
		return errors.New("分流验证：AI 域名 DNS 或普通域名的默认 DNS 未生效")
	}
	return nil
}

// Check macOS host resolution itself. This build uses a pure-Go resolver
// internally, which does not exercise mDNSResponder's supplemental rules.
func checkFullDNS(ctx context.Context, r *packetRouting) error {
	err := verifyResolverPriority(ctx, r, func(ctx context.Context) (string, error) {
		output, err := exec.CommandContext(ctx, "/usr/sbin/scutil", "--dns").Output()
		return string(output), err
	}, 250*time.Millisecond)
	if err != nil {
		return err
	}
	var nonce [12]byte
	if _, err = rand.Read(nonce[:]); err != nil {
		return err
	}
	for _, suffix := range []string{"example.com.", "example.net.", "example.org."} {
		name := hex.EncodeToString(nonce[:]) + "." + suffix
		if r.policy.Route(name) != "tunnel" {
			continue
		}
		seen := make(chan struct{}, 1)
		r.original.probes.Store(name, seen)
		defer r.original.probes.Delete(name)
		probe, cancel := context.WithTimeout(ctx, 4*time.Second)
		// This random name need not exist; what matters is where its DNS answer came from.
		cmd := exec.CommandContext(probe, "/usr/bin/dscacheutil", "-q", "host", "-a", "name", name)
		if err := cmd.Start(); err != nil {
			cancel()
			return errors.New("全局验证：无法启动系统 DNS 检查")
		}
		defer cmd.Wait()
		defer cancel()
		select {
		case <-seen:
			return nil
		case <-probe.Done():
			return errors.New("全局验证：系统查询没有经过隧道 DNS")
		}
	}
	return errors.New("全局验证：DNS 检测域名均在直连名单")
}
