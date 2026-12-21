package assertion_test

import (
	"errors"
	"strings"
	"testing"

	"github.com/iandrewt/homelab/broker/assertion"
	"github.com/iandrewt/homelab/broker/assertion/assertiontest"
	"github.com/iandrewt/homelab/broker/statement"
)

const (
	rpID   = assertiontest.RPID
	origin = assertiontest.Origin
	up, uv = assertiontest.UP, assertiontest.UV
)

var text, _ = statement.Release{
	Request: "r1", Stage: "promote", Kind: "family", Subject: "ymir", Version: "2026.12.6",
	Tag: "ymir/2026.12.6", Signer: "keyring", Commit: "0123456789abcdef", Run: 100, Attempt: 2,
}.Text()

func check(k *assertiontest.Key, a assertiontest.Assertion, counters map[string]uint32) (assertion.Approver, uint32, error) {
	return assertion.Check(k.Assert(a), text, []assertion.Approver{k.Approver("keyring")}, counters, rpID, origin)
}

func TestAnApproverSignsWhatTheySaw(t *testing.T) {
	approver, counter, err := check(assertiontest.New(t, "credential-1"), assertiontest.Assertion{Text: text, Counter: 7}, nil)
	if err != nil || approver.Name != "keyring" || counter != 7 {
		t.Fatalf("got %v, %d, %v", approver.Name, counter, err)
	}
}

func TestRefused(t *testing.T) {
	k := assertiontest.New(t, "credential-1")
	for name, a := range map[string]assertiontest.Assertion{
		"another statement": {Text: strings.Replace(text, "attempt=2", "attempt=3", 1), Counter: 7},
		"no PIN":            {Text: text, Flags: up, Counter: 7},
		"a key that syncs":  {Text: text, Flags: up | uv | assertiontest.BE, Counter: 7},
		"cross-origin":      {Text: text, Counter: 7, Client: map[string]any{"crossOrigin": true}},
		"a top origin":      {Text: text, Counter: 7, Client: map[string]any{"topOrigin": "https://elsewhere.example"}},
		"another origin":    {Text: text, Counter: 7, Client: map[string]any{"origin": "https://d222222abcdef8.cloudfront.net"}},
	} {
		t.Run(name, func(t *testing.T) {
			if _, _, err := check(k, a, nil); !errors.Is(err, assertion.ErrRefused) {
				t.Fatalf("not refused: %v", err)
			}
		})
	}
}

func TestAReplayedCounterIsRefused(t *testing.T) {
	k := assertiontest.New(t, "credential-1")
	_, _, err := check(k, assertiontest.Assertion{Text: text, Counter: 7}, map[string]uint32{string(k.ID): 7})
	if !errors.Is(err, assertion.ErrRefused) {
		t.Fatalf("not refused: %v", err)
	}
}
