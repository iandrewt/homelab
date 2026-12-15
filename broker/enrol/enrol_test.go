package enrol_test

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"strings"
	"testing"

	"github.com/fxamacker/cbor/v2"

	"github.com/iandrewt/homelab/broker/assertion"
	"github.com/iandrewt/homelab/broker/assertion/assertiontest"
	"github.com/iandrewt/homelab/broker/enrol"
)

// made is fido2-cred -M's output for key's new credential, its authenticator data carrying flags.
func made(t *testing.T, key *assertiontest.Key, flags byte) string {
	const attested = 0x40
	cose := key.Approver("").PublicKey
	rpHash := sha256.Sum256([]byte(assertiontest.RPID))
	data := append(rpHash[:], flags|attested, 0, 0, 0, 0)
	data = append(data, make([]byte, 16)...)
	data = binary.BigEndian.AppendUint16(data, uint16(len(key.ID)))
	data = append(append(data, key.ID...), cose...)
	wrapped, err := cbor.Marshal(data)
	if err != nil {
		t.Fatal(err)
	}
	b64 := base64.StdEncoding.EncodeToString
	return strings.Join([]string{
		b64(make([]byte, 32)), assertiontest.RPID, "packed", b64(wrapped), b64(key.ID), b64([]byte("sig")),
	}, "\n") + "\n"
}

func TestAnEnrolledKeyApproves(t *testing.T) {
	key := assertiontest.New(t, "yubikey-a")
	approver, err := enrol.Approver(strings.NewReader(made(t, key, assertiontest.DefaultFlags)), "a", assertiontest.RPID)
	if err != nil {
		t.Fatal(err)
	}
	text := "approvals/v1/release\n"
	credential := key.Assert(assertiontest.Assertion{Text: text, Counter: 1})
	if _, _, err := assertion.Check(credential, text, []assertion.Approver{approver}, nil,
		assertiontest.RPID, assertiontest.Origin); err != nil {
		t.Fatal(err)
	}
}

func TestASyncableCredentialIsRefused(t *testing.T) {
	key := assertiontest.New(t, "passkey")
	_, err := enrol.Approver(strings.NewReader(made(t, key, assertiontest.DefaultFlags|assertiontest.BE)), "a", assertiontest.RPID)
	if !errors.Is(err, enrol.ErrRefused) {
		t.Fatalf("got %v", err)
	}
	t.Log(err)
}
