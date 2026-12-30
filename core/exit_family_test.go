package main

import (
	"bytes"
	"context"
	"golang.org/x/net/dns/dnsmessage"
	"net"
	"net/netip"
	"testing"
)

func TestFullFamilyDualStackAndExceptions(t *testing.T) {
	for _, tc := range []struct {
		name                        string
		v6ok, noA, cached, keepAAAA bool
	}{
		{"healthy", true, false, false, true},
		{"fallback", false, false, false, false},
		{"cachedA", false, false, true, false},
		{"onlyV6", false, true, false, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r, remote, direct, local := fullFixture(t)
			f := new(exitFamily)
			f.ipv6.Store(tc.v6ok)
			r.family.Store(f)
			remote.noA = tc.noA
			query := func(name string, kind dnsmessage.Type) dnsmessage.Message {
				raw, err := r.dns(context.Background(), remote, splitQuestion(t, name, kind))
				var reply dnsmessage.Message
				if err != nil || reply.Unpack(raw) != nil || reply.Header.ID != 321 || reply.Header.RCode != dnsmessage.RCodeSuccess || reply.Questions[0].Type != kind {
					t.Fatalf("invalid reply %v", err)
				}
				return reply
			}
			if tc.cached && !hasDNSAnswer(query("dual.example", dnsmessage.TypeA), dnsmessage.TypeA) {
				t.Fatal("lost IPv4")
			}
			result := query("dual.example", dnsmessage.TypeAAAA)
			if hasDNSAnswer(result, dnsmessage.TypeAAAA) != tc.keepAAAA {
				t.Fatal("wrong family")
			}
			if tc.cached && len(remote.calls) != 2 {
				t.Fatal("unnecessary extra lookup")
			}
			if len(local.calls) != 0 || len(direct.calls) != 0 {
				t.Fatal("leaked lookup")
			}
			before := len(remote.calls)
			if !hasDNSAnswer(query("internal.corp.example", dnsmessage.TypeAAAA), dnsmessage.TypeAAAA) || len(local.calls) != 1 || len(remote.calls) != before {
				t.Fatal("changed direct exception")
			}
		})
	}
}

func TestExitFamilyKeepsOriginalOnLookupError(t *testing.T) {
	q := splitQuestion(t, "unavailable.example", dnsmessage.TypeAAAA)
	tunnel := new(packetTestTunnel)
	raw, err := dnsThroughTunnel(context.Background(), tunnel, q)
	if err != nil {
		t.Fatal(err)
	}
	var m dnsmessage.Message
	if err = m.Unpack(raw); err != nil {
		t.Fatal(err)
	}
	f := new(exitFamily)
	got := f.preferIPv4(context.Background(), &packetTestTunnel{fail: true}, m.Questions[0], raw)
	if !bytes.Equal(raw, got) {
		t.Fatal("suppressed IPv6 on failed A lookup")
	}
}

func TestExitFamilyPreservesHTTPSMetadata(t *testing.T) {
	for _, kind := range []dnsmessage.Type{dnsmessage.TypeHTTPS, dnsmessage.TypeSVCB} {
		for _, tc := range []struct{ mandatory, noA, keep bool }{{false, false, false}, {true, false, true}, {false, true, true}} {
			q := dnsmessage.Question{Name: dnsmessage.MustNewName("dual.example."), Type: kind, Class: dnsmessage.ClassINET}
			v6 := netip.MustParseAddr("2001:db8::20").As16()
			svc := dnsmessage.SVCBResource{Priority: 1, Target: dnsmessage.MustNewName(".")}
			svc.SetParam(dnsmessage.SVCParamIPv4Hint, []byte{198, 51, 100, 20})
			svc.SetParam(dnsmessage.SVCParamIPv6Hint, v6[:])
			svc.SetParam(dnsmessage.SVCParamALPN, []byte{2, 'h', '2'})
			svc.SetParam(dnsmessage.SVCParamECH, []byte{5, 1, 2})
			if tc.mandatory {
				svc.SetParam(dnsmessage.SVCParamMandatory, []byte{0, 6})
			}
			answer := dnsmessage.Resource{Header: dnsmessage.ResourceHeader{Name: q.Name, Class: q.Class, TTL: 42}, Body: &svc}
			if kind == dnsmessage.TypeHTTPS {
				answer.Body = &dnsmessage.HTTPSResource{SVCBResource: svc}
			}
			m := dnsmessage.Message{Header: dnsmessage.Header{ID: 42, Response: true, AuthenticData: true}, Questions: []dnsmessage.Question{q}, Answers: []dnsmessage.Resource{answer}}
			raw, err := m.Pack()
			if err != nil {
				t.Fatal(err)
			}
			f := new(exitFamily)
			got := f.preferIPv4(context.Background(), &packetTestTunnel{noA: tc.noA}, q, raw)
			if tc.keep {
				if !bytes.Equal(got, raw) {
					t.Fatal("modified mandatory or v6-only response")
				}
				continue
			}
			var out dnsmessage.Message
			if out.Unpack(got) != nil || out.Header.AuthenticData || out.Header.ID != 42 || len(out.Answers) != 1 {
				t.Fatal("metadata")
			}
			var result dnsmessage.SVCBResource
			if kind == dnsmessage.TypeHTTPS {
				result = out.Answers[0].Body.(*dnsmessage.HTTPSResource).SVCBResource
			} else {
				result = *out.Answers[0].Body.(*dnsmessage.SVCBResource)
			}
			if _, exists := result.GetParam(dnsmessage.SVCParamIPv6Hint); exists {
				t.Fatal("retained IPv6 hint")
			}
			for _, key := range []dnsmessage.SVCParamKey{dnsmessage.SVCParamECH, dnsmessage.SVCParamALPN, dnsmessage.SVCParamIPv4Hint} {
				a, _ := svc.GetParam(key)
				b, _ := result.GetParam(key)
				if !bytes.Equal(a, b) {
					t.Fatal("lost service parameter")
				}
			}
		}
	}
}

func TestExitCheckDialsOnlyIPv6ThroughTunnel(t *testing.T) {
	remote := new(packetTestTunnel)
	c, err := (ipv6Only{remote}).DialContext(context.Background(), "tcp", "dual.example:443")
	if err != nil {
		t.Fatal(err)
	}
	c.Close()
	remote.mu.Lock()
	defer remote.mu.Unlock()
	if len(remote.calls) < 2 || remote.calls[len(remote.calls)-1] != "tcp "+net.JoinHostPort("2001:db8::23", "443") {
		t.Fatal(remote.calls)
	}
}
