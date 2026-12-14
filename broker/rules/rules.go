// Package rules is what the broker trusts, compiled into its signed build: who may ask, who may approve,
// your key, and what an approval opens.
package rules

import (
	"bytes"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/ProtonMail/go-crypto/openpgp"

	"github.com/iandrewt/homelab/broker/assertion"
	"github.com/iandrewt/homelab/broker/token"
)

var (
	//go:embed rules.json
	rulesJSON []byte
	// A copy of .github/signing-key.asc, which CI keeps the same
	//go:embed keyring.asc
	keyringASC []byte
)

type Rules struct {
	Token     token.Rules
	Main      string // where the repository's main is fetched from
	RPID      string
	Origin    string
	Approvers []assertion.Approver
	Keyring   openpgp.EntityList
	Release   Release
	// How long you have to approve a request, and how long an activation holds unless its run ends it
	ApproveWithin, Window time.Duration
}

type Release struct {
	Activate string `json:"activate"`
	Role     string `json:"role"`
	Expire   string `json:"expire"`
	Group    string `json:"schedule_group"`
}

func Load() (Rules, error) {
	var f struct {
		Repository   string `json:"repository"`
		RepositoryID string `json:"repository_id"`
		ActorID      string `json:"actor_id"`
		Workflow     string `json:"workflow"`
		Audience     string `json:"audience"`
		RPID         string `json:"rp_id"`
		Approvers    []struct {
			Name         string `json:"name"`
			CredentialID string `json:"credential_id"`
			PublicKey    string `json:"public_key"`
		} `json:"approvers"`
		Release       Release `json:"release"`
		ApproveWithin string  `json:"approve_within"`
		Window        string  `json:"window"`
	}
	if err := json.Unmarshal(rulesJSON, &f); err != nil {
		return Rules{}, err
	}
	r := Rules{
		Token: token.Rules{Audience: f.Audience, Repository: f.Repository, RepositoryID: f.RepositoryID,
			ActorID: f.ActorID, Workflow: f.Workflow},
		Main: "https://github.com/" + f.Repository + ".git", RPID: f.RPID, Origin: "https://" + f.RPID, Release: f.Release,
	}
	var errs []error
	for name, v := range map[string]string{"repository": f.Repository, "repository_id": f.RepositoryID,
		"actor_id": f.ActorID, "workflow": f.Workflow, "audience": f.Audience, "rp_id": f.RPID,
		"release.activate": f.Release.Activate, "release.role": f.Release.Role, "release.expire": f.Release.Expire,
		"release.schedule_group": f.Release.Group} {
		if v == "" {
			errs = append(errs, fmt.Errorf("%s is unset", name))
		}
	}
	var err error
	if r.ApproveWithin, err = time.ParseDuration(f.ApproveWithin); err != nil {
		errs = append(errs, fmt.Errorf("approve_within: %w", err))
	}
	if r.Window, err = time.ParseDuration(f.Window); err != nil {
		errs = append(errs, fmt.Errorf("window: %w", err))
	}
	for _, a := range f.Approvers {
		id, idErr := base64.RawURLEncoding.DecodeString(a.CredentialID)
		key, keyErr := base64.RawURLEncoding.DecodeString(a.PublicKey)
		if idErr != nil || keyErr != nil || a.Name == "" {
			errs = append(errs, fmt.Errorf("approver %q: %v", a.Name, errors.Join(idErr, keyErr)))
		}
		r.Approvers = append(r.Approvers, assertion.Approver{Name: a.Name, CredentialID: id, PublicKey: key})
	}
	if r.Keyring, err = openpgp.ReadArmoredKeyRing(bytes.NewReader(keyringASC)); err != nil {
		errs = append(errs, fmt.Errorf("keyring: %w", err))
	}
	return r, errors.Join(errs...)
}
