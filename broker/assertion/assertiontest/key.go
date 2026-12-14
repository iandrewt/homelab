// Package assertiontest is a YubiKey as a browser reports its assertions, for tests.
package assertiontest

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"maps"
	"testing"

	"github.com/fxamacker/cbor/v2"

	"github.com/iandrewt/homelab/broker/assertion"
	"github.com/iandrewt/homelab/broker/statement"
)

const (
	RPID              = "d111111abcdef8.cloudfront.net"
	Origin            = "https://" + RPID
	UP, UV, BE   byte = 0x01, 0x04, 0x08
	DefaultFlags      = UP | UV
)

type Key struct {
	t       *testing.T
	private *ecdsa.PrivateKey
	ID      []byte
}

func New(t *testing.T, id string) *Key {
	private, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return &Key{t, private, []byte(id)}
}

func (k *Key) Approver(name string) assertion.Approver {
	point, err := k.private.PublicKey.Bytes()
	if err != nil {
		k.t.Fatal(err)
	}
	cose, err := cbor.Marshal(map[int]any{1: 2, 3: -7, -1: 1, -2: point[1:33], -3: point[33:]})
	if err != nil {
		k.t.Fatal(err)
	}
	return assertion.Approver{Name: name, CredentialID: k.ID, PublicKey: cose}
}

// Assertion is what the authenticator and browser say, each part changeable.
type Assertion struct {
	Text    string
	Flags   byte
	Counter uint32
	Client  map[string]any
}

func (k *Key) Assert(a Assertion) []byte {
	if a.Flags == 0 {
		a.Flags = DefaultFlags
	}
	client := map[string]any{
		"type": "webauthn.get", "origin": Origin,
		"challenge": base64.RawURLEncoding.EncodeToString(statement.Challenge(a.Text)),
	}
	maps.Copy(client, a.Client)
	clientData, _ := json.Marshal(client)
	rpHash := sha256.Sum256([]byte(RPID))
	authenticator := binary.BigEndian.AppendUint32(append(rpHash[:], a.Flags), a.Counter)
	clientHash := sha256.Sum256(clientData)
	digest := sha256.Sum256(append(append([]byte{}, authenticator...), clientHash[:]...))
	signature, err := ecdsa.SignASN1(rand.Reader, k.private, digest[:])
	if err != nil {
		k.t.Fatal(err)
	}
	b64 := base64.RawURLEncoding.EncodeToString
	credential, _ := json.Marshal(map[string]any{
		"id": b64(k.ID), "rawId": b64(k.ID), "type": "public-key",
		"response": map[string]string{
			"clientDataJSON": b64(clientData), "authenticatorData": b64(authenticator), "signature": b64(signature),
		},
	})
	return credential
}
