// Package front is what the internet reaches, through CloudFront: it refuses what it can cheaply, and writes
// what's left as rows for the executor, which trusts none of them. It holds no role but its own table's, and
// mails no one.
package front

import (
	"context"
	"crypto/rand"
	"encoding/base32"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/aws/aws-lambda-go/events"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"

	"github.com/iandrewt/homelab/broker/assertion"
	"github.com/iandrewt/homelab/broker/token"
)

// What a release's request may weigh: a token and a tag object, with room to spare
const maxBody = 64 << 10

type Table interface {
	Put(ctx context.Context, item map[string]types.AttributeValue) error
	Get(ctx context.Context, id string) (map[string]types.AttributeValue, error)
}

type Front struct {
	Token     func(ctx context.Context, raw string) (token.Release, error)
	Tag       func(raw []byte, ref, commit string) (string, error)
	Approvers []assertion.Approver
	RPID      string
	Origin    string
	// How long a request's row is kept: its approval window, and then some
	Keep  time.Duration
	Table Table
	Now   func() time.Time
}

type failure struct {
	status int
	err    error
}

func (f failure) Error() string { return f.err.Error() }

func (f *Front) Handle(ctx context.Context, r events.LambdaFunctionURLRequest) (events.LambdaFunctionURLResponse, error) {
	body := []byte(r.Body)
	if r.IsBase64Encoded {
		var err error
		if body, err = base64.StdEncoding.DecodeString(r.Body); err != nil {
			return respond(nil, failure{http.StatusBadRequest, err}), nil
		}
	}
	if len(body) > maxBody {
		return respond(nil, failure{http.StatusRequestEntityTooLarge, errors.New("too large")}), nil
	}
	method, path := r.RequestContext.HTTP.Method, r.RawPath
	var out any
	var err error
	switch {
	case method == http.MethodPost && path == "/api/release":
		out, err = f.release(ctx, body)
	case method == http.MethodGet && strings.HasPrefix(path, "/api/requests/"):
		out, err = f.show(ctx, strings.TrimPrefix(path, "/api/requests/"))
	case method == http.MethodPost && path == "/api/approvals":
		out, err = f.approve(ctx, body)
	default:
		err = failure{http.StatusNotFound, errors.New("no such route")}
	}
	if err != nil {
		slog.WarnContext(ctx, "refused", "method", method, "path", path, "error", err)
	}
	return respond(out, err), nil
}

func (f *Front) release(ctx context.Context, body []byte) (any, error) {
	var in struct {
		Token string `json:"token"`
		Tag   []byte `json:"tag"`
	}
	if err := json.Unmarshal(body, &in); err != nil {
		return nil, failure{http.StatusBadRequest, err}
	}
	release, err := f.Token(ctx, in.Token)
	if err != nil {
		return nil, failure{http.StatusForbidden, err}
	}
	signer, err := f.Tag(in.Tag, release.Ref, release.Commit)
	if err != nil {
		return nil, failure{http.StatusForbidden, err}
	}
	id := newID()
	text, err := release.Statement(id, signer).Text()
	if err != nil {
		return nil, failure{http.StatusForbidden, err}
	}
	err = f.Table.Put(ctx, map[string]types.AttributeValue{
		"id": s(id), "kind": s("request"), "token": s(in.Token), "tag": &types.AttributeValueMemberB{Value: in.Tag},
		"statement": s(text), "expires": n(f.Now().Add(f.Keep).Unix()),
	})
	if err != nil {
		return nil, err
	}
	return map[string]string{"request": id, "page": f.Origin + "/#" + id}, nil
}

func (f *Front) show(ctx context.Context, id string) (any, error) {
	text, err := f.statement(ctx, id)
	if err != nil {
		return nil, err
	}
	credentials := make([]string, len(f.Approvers))
	for i, a := range f.Approvers {
		credentials[i] = base64.RawURLEncoding.EncodeToString(a.CredentialID)
	}
	return map[string]any{"statement": text, "rp_id": f.RPID, "credentials": credentials}, nil
}

func (f *Front) approve(ctx context.Context, body []byte) (any, error) {
	var in struct {
		Request    string          `json:"request"`
		Credential json.RawMessage `json:"credential"`
	}
	if err := json.Unmarshal(body, &in); err != nil {
		return nil, failure{http.StatusBadRequest, err}
	}
	text, err := f.statement(ctx, in.Request)
	if err != nil {
		return nil, err
	}
	// Without the ledger's counters: the executor checks those, and this only keeps junk out of its stream
	if _, _, err := assertion.Check(in.Credential, text, f.Approvers, nil, f.RPID, f.Origin); err != nil {
		return nil, failure{http.StatusForbidden, err}
	}
	err = f.Table.Put(ctx, map[string]types.AttributeValue{
		"id": s(newID()), "kind": s("assertion"), "request": s(in.Request), "credential": s(string(in.Credential)),
		"expires": n(f.Now().Add(f.Keep).Unix()),
	})
	if err != nil {
		return nil, err
	}
	return map[string]string{}, nil
}

func (f *Front) statement(ctx context.Context, id string) (string, error) {
	item, err := f.Table.Get(ctx, id)
	if err != nil {
		return "", err
	}
	kind, _ := item["kind"].(*types.AttributeValueMemberS)
	text, _ := item["statement"].(*types.AttributeValueMemberS)
	if kind == nil || kind.Value != "request" || text == nil {
		return "", failure{http.StatusNotFound, fmt.Errorf("no request %q", id)}
	}
	return text.Value, nil
}

func respond(out any, err error) events.LambdaFunctionURLResponse {
	status := http.StatusOK
	if err != nil {
		var f failure
		status, out = http.StatusInternalServerError, map[string]string{"error": "failed"}
		if errors.As(err, &f) {
			status, out = f.status, map[string]string{"error": f.Error()}
		}
	}
	body, _ := json.Marshal(out)
	return events.LambdaFunctionURLResponse{StatusCode: status, Body: string(body), Headers: map[string]string{
		"Content-Type": "application/json", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff",
		"Content-Security-Policy": "sandbox; default-src 'none'",
	}}
}

// 128 random bits, in the one alphabet a statement's values all take
func newID() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return strings.ToLower(base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(b))
}

func s(v string) types.AttributeValue { return &types.AttributeValueMemberS{Value: v} }
func n(v int64) types.AttributeValue {
	return &types.AttributeValueMemberN{Value: strconv.FormatInt(v, 10)}
}
