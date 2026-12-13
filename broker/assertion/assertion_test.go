package assertion_test

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/fxamacker/cbor/v2"

	"github.com/iandrewt/homelab/broker/assertion"
	"github.com/iandrewt/homelab/broker/statement"
)

const (
	rpID   = "d111111abcdef8.cloudfront.net"
	origin = "https://" + rpID
	up, uv = 0x01, 0x04
	be     = 0x08
)

var text, _ = statement.Management{
	Request: "r1", User: "u-1", PermissionSet: "ManagementAdministrator", Account: "management",
	Until: "2026-12-12T05:00:00Z",
}.Text()

// key is a YubiKey as a browser reports its assertion.
type key struct {
	private *ecdsa.PrivateKey
	id      []byte
}

func newKey(t *testing.T) key {
	private, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return key{private, []byte("credential-1")}
}

func (k key) approvers(t *testing.T) []assertion.Approver {
	point, err := k.private.PublicKey.Bytes()
	if err != nil {
		t.Fatal(err)
	}
	cose, err := cbor.Marshal(map[int]any{1: 2, 3: -7, -1: 1, -2: point[1:33], -3: point[33:]})
	if err != nil {
		t.Fatal(err)
	}
	return []assertion.Approver{{Name: "keyring", CredentialID: k.id, PublicKey: cose}}
}

type assertionOf struct {
	text    string
	flags   byte
	counter uint32
	client  map[string]any
}

func (k key) assert(t *testing.T, a assertionOf) []byte {
	client := map[string]any{
		"type": "webauthn.get", "origin": origin,
		"challenge": base64.RawURLEncoding.EncodeToString(statement.Challenge(a.text)),
	}
	for name, value := range a.client {
		client[name] = value
	}
	clientData, _ := json.Marshal(client)
	rpHash := sha256.Sum256([]byte(rpID))
	authenticator := append(rpHash[:], a.flags)
	authenticator = binary.BigEndian.AppendUint32(authenticator, a.counter)
	clientHash := sha256.Sum256(clientData)
	digest := sha256.Sum256(append(append([]byte{}, authenticator...), clientHash[:]...))
	signature, err := ecdsa.SignASN1(rand.Reader, k.private, digest[:])
	if err != nil {
		t.Fatal(err)
	}
	b64 := base64.RawURLEncoding.EncodeToString
	credential, _ := json.Marshal(map[string]any{
		"id": b64(k.id), "rawId": b64(k.id), "type": "public-key",
		"response": map[string]string{
			"clientDataJSON": b64(clientData), "authenticatorData": b64(authenticator), "signature": b64(signature),
		},
	})
	return credential
}

func TestAnApproverSignsWhatTheySaw(t *testing.T) {
	k := newKey(t)
	approver, counter, err := assertion.Check(k.assert(t, assertionOf{text, up | uv, 7, nil}), text, k.approvers(t), nil, rpID, origin)
	if err != nil || approver.Name != "keyring" || counter != 7 {
		t.Fatalf("got %v, %d, %v", approver.Name, counter, err)
	}
}

func TestRefused(t *testing.T) {
	k := newKey(t)
	for name, a := range map[string]assertionOf{
		"another statement": {strings.Replace(text, "ManagementAdministrator", "Administrator", 1), up | uv, 7, nil},
		"no PIN":            {text, up, 7, nil},
		"a key that syncs":  {text, up | uv | be, 7, nil},
		"cross-origin":      {text, up | uv, 7, map[string]any{"crossOrigin": true}},
		"a top origin":      {text, up | uv, 7, map[string]any{"topOrigin": "https://elsewhere.example"}},
		"another origin":    {text, up | uv, 7, map[string]any{"origin": "https://d222222abcdef8.cloudfront.net"}},
	} {
		t.Run(name, func(t *testing.T) {
			_, _, err := assertion.Check(k.assert(t, a), text, k.approvers(t), nil, rpID, origin)
			if !errors.Is(err, assertion.ErrRefused) {
				t.Fatalf("not refused: %v", err)
			}
		})
	}
}

func TestAReplayedCounterIsRefused(t *testing.T) {
	k := newKey(t)
	counters := map[string]uint32{string(k.id): 7}
	_, _, err := assertion.Check(k.assert(t, assertionOf{text, up | uv, 7, nil}), text, k.approvers(t), counters, rpID, origin)
	if !errors.Is(err, assertion.ErrRefused) {
		t.Fatalf("not refused: %v", err)
	}
}
