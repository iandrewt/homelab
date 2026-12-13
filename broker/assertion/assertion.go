// Package assertion checks a YubiKey's assertion over a statement against the approvers compiled in: never a
// credential the request names, and never one that syncs.
package assertion

import (
	"bytes"
	"encoding/base64"
	"errors"
	"fmt"
	"slices"

	"github.com/go-webauthn/webauthn/protocol"

	"github.com/iandrewt/homelab/broker/statement"
)

var ErrRefused = errors.New("refused")

type Approver struct {
	Name         string
	CredentialID []byte
	PublicKey    []byte // COSE, as fido2-cred makes it
}

// Check says who approved text, and their key's new counter, which the caller claims in the ledger before
// acting. counters holds each credential's last, by its ID.
func Check(credential []byte, text string, approvers []Approver, counters map[string]uint32, rpID, origin string) (Approver, uint32, error) {
	parsed, err := protocol.ParseCredentialRequestResponseBytes(credential)
	if err != nil {
		return Approver{}, 0, fmt.Errorf("%w: %v", ErrRefused, err)
	}
	i := slices.IndexFunc(approvers, func(a Approver) bool { return bytes.Equal(a.CredentialID, parsed.RawID) })
	if i < 0 {
		return Approver{}, 0, fmt.Errorf("%w: not an approver's key", ErrRefused)
	}
	approver := approvers[i]
	challenge := base64.RawURLEncoding.EncodeToString(statement.Challenge(text))
	// No top origins and no cross-origin: an assertion made inside another origin's frame is refused
	err = parsed.Verify(challenge, rpID, "", []string{origin}, nil, nil, protocol.TopOriginExplicitVerificationMode,
		false, true, true, approver.PublicKey, protocol.SignaturePolicy{})
	if err != nil {
		return Approver{}, 0, fmt.Errorf("%w: assertion: %v", ErrRefused, err)
	}
	data := parsed.Response.AuthenticatorData
	if data.Flags.HasBackupEligible() || data.Flags.HasBackupState() {
		return Approver{}, 0, fmt.Errorf("%w: a key that can sync elsewhere", ErrRefused)
	}
	last := counters[string(approver.CredentialID)]
	if (last != 0 || data.Counter != 0) && data.Counter <= last {
		return Approver{}, 0, fmt.Errorf("%w: counter %d not past %d", ErrRefused, data.Counter, last)
	}
	return approver, data.Counter, nil
}
