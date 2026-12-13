package tag_test

import (
	"bytes"
	"errors"
	"os"
	"os/exec"
	"strings"
	"testing"

	"github.com/ProtonMail/go-crypto/openpgp"

	"github.com/iandrewt/homelab/broker/tag"
)

const ref = "refs/tags/image/ymir-amd64-vm/2026.12.1"

// signedTag is what `git cat-file tag` sends for a tag git and gpg signed with a subkey, as yours is, with
// the subkey's fingerprint.
func signedTag(t *testing.T) (raw []byte, commit, fingerprint string, keyring openpgp.EntityList) {
	home, repo := t.TempDir(), t.TempDir()
	run := func(stdin string, args ...string) []byte {
		cmd := exec.Command(args[0], args[1:]...)
		cmd.Dir, cmd.Stdin = repo, strings.NewReader(stdin)
		cmd.Env = append(os.Environ(), "GNUPGHOME="+home, "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_NOSYSTEM=1")
		out, err := cmd.Output()
		if err != nil {
			t.Fatalf("%v: %v", args, err)
		}
		return out
	}
	run("", "gpg", "--batch", "--passphrase", "", "--quick-gen-key", "Releaser <releaser@example.com>", "ed25519", "cert", "never")
	primary := strings.Split(string(run("", "gpg", "--with-colons", "--list-keys")), "\n")
	for _, line := range primary {
		if fields := strings.Split(line, ":"); fields[0] == "fpr" {
			run("", "gpg", "--batch", "--passphrase", "", "--quick-add-key", fields[9], "ed25519", "sign", "never")
			break
		}
	}
	t.Cleanup(func() { run("", "gpgconf", "--kill", "gpg-agent") })
	run("", "git", "init", "-q")
	for _, setting := range [][2]string{{"user.name", "Releaser"}, {"user.email", "releaser@example.com"}, {"user.signingKey", "releaser@example.com"}} {
		run("", "git", "config", setting[0], setting[1])
	}
	run("", "git", "commit", "-q", "--allow-empty", "-m", "release")
	run("", "git", "tag", "-s", "-m", "ymir 2026.12.1", strings.TrimPrefix(ref, "refs/tags/"))
	commit = strings.TrimSpace(string(run("", "git", "rev-parse", "HEAD")))
	for _, line := range strings.Split(string(run("", "gpg", "--with-colons", "--list-keys")), "\n") {
		if fields := strings.Split(line, ":"); fields[0] == "fpr" {
			fingerprint = fields[9]
		}
	}
	keyring, err := openpgp.ReadArmoredKeyRing(bytes.NewReader(run("", "gpg", "--armor", "--export")))
	if err != nil {
		t.Fatal(err)
	}
	return run("", "git", "cat-file", "tag", strings.TrimPrefix(ref, "refs/tags/")), commit, fingerprint, keyring
}

func TestYourTagNamesTheRelease(t *testing.T) {
	raw, commit, want, keyring := signedTag(t)
	fingerprint, err := tag.Check(raw, ref, commit, keyring)
	if err != nil || fingerprint != want {
		t.Fatalf("signed by %s, not %s: %v", fingerprint, want, err)
	}
}

func TestRefused(t *testing.T) {
	raw, commit, _, keyring := signedTag(t)
	for name, c := range map[string]struct {
		raw         []byte
		ref, commit string
	}{
		"another tag":       {raw, "refs/tags/image/ymir-amd64-vm/2026.12.2", commit},
		"another commit":    {raw, ref, strings.Repeat("0", 40)},
		"an edited message": {bytes.Replace(raw, []byte("ymir 2026.12.1"), []byte("ymir 2026.12.9"), 1), ref, commit},
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := tag.Check(c.raw, c.ref, c.commit, keyring); !errors.Is(err, tag.ErrRefused) {
				t.Fatalf("not refused: %v", err)
			}
		})
	}
}
