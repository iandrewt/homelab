// Package token verifies a signing job's GitHub OIDC token against GitHub's keys and the release's rules: what
// it may ask for is decided here, never by what the request says.
package token

import (
	"context"
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"

	"github.com/coreos/go-oidc/v3/oidc"

	"github.com/iandrewt/homelab/broker/statement"
)

const (
	Issuer = "https://token.actions.githubusercontent.com"
	Keys   = Issuer + "/.well-known/jwks"
)

var (
	ErrRefused   = errors.New("refused")
	tag          = regexp.MustCompile(`^refs/tags/(image|extension)/([a-z0-9-]{1,64})/([0-9A-Za-z.+~-]{1,64})$`)
	commit       = regexp.MustCompile(`^[0-9a-f]{40}$`)
	environments = map[string]bool{"image-release": true, "image-promote": true, "extension-release": true, "extension-promote": true}
)

type Rules struct {
	Audience     string
	Repository   string // owner/name, as job_workflow_ref names it
	RepositoryID string
	ActorID      string
	Workflow     string // .github/workflows/images.yml
}

// Release is what the token says about the run asking, and nothing the request says.
type Release struct {
	JTI, Ref, Kind, Subject, Version, Commit, Environment string
	Run, Attempt                                          int64
}

type claims struct {
	JTI            string `json:"jti"`
	Subject        string `json:"sub"`
	IssuedAt       *int64 `json:"iat"`
	NotBefore      *int64 `json:"nbf"`
	Ref            string `json:"ref"`
	RefType        string `json:"ref_type"`
	SHA            string `json:"sha"`
	RepositoryID   string `json:"repository_id"`
	ActorID        string `json:"actor_id"`
	EventName      string `json:"event_name"`
	Environment    string `json:"environment"`
	JobWorkflowRef string `json:"job_workflow_ref"`
	WorkflowRef    string `json:"workflow_ref"`
	RunID          string `json:"run_id"`
	RunAttempt     string `json:"run_attempt"`
}

type Verifier struct {
	rules    Rules
	verifier *oidc.IDTokenVerifier
}

func NewVerifier(rules Rules, keys oidc.KeySet) *Verifier {
	return &Verifier{rules, oidc.NewVerifier(Issuer, keys, &oidc.Config{
		ClientID: rules.Audience, SupportedSigningAlgs: []string{oidc.RS256},
	})}
}

func (v *Verifier) Release(ctx context.Context, raw string) (Release, error) {
	verified, err := v.verifier.Verify(ctx, raw)
	if err != nil {
		return Release{}, fmt.Errorf("%w: token: %v", ErrRefused, err)
	}
	var c claims
	if err := verified.Claims(&c); err != nil {
		return Release{}, fmt.Errorf("%w: token: %v", ErrRefused, err)
	}
	ref := tag.FindStringSubmatch(c.Ref)
	run, runErr := strconv.ParseInt(c.RunID, 10, 64)
	attempt, attemptErr := strconv.ParseInt(c.RunAttempt, 10, 64)
	workflow := v.rules.Repository + "/" + v.rules.Workflow + "@" + c.Ref
	var wrong []string
	for _, check := range []struct {
		name string
		ok   bool
	}{
		{"claims", c.JTI != "" && c.Subject != "" && c.IssuedAt != nil && c.NotBefore != nil},
		{"repository_id", c.RepositoryID == v.rules.RepositoryID},
		{"actor_id", c.ActorID == v.rules.ActorID},
		{"event_name", c.EventName == "push"},
		{"ref", ref != nil && c.RefType == "tag"},
		{"job_workflow_ref", c.JobWorkflowRef == workflow},
		{"workflow_ref", c.WorkflowRef == workflow},
		{"environment", environments[c.Environment]},
		{"sha", commit.MatchString(c.SHA)},
		{"run", runErr == nil && attemptErr == nil && run > 0 && attempt > 0},
	} {
		if !check.ok {
			wrong = append(wrong, check.name)
		}
	}
	if wrong != nil {
		return Release{}, fmt.Errorf("%w: token's %s not a release's", ErrRefused, strings.Join(wrong, ", "))
	}
	if !strings.HasPrefix(c.Environment, ref[1]+"-") {
		return Release{}, fmt.Errorf("%w: an %s in %s", ErrRefused, ref[1], c.Environment)
	}
	return Release{
		JTI: c.JTI, Ref: c.Ref, Kind: ref[1], Subject: ref[2], Version: ref[3], Commit: c.SHA,
		Environment: c.Environment, Run: run, Attempt: attempt,
	}, nil
}

// Statement is what you approve for this release: the same for the front, which shows it, and the executor,
// which rebuilds it.
func (r Release) Statement(request, signer string) statement.Release {
	return statement.Release{
		Request: request, Stage: strings.TrimPrefix(r.Environment, r.Kind+"-"), Kind: r.Kind, Subject: r.Subject,
		Version: r.Version, Tag: strings.TrimPrefix(r.Ref, "refs/tags/"), Signer: signer, Commit: r.Commit,
		Run: r.Run, Attempt: r.Attempt,
	}
}
