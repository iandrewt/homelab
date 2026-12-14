package executor_test

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/aws/aws-lambda-go/events"

	"github.com/iandrewt/homelab/broker/assertion"
	"github.com/iandrewt/homelab/broker/assertion/assertiontest"
	"github.com/iandrewt/homelab/broker/executor"
	"github.com/iandrewt/homelab/broker/ledger"
	"github.com/iandrewt/homelab/broker/statement"
	"github.com/iandrewt/homelab/broker/token"
)

// book keeps the ledger's conditions as DynamoDB's conditional writes do.
type book struct {
	requests map[string]ledger.Request
	tokens   map[string]bool
	counters map[string][3]any // count, previous, assertion
}

func (b *book) Open(_ context.Context, r ledger.Request) error {
	if _, ok := b.requests[r.ID]; ok || b.tokens[r.JTI] {
		return ledger.ErrClaimed
	}
	r.State = ledger.Pending
	b.requests[r.ID], b.tokens[r.JTI] = r, true
	return nil
}

func (b *book) Request(_ context.Context, id string) (ledger.Request, error) {
	r, ok := b.requests[id]
	if !ok {
		return r, ledger.ErrUnknown
	}
	return r, nil
}

func (b *book) Counters(_ context.Context, credentials [][]byte, assertion string) (map[string]uint32, error) {
	counters := map[string]uint32{}
	for _, c := range credentials {
		if v, ok := b.counters[string(c)]; ok {
			counters[string(c)] = v[0].(uint32)
			if v[2] == assertion {
				counters[string(c)] = v[1].(uint32)
			}
		}
	}
	return counters, nil
}

func (b *book) Approve(_ context.Context, id, assertion string, credential []byte, count uint32, now time.Time) error {
	r := b.requests[id]
	c, seen := b.counters[string(credential)]
	if r.State != ledger.Pending || r.Deadline <= now.Unix() || (seen && c[0].(uint32) >= count) {
		return ledger.ErrClaimed
	}
	r.State, r.Assertion = ledger.Approved, assertion
	b.requests[id] = r
	previous := uint32(0)
	if seen {
		previous = c[0].(uint32)
	}
	b.counters[string(credential)] = [3]any{count, previous, assertion}
	return nil
}

func (b *book) Activate(_ context.Context, id, assertion string) error {
	r := b.requests[id]
	if r.State != ledger.Approved || r.Assertion != assertion {
		return ledger.ErrClaimed
	}
	r.State = ledger.Activated
	b.requests[id] = r
	return nil
}

type activation struct{ run, attempt int64 }

type world struct {
	*executor.Executor
	key         *assertiontest.Key
	now         time.Time
	activations []activation
	mail        []string
	failActs    int
}

const commit = "510a21b5efd6492c7bff44cd2ca47037cec8d1bb"

// Each token is a run's attempt at the release's sign-1
func release(raw string) token.Release {
	return token.Release{
		JTI: "jti-" + raw, Ref: "refs/tags/image/ymir-amd64-vm/2026.12.1", Kind: "image", Subject: "ymir-amd64-vm",
		Version: "2026.12.1", Commit: commit, Environment: "image-release", Run: 100, Attempt: int64(len(raw)),
	}
}

func newWorld(t *testing.T) *world {
	w := &world{key: assertiontest.New(t, "keyring-1"), now: time.Date(2026, 12, 15, 9, 0, 0, 0, time.UTC)}
	w.Executor = &executor.Executor{
		Token: func(_ context.Context, raw string) (token.Release, error) {
			if raw == "" {
				return token.Release{}, token.ErrRefused
			}
			return release(raw), nil
		},
		Tag:           func([]byte, string, string) (string, error) { return "FA0EEC0AD75D631A3604F92D969C9A8CD3D92830", nil },
		OnMain:        func(context.Context, string) error { return nil },
		Approvers:     []assertion.Approver{w.key.Approver("keyring")},
		RPID:          assertiontest.RPID,
		Origin:        assertiontest.Origin,
		ApproveWithin: 30 * time.Minute,
		Window:        6 * time.Hour,
		Ledger:        &book{map[string]ledger.Request{}, map[string]bool{}, map[string][3]any{}},
		Activate: func(_ context.Context, run, attempt int64, _ time.Time) error {
			if w.failActs > 0 {
				w.failActs--
				return errors.New("throttled")
			}
			w.activations = append(w.activations, activation{run, attempt})
			return nil
		},
		Mail: func(_ context.Context, subject, body string) error {
			w.mail = append(w.mail, subject)
			return nil
		},
		Now: func() time.Time { return w.now },
	}
	return w
}

// What the executor rebuilds for a request, and so what the page must show for an approval to hold
func (w *world) statement(t *testing.T, id, raw string) string {
	r := release(raw)
	text, err := statement.Release{Request: id, Stage: "release", Kind: r.Kind, Subject: r.Subject, Version: r.Version,
		Tag: "image/ymir-amd64-vm/2026.12.1", Signer: "FA0EEC0AD75D631A3604F92D969C9A8CD3D92830", Commit: commit,
		Run: r.Run, Attempt: r.Attempt}.Text()
	if err != nil {
		t.Fatal(err)
	}
	return text
}

func (w *world) approval(id, request, text string, counter uint32) executor.AssertionRow {
	return executor.AssertionRow{ID: id, Request: request,
		Credential: w.key.Assert(assertiontest.Assertion{Text: text, Counter: counter})}
}

