// Package enrol makes an approver from a YubiKey's new credential, as fido2-cred -M prints it.
package enrol

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"fmt"
	"io"

	"github.com/fxamacker/cbor/v2"
	"github.com/go-webauthn/webauthn/protocol"
	"github.com/go-webauthn/webauthn/protocol/webauthncose"

	"github.com/iandrewt/homelab/broker/assertion"
)

var ErrRefused = errors.New("refused")

// Approver reads fido2-cred -M's output: client data hash, RP ID, format, CBOR authenticator data and
// credential ID, each a line, then the attestation, which proves nothing without a vendor's root.
func Approver(r io.Reader, name, rpID string) (assertion.Approver, error) {
	var lines []string
	scanner := bufio.NewScanner(r)
	scanner.Buffer(nil, 1<<20)
	for scanner.Scan() {
		lines = append(lines, scanner.Text())
	}
	if err := scanner.Err(); err != nil {
		return assertion.Approver{}, err
	}
	if len(lines) < 5 {
		return assertion.Approver{}, fmt.Errorf("%w: %d lines, not fido2-cred -M's", ErrRefused, len(lines))
	}
	if lines[1] != rpID {
		return assertion.Approver{}, fmt.Errorf("%w: made for %q, not %q", ErrRefused, lines[1], rpID)
	}
	wrapped, err := base64.StdEncoding.DecodeString(lines[3])
	if err != nil {
		return assertion.Approver{}, err
	}
	var raw []byte
	if err := cbor.Unmarshal(wrapped, &raw); err != nil {
		return assertion.Approver{}, fmt.Errorf("authenticator data: %w", err)
	}
	var data protocol.AuthenticatorData
	if err := data.Unmarshal(raw); err != nil {
		return assertion.Approver{}, err
	}
	id, err := base64.StdEncoding.DecodeString(lines[4])
	if err != nil {
		return assertion.Approver{}, err
	}
	rpHash := sha256.Sum256([]byte(rpID))
	switch {
	case !bytes.Equal(data.RPIDHash, rpHash[:]):
		return assertion.Approver{}, fmt.Errorf("%w: the authenticator signed for another RP", ErrRefused)
	case !data.Flags.HasUserVerified():
		return assertion.Approver{}, fmt.Errorf("%w: no user verification (fido2-cred -v, with a PIN set)", ErrRefused)
	case data.Flags.HasBackupEligible():
		return assertion.Approver{}, fmt.Errorf("%w: a credential that can sync", ErrRefused)
	case !bytes.Equal(data.AttData.CredentialID, id):
		return assertion.Approver{}, fmt.Errorf("%w: the credential ID isn't the authenticator's", ErrRefused)
	}
	if _, err := webauthncose.ParsePublicKey(data.AttData.CredentialPublicKey); err != nil {
		return assertion.Approver{}, fmt.Errorf("public key: %w", err)
	}
	return assertion.Approver{Name: name, CredentialID: id, PublicKey: data.AttData.CredentialPublicKey}, nil
}
