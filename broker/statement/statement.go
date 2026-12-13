// Package statement is what you approve: one text, which the page shows you and the executor rebuilds from
// what it checked itself, so the YubiKey signs what you saw. Its first line is its version and purpose, so an
// assertion for one action never passes as another.
package statement

import (
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

const Version = "approvals/v1"

// Every value is one token: no space or newline can make a field read as two
var value = regexp.MustCompile(`^[A-Za-z0-9._:+/@-]{1,160}$`)

type Release struct {
	Request, Stage, Kind, Subject, Version, Tag, Signer, Commit string
	Run, Attempt                                                int64
}

func (r Release) Text() (string, error) {
	return text("release", [][]field{
		{{"request", r.Request}},
		{{"stage", r.Stage}, {r.Kind, r.Subject}, {"version", r.Version}},
		{{"tag", r.Tag}, {"signed-by", r.Signer}},
		{{"commit", r.Commit}},
		{{"run", strconv.FormatInt(r.Run, 10)}, {"attempt", strconv.FormatInt(r.Attempt, 10)}},
	})
}

type Management struct {
	Request, User, PermissionSet, Account, Until string
}

func (m Management) Text() (string, error) {
	return text("management", [][]field{
		{{"request", m.Request}},
		{{"user", m.User}, {"set", m.PermissionSet}, {"account", m.Account}},
		{{"until", m.Until}},
	})
}

// Challenge is the WebAuthn challenge for a statement: its hash, length-prefixed so no statement is a prefix
// of another's.
func Challenge(text string) []byte {
	h := sha256.New()
	_ = binary.Write(h, binary.BigEndian, uint32(len(text)))
	h.Write([]byte(text))
	return h.Sum(nil)
}

type field struct{ name, value string }

func text(action string, lines [][]field) (string, error) {
	var b strings.Builder
	b.WriteString(Version + "/" + action + "\n")
	for _, line := range lines {
		for i, f := range line {
			if !value.MatchString(f.name) || !value.MatchString(f.value) {
				return "", fmt.Errorf("%s isn't one plain value: %q", f.name, f.value)
			}
			if i > 0 {
				b.WriteByte(' ')
			}
			b.WriteString(f.name + "=" + f.value)
		}
		b.WriteByte('\n')
	}
	return b.String(), nil
}