func TestAnApprovalActivatesTheRunThatAsked(t *testing.T) {
	w := newWorld(t)
	ctx := context.Background()
	if err := w.Open(ctx, executor.RequestRow{ID: "r1", Token: "t1"}); err != nil {
		t.Fatal(err)
	}
	if err := w.Approve(ctx, w.approval("a1", "r1", w.statement(t, "r1", "t1"), 1)); err != nil {
		t.Fatal(err)
	}
	if fmt.Sprint(w.activations) != "[{100 2}]" || len(w.mail) != 2 || !strings.HasPrefix(w.mail[1], "Activated") {
		t.Fatalf("activations %v, mail %v", w.activations, w.mail)
	}
}

func TestRefusedAtTheExecutor(t *testing.T) {
	management, _ := statement.Management{Request: "r1", User: "u-1", PermissionSet: "ManagementAdministrator",
		Account: "management", Until: "2026-12-15T10:00:00Z"}.Text()
	for name, attack := range map[string]func(t *testing.T, w *world) error{
		"an assertion over what the front showed instead": func(t *testing.T, w *world) error {
			shown := strings.Replace(w.statement(t, "r1", "t1"), "attempt=2", "attempt=3", 1)
			return w.Approve(context.Background(), w.approval("a1", "r1", shown, 1))
		},
		"a management assertion offered for a release": func(t *testing.T, w *world) error {
			return w.Approve(context.Background(), w.approval("a1", "r1", management, 1))
		},
		"an expired request": func(t *testing.T, w *world) error {
			w.now = w.now.Add(31 * time.Minute)
			return w.Approve(context.Background(), w.approval("a1", "r1", w.statement(t, "r1", "t1"), 1))
		},
		"an unknown request": func(t *testing.T, w *world) error {
			return w.Approve(context.Background(), w.approval("a1", "r9", w.statement(t, "r9", "t1"), 1))
		},
		"a token's second request": func(t *testing.T, w *world) error {
			if err := w.Open(context.Background(), executor.RequestRow{ID: "r2", Token: "t1"}); err != nil {
				return err
			}
			return w.Approve(context.Background(), w.approval("a1", "r2", w.statement(t, "r2", "t1"), 1))
		},
		"a counter that didn't move": func(t *testing.T, w *world) error {
			ctx := context.Background()
			if err := w.Approve(ctx, w.approval("a1", "r1", w.statement(t, "r1", "t1"), 5)); err != nil {
				t.Fatal(err)
			}
			w.activations = nil
			if err := w.Open(ctx, executor.RequestRow{ID: "r2", Token: "t22"}); err != nil {
				t.Fatal(err)
			}
			return w.Approve(ctx, w.approval("a2", "r2", w.statement(t, "r2", "t22"), 5))
		},
		"a second assertion for an activated request": func(t *testing.T, w *world) error {
			ctx := context.Background()
			if err := w.Approve(ctx, w.approval("a1", "r1", w.statement(t, "r1", "t1"), 1)); err != nil {
				t.Fatal(err)
			}
			w.activations = nil
			return w.Approve(ctx, w.approval("a2", "r1", w.statement(t, "r1", "t1"), 2))
		},
	} {
		t.Run(name, func(t *testing.T) {
			w := newWorld(t)
			if err := w.Open(context.Background(), executor.RequestRow{ID: "r1", Token: "t1"}); err != nil {
				t.Fatal(err)
			}
			if err := attack(t, w); !executor.Refused(err) || len(w.activations) > 0 {
				t.Fatalf("not refused: %v, activations %v", err, w.activations)
			}
		})
	}
}

func TestARetriedApprovalActivatesOnce(t *testing.T) {
	w := newWorld(t)
	ctx := context.Background()
	if err := w.Open(ctx, executor.RequestRow{ID: "r1", Token: "t1"}); err != nil {
		t.Fatal(err)
	}
	approval := w.approval("a1", "r1", w.statement(t, "r1", "t1"), 1)
	w.failActs = 1
	if err := w.Approve(ctx, approval); err == nil || executor.Refused(err) {
		t.Fatalf("a failed activation isn't retried: %v", err)
	}
	if err := w.Approve(ctx, approval); err != nil {
		t.Fatal(err)
	}
	if err := w.Approve(ctx, approval); !executor.Refused(err) {
		t.Fatalf("activated twice: %v", err)
	}
	if len(w.activations) != 1 {
		t.Fatalf("activations %v", w.activations)
	}
}

// A row it can't use is passed over; a failure that might pass stops the batch there, for the stream to retry
func TestTheStreamRetriesOnlyWhatMightPass(t *testing.T) {
	w := newWorld(t)
	w.failActs = 1
	if err := w.Open(context.Background(), executor.RequestRow{ID: "r1", Token: "t1"}); err != nil {
		t.Fatal(err)
	}
	s := events.NewStringAttribute
	insert := func(seq string, image map[string]events.DynamoDBAttributeValue) events.DynamoDBEventRecord {
		return events.DynamoDBEventRecord{EventName: "INSERT",
			Change: events.DynamoDBStreamRecord{SequenceNumber: seq, NewImage: image}}
	}
	response, err := w.Handle(context.Background(), events.DynamoDBEvent{Records: []events.DynamoDBEventRecord{
		insert("1", map[string]events.DynamoDBAttributeValue{"id": s("x"), "kind": s("request")}),
		insert("2", map[string]events.DynamoDBAttributeValue{"id": s("a1"), "kind": s("assertion"), "request": s("r1"),
			"credential": s(string(w.approval("a1", "r1", w.statement(t, "r1", "t1"), 1).Credential))}),
		insert("3", map[string]events.DynamoDBAttributeValue{"id": s("y"), "kind": s("unknown")}),
	}})
	if err != nil || len(response.BatchItemFailures) != 1 || response.BatchItemFailures[0].ItemIdentifier != "2" {
		t.Fatalf("got %+v, %v", response, err)
	}
}
