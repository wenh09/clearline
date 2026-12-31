package main

import (
	"encoding/json"
	"testing"
)

func TestHelperClassifiesMissingUplinkAndStopsOnConflicts(t *testing.T) {
	for _, tc := range []struct {
		message string
		retry   bool
	}{
		{`{"event":"error","stage":"refresh","retryable":true,"message":"offline"}`, true},
		{`{"event":"error","stage":"refresh","retryable":false,"message":"dns changed"}`, false},
		{`{"event":"error","stage":"apply","message":"ownership conflict"}`, false},
		{`{"event":"error","stage":"apply","retryable":true}`, false},
	} {
		var reply tunnelReply
		if err := json.Unmarshal([]byte(tc.message), &reply); err != nil {
			t.Fatal(err)
		}
		for _, established := range []bool{false, true} {
			if retryableConnectionError(packetSessionError(reply.failure(), established)) != tc.retry {
				t.Errorf("unexpected recovery decision for %s", tc.message)
			}
		}
	}
}
