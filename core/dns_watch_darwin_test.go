package main

import (
	"fmt"
	"net"
	"strings"
	"testing"
)

func TestResolverRouteFollowsVPNWithoutLoop(t *testing.T) {
	live := "utun6"
	run := func(cmd string, args ...string) (string, error) {
		if cmd == "/usr/sbin/scutil" {
			return "resolver #1\n nameserver[0] : 198.18.0.2\nresolver #2\n nameserver[0] : 192.0.2.53\n", nil
		}
		if cmd != "/sbin/route" {
			t.Fatalf("unexpected command %q", cmd)
		}
		iface := map[string]string{"default": "en0", "198.18.0.2": "utun4", "192.0.2.53": live}[args[len(args)-1]]
		return "interface: " + iface + "\n", nil
	}
	lookup := func(s string) (*net.Interface, error) {
		n, ok := map[string]int{"en0": 3, "utun6": 10, "utun4": 8}[s]
		if !ok {
			return nil, fmt.Errorf("unknown iface")
		}
		return &net.Interface{Name: s, Index: n}, nil
	}
	got, err := readNetworkDNS(run, lookup)
	if err != nil || !strings.Contains(got.pathID, "|utun6#10") {
		t.Fatal("expected company VPN", err)
	}
	live = "utun4"
	got, err = readNetworkDNS(run, lookup)
	if err != nil || !strings.Contains(got.pathID, "|en0#3") {
		t.Fatal("looped into own tunnel", err)
	}
	live = ""
	if _, err = readNetworkDNS(run, lookup); err == nil {
		t.Fatal("lost path must fail closed")
	}
}
