// Package executor acts on what the front writes, trusting none of it: a request is opened only once its
// token, tag and commit check out, and approved only by an assertion over the statement the executor rebuilds
// from its own ledger.
package executor

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/iandrewt/homelab/broker/assertion"
	"github.com/iandrewt/homelab/broker/history"
	"github.com/iandrewt/homelab/broker/ledger"
	"github.com/iandrewt/homelab/broker/statement"
	"github.com/iandrewt/homelab/broker/tag"
	"github.com/iandrewt/homelab/broker/token"
)

var ErrRefused = errors.New("refused")

// Refused says whether err is final: what was asked is refused, and asking again changes nothing.
func Refused(err error) bool {
	for _, refusal := range []error{ErrRefused, token.ErrRefused, tag.ErrRefused, assertion.ErrRefused,
		history.ErrNotOnMain, ledger.ErrClaimed, ledger.ErrUnknown} {
		if errors.Is(err, refusal) {
			return true
		}
	}
	return false
}

type Ledger interface {
	Open(ctx context.Context, r ledger.Request) error
	Request(ctx context.Context, id string) (ledger.Request, error)
	Counters(ctx context.Context, credentials [][]byte, assertion string) (map[string]uint32, error)
	Approve(ctx context.Context, id, assertion string, credential []byte, count uint32, now time.Time) error
	Activate(ctx context.Context, id, assertion string) error
}

type Executor struct {
	Token     func(ctx context.Context, raw string) (token.Release, error)
	Tag       func(raw []byte, ref, commit string) (string, error)
	OnMain    func(ctx context.Context, commit string) error
	Approvers []assertion.Approver
	RPID      string
	Origin    string
	// How long you have to approve, and how long an activation holds unless the run removes it first
	ApproveWithin, Window time.Duration
	Ledger                Ledger
	// Activate tags the release's role for a run's attempt until a time, scheduling the untag first
	Activate func(ctx context.Context, run, attempt int64, until time.Time) error
	Mail     func(ctx context.Context, subject, body string) error
	Now      func() time.Time
}

// RequestRow is what the front wrote for a signing job's request.
type RequestRow struct {
	ID    string
	Token string
	Tag   []byte
}

// AssertionRow is what the front wrote for an approval at the page.
type AssertionRow struct {
	ID         string
	Request    string
	Credential []byte
}

func (e *Executor) Open(ctx context.Context, row RequestRow) error {
	release, err := e.Token(ctx, row.Token)
	if err != nil {
		return err
	}
	if err := e.open(ctx, row, release); err != nil {
		if Refused(err) {
			return errors.Join(err, e.Mail(ctx, "Refused: "+release.Ref, fmt.Sprintf(
				"Run %d attempt %d asked to sign at %s, and was refused: %v\n", release.Run, release.Attempt, release.Ref, err)))
		}
		return err
	}
	return nil
}

func (e *Executor) open(ctx context.Context, row RequestRow, release token.Release) error {
	signer, err := e.Tag(row.Tag, release.Ref, release.Commit)
	if err != nil {
		return err
	}
	if err := e.OnMain(ctx, release.Commit); err != nil {
		return err
	}
	s := statement.Release{
		Request: row.ID, Stage: strings.TrimPrefix(release.Environment, release.Kind+"-"), Kind: release.Kind,
		Subject: release.Subject, Version: release.Version, Tag: strings.TrimPrefix(release.Ref, "refs/tags/"),
		Signer: signer, Commit: release.Commit, Run: release.Run, Attempt: release.Attempt,
	}
	text, err := s.Text()
	if err != nil {
		return fmt.Errorf("%w: %v", ErrRefused, err)
	}
	deadline := e.Now().Add(e.ApproveWithin)
	err = e.Ledger.Open(ctx, ledger.Request{ID: row.ID, JTI: release.JTI, Release: s, Deadline: deadline.Unix()})
	if errors.Is(err, ledger.ErrClaimed) {
		// Asked again after a failure: the same token's request is still this one
		opened, readErr := e.Ledger.Request(ctx, row.ID)
		if readErr != nil || opened.JTI != release.JTI || opened.State != ledger.Pending {
			return err
		}
		deadline = time.Unix(opened.Deadline, 0)
	} else if err != nil {
		return err
	}
	return e.Mail(ctx, fmt.Sprintf("Approve %s %s %s (%s)", s.Kind, s.Subject, s.Version, s.Stage), fmt.Sprintf(
		"%s/#%s\n\nUntil %s:\n\n%s", e.Origin, row.ID, deadline.UTC().Format(time.RFC3339), text))
}

func (e *Executor) Approve(ctx context.Context, row AssertionRow) error {
	request, err := e.Ledger.Request(ctx, row.Request)
	if err != nil {
		return err
	}
	if err := e.approve(ctx, row, request); err != nil {
		if Refused(err) {
			return errors.Join(err, e.Mail(ctx, "Refused: approval of "+request.Release.Tag, fmt.Sprintf(
				"An approval of request %s was refused: %v\n", request.ID, err)))
		}
		return err
	}
	return nil
}

func (e *Executor) approve(ctx context.Context, row AssertionRow, request ledger.Request) error {
	retry := request.State == ledger.Approved && request.Assertion == row.ID
	if !retry && request.State != ledger.Pending {
		return fmt.Errorf("%w: request %s is %s", ErrRefused, request.ID, request.State)
	}
	now := e.Now()
	if !retry && !now.Before(time.Unix(request.Deadline, 0)) {
		return fmt.Errorf("%w: request %s expired", ErrRefused, request.ID)
	}
	text, err := request.Release.Text()
	if err != nil {
		return fmt.Errorf("%w: %v", ErrRefused, err)
	}
	credentials := make([][]byte, len(e.Approvers))
	for i, a := range e.Approvers {
		credentials[i] = a.CredentialID
	}
	counters, err := e.Ledger.Counters(ctx, credentials, row.ID)
	if err != nil {
		return err
	}
	approver, count, err := assertion.Check(row.Credential, text, e.Approvers, counters, e.RPID, e.Origin)
	if err != nil {
		return err
	}
	if !retry {
		if err := e.Ledger.Approve(ctx, request.ID, row.ID, approver.CredentialID, count, now); err != nil {
			return err
		}
	}
	until := now.Add(e.Window)
	if err := e.Activate(ctx, request.Release.Run, request.Release.Attempt, until); err != nil {
		return err
	}
	if err := e.Ledger.Activate(ctx, request.ID, row.ID); err != nil {
		return err
	}
	return e.Mail(ctx, fmt.Sprintf("Activated %s %s %s (%s)", request.Release.Kind, request.Release.Subject,
		request.Release.Version, request.Release.Stage), fmt.Sprintf(
		"Run %d attempt %d may sign until %s, approved by %s:\n\n%s",
		request.Release.Run, request.Release.Attempt, until.UTC().Format(time.RFC3339), approver.Name, text))
}
