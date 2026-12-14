package front_test

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/aws/aws-lambda-go/events"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"

	"github.com/iandrewt/homelab/broker/assertion"
	"github.com/iandrewt/homelab/broker/assertion/assertiontest"
	"github.com/iandrewt/homelab/broker/executor"
	"github.com/iandrewt/homelab/broker/front"
	"github.com/iandrewt/homelab/broker/token"
)

type table struct {
	rows  map[string]map[string]types.AttributeValue
	order []string
}

func (t *table) Put(_ context.Context, item map[string]types.AttributeValue) error {
	id := item["id"].(*types.AttributeValueMemberS).Value
	t.rows[id] = item
	t.order = append(t.order, id)
	return nil
}

func (t *table) Get(_ context.Context, id string) (map[string]types.AttributeValue, error) {
	return t.rows[id], nil
}

// The row as the executor's stream delivers it
func (t *table) image(id string) map[string]events.DynamoDBAttributeValue {
	image := map[string]events.DynamoDBAttributeValue{}
	for name, v := range t.rows[id] {
		switch v := v.(type) {
		case *types.AttributeValueMemberS:
			image[name] = events.NewStringAttribute(v.Value)
		case *types.AttributeValueMemberB:
			image[name] = events.NewBinaryAttribute(v.Value)
		case *types.AttributeValueMemberN:
			image[name] = events.NewNumberAttribute(v.Value)
		}
	}
	return image
}

var tagObject = []byte("object 510a21b5efd6492c7bff44cd2ca47037cec8d1bb\ntype commit\n...")

func newFront(t *testing.T) (*front.Front, *table, *assertiontest.Key) {
	key := assertiontest.New(t, "keyring-1")
	rows := &table{rows: map[string]map[string]types.AttributeValue{}}
	return &front.Front{
		Token: func(_ context.Context, raw string) (token.Release, error) {
			if raw != "t1" {
				return token.Release{}, token.ErrRefused
			}
			return token.Release{JTI: "j1", Ref: "refs/tags/image/ymir-amd64-vm/2026.12.1", Kind: "image",
				Subject: "ymir-amd64-vm", Version: "2026.12.1", Commit: "510a21b5efd6492c7bff44cd2ca47037cec8d1bb",
				Environment: "image-release", Run: 100, Attempt: 1}, nil
		},
		Tag:       func([]byte, string, string) (string, error) { return "FA0EEC0AD75D631A3604F92D969C9A8CD3D92830", nil },
		Approvers: []assertion.Approver{key.Approver("keyring")},
		RPID:      assertiontest.RPID,
		Origin:    assertiontest.Origin,
		Keep:      2 * time.Hour,
		Table:     rows,
		Now:       time.Now,
	}, rows, key
}

func call(t *testing.T, f *front.Front, method, path string, in any) (int, map[string]any) {
	body, _ := json.Marshal(in)
	r := events.LambdaFunctionURLRequest{RawPath: path, Body: base64.StdEncoding.EncodeToString(body), IsBase64Encoded: true}
	r.RequestContext.HTTP.Method = method
	response, err := f.Handle(context.Background(), r)
	if err != nil {
		t.Fatal(err)
	}
	var out map[string]any
	_ = json.Unmarshal([]byte(response.Body), &out)
	return response.StatusCode, out
}

// What the front writes is what the executor reads, field for field
func TestTheExecutorReadsWhatTheFrontWrites(t *testing.T) {
	f, rows, key := newFront(t)
	status, out := call(t, f, http.MethodPost, "/api/release", map[string]any{"token": "t1", "tag": tagObject})
	if status != http.StatusOK {
		t.Fatalf("%d %v", status, out)
	}
	request := out["request"].(string)
	status, shown := call(t, f, http.MethodGet, "/api/requests/"+request, nil)
	if status != http.StatusOK || !strings.Contains(shown["statement"].(string), "request="+request+"\n") {
		t.Fatalf("%d %v", status, shown)
	}
	credential := json.RawMessage(key.Assert(assertiontest.Assertion{Text: shown["statement"].(string), Counter: 1}))
	if status, out := call(t, f, http.MethodPost, "/api/approvals", map[string]any{"request": request, "credential": credential}); status != http.StatusOK {
		t.Fatalf("%d %v", status, out)
	}

	opened, err := executor.Row(rows.image(rows.order[0]))
	if want := (executor.RequestRow{ID: request, Token: "t1", Tag: tagObject}); err != nil || !reflect.DeepEqual(opened, want) {
		t.Fatalf("the request reads as %+v, %v", opened, err)
	}
	approval, err := executor.Row(rows.image(rows.order[1]))
	if err != nil {
		t.Fatal(err)
	}
	if a := approval.(executor.AssertionRow); a.Request != request || string(a.Credential) != string(credential) {
		t.Fatalf("the approval reads as %+v", a)
	}
}

// The executor would refuse each of these anyway: the front keeps them out of its stream
func TestNothingRefusedIsWritten(t *testing.T) {
	f, rows, key := newFront(t)
	_, out := call(t, f, http.MethodPost, "/api/release", map[string]any{"token": "t1", "tag": tagObject})
	request := out["request"].(string)
	rows.order = nil
	for name, c := range map[string]struct {
		path string
		in   any
		want int
	}{
		"another token": {"/api/release", map[string]any{"token": "t2", "tag": tagObject}, http.StatusForbidden},
		"an assertion over something else": {"/api/approvals", map[string]any{"request": request,
			"credential": json.RawMessage(key.Assert(assertiontest.Assertion{Text: "approvals/v1/release\n", Counter: 1}))}, http.StatusForbidden},
		"an unknown request": {"/api/approvals", map[string]any{"request": "nope",
			"credential": json.RawMessage(key.Assert(assertiontest.Assertion{Text: "x", Counter: 1}))}, http.StatusNotFound},
		"not JSON": {"/api/approvals", "{", http.StatusBadRequest},
	} {
		t.Run(name, func(t *testing.T) {
			if status, out := call(t, f, http.MethodPost, c.path, c.in); status != c.want || len(rows.order) > 0 {
				t.Fatalf("%d %v, rows %v", status, out, rows.order)
			}
		})
	}
}
