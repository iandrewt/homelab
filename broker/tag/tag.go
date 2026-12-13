// Package tag checks a release's tag as the signing job sends it (`git cat-file tag`): its signature by your
// key says which commit and which name you released. So the executor needs no git, and GitHub's word for
// neither.
package tag

import (
	"bytes"
	"errors"
	"fmt"
	"regexp"
	"strings"

	"github.com/ProtonMail/go-crypto/openpgp"
	"github.com/ProtonMail/go-crypto/openpgp/armor"
	"github.com/ProtonMail/go-crypto/openpgp/packet"
)

const signature = "-----BEGIN PGP SIGNATURE-----"

var (
	ErrRefused = errors.New("refused")
	header     = regexp.MustCompile(`^object ([0-9a-f]{40})\ntype commit\ntag (.+)\ntagger .+$`)
)

// Check returns the fingerprint of the key that signed raw, once it's one of keyring's and the tag names
// ref and commit.
func Check(raw []byte, ref, commit string, keyring openpgp.KeyRing) (string, error) {
	at := bytes.Index(raw, []byte(signature))
	if at < 0 || bytes.Count(raw, []byte(signature)) != 1 {
		return "", fmt.Errorf("%w: not signed", ErrRefused)
	}
	signed, armored := raw[:at], raw[at:]
	head, _, _ := strings.Cut(string(signed), "\n\n")
	fields := header.FindStringSubmatch(head)
	if fields == nil {
		return "", fmt.Errorf("%w: not an annotated tag of a commit", ErrRefused)
	}
	if fields[1] != commit {
		return "", fmt.Errorf("%w: names %.12s, not the run's %.12s", ErrRefused, fields[1], commit)
	}
	if "refs/tags/"+fields[2] != ref {
		return "", fmt.Errorf("%w: is %s, not %s", ErrRefused, fields[2], ref)
	}
	block, err := armor.Decode(bytes.NewReader(armored))
	if err != nil || block.Type != openpgp.SignatureType {
		return "", fmt.Errorf("%w: not a signature: %v", ErrRefused, err)
	}
	sig, _, err := openpgp.VerifyDetachedSignature(keyring, bytes.NewReader(signed), block.Body, nil)
	if err != nil {
		return "", fmt.Errorf("%w: not signed by your key: %v", ErrRefused, err)
	}
	// The key it verified with, as git verify-tag names it: a subkey, where that's what signs
	keys := keyring.KeysByIdUsage(*sig.IssuerKeyId, packet.KeyFlagSign)
	if len(keys) != 1 {
		return "", fmt.Errorf("%w: %d keys share the signer's ID", ErrRefused, len(keys))
	}
	return fmt.Sprintf("%X", keys[0].PublicKey.Fingerprint), nil
}
