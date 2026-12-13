package token_test

import (
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"errors"
	"maps"
	"testing"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"github.com/go-jose/go-jose/v4"
	"github.com/go-jose/go-jose/v4/jwt"

	"github.com/iandrewt/homelab/broker/token"
)

var rules = token.Rules{
	Audience: "approvals", Repository: "owner/homelab", RepositoryID: "100", ActorID: "200",
	Workflow: ".github/workflows/images.yml",
}

const ref = "refs/tags/image/ymir-amd64-vm/2026.12.1"

// release is the claims GitHub gives a job of images.yml run for a release's tag.
func release() map[string]any {
	now := time.Now()
	return map[string]any{
		"iss": token.Issuer, "aud": "approvals", "sub": "repo:owner/homelab:environment:image-release",
		"jti": "j-1", "iat": now.Unix(), "nbf": now.Unix(), "exp": now.Add(5 * time.Minute).Unix(),
		"ref": ref, "ref_type": "tag", "sha": "510a21b5efd6492c7bff44cd2ca47037cec8d1bb",
		"repository_id": "100", "actor_id": "200", "event_name": "push", "environment": "image-release",
		"job_workflow_ref": "owner/homelab/.github/workflows/images.yml@" + ref,
		"workflow_ref":     "owner/homelab/.github/workflows/images.yml@" + ref,
		"run_id":           "12345", "run_attempt": "2",
	}
}

func sign(t *testing.T, key *rsa.PrivateKey, claims map[string]any) string {
	signer, err := jose.NewSigner(jose.SigningKey{Algorithm: jose.RS256, Key: key}, nil)
	if err != nil {
		t.Fatal(err)
	}
	raw, err := jwt.Signed(signer).Claims(claims).Serialize()
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func TestAReleasesTokenSaysWhatItReleases(t *testing.T) {
	key, _ := rsa.GenerateKey(rand.Reader, 2048)
	verifier := token.NewVerifier(rules, &oidc.StaticKeySet{PublicKeys: []crypto.PublicKey{key.Public()}})
	got, err := verifier.Release(context.Background(), sign(t, key, release()))
	want := token.Release{
		JTI: "j-1", Ref: ref, Kind: "image", Subject: "ymir-amd64-vm", Version: "2026.12.1",
		Commit: "510a21b5efd6492c7bff44cd2ca47037cec8d1bb", Environment: "image-release", Run: 12345, Attempt: 2,
	}
	if err != nil || got != want {
		t.Fatalf("got %+v, %v", got, err)
	}
}

func TestRefused(t *testing.T) {
	key, _ := rsa.GenerateKey(rand.Reader, 2048)
	verifier := token.NewVerifier(rules, &oidc.StaticKeySet{PublicKeys: []crypto.PublicKey{key.Public()}})
	for name, change := range map[string]map[string]any{
		"another audience":           {"aud": "sts.amazonaws.com"},
		"another kind's environment": {"environment": "extension-release"},
		"a workflow it calls":        {"job_workflow_ref": "owner/homelab/.github/workflows/sign.yml@" + ref},
		"a branch":                   {"ref": "refs/heads/main", "ref_type": "branch"},
		"no jti":                     {"jti": nil},
	} {
		t.Run(name, func(t *testing.T) {
			claims := release()
			maps.Copy(claims, change)
			for name, value := range claims {
				if value == nil {
					delete(claims, name)
				}
			}
			if _, err := verifier.Release(context.Background(), sign(t, key, claims)); !errors.Is(err, token.ErrRefused) {
				t.Fatalf("not refused: %v", err)
			}
		})
	}
}
