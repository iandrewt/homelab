// Package ledger is the executor's own record, in a table the front can't touch: each request, each token
// and each key's counter is claimed once, by a conditional write, so nothing is approved or acted on twice.
package ledger

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/feature/dynamodb/attributevalue"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"

	"github.com/iandrewt/homelab/broker/statement"
)

var (
	ErrClaimed = errors.New("already claimed")
	ErrUnknown = errors.New("no such request")
)

const (
	Pending   = "pending"
	Approved  = "approved"
	Activated = "activated"
)

// Request is what the executor verified when it opened a request, and how far it's got.
type Request struct {
	ID        string            `dynamodbav:"-"`
	JTI       string            `dynamodbav:"jti"`
	Release   statement.Release `dynamodbav:"release"`
	Deadline  int64             `dynamodbav:"deadline"`
	State     string            `dynamodbav:"state"`
	Assertion string            `dynamodbav:"assertion,omitempty"`
}

// DB is what the ledger asks of DynamoDB.
type DB interface {
	GetItem(context.Context, *dynamodb.GetItemInput, ...func(*dynamodb.Options)) (*dynamodb.GetItemOutput, error)
	TransactWriteItems(context.Context, *dynamodb.TransactWriteItemsInput, ...func(*dynamodb.Options)) (*dynamodb.TransactWriteItemsOutput, error)
	UpdateItem(context.Context, *dynamodb.UpdateItemInput, ...func(*dynamodb.Options)) (*dynamodb.UpdateItemOutput, error)
}

type Ledger struct {
	DB    DB
	Table string
}

// Open claims a request and its token's jti together.
func (l Ledger) Open(ctx context.Context, r Request) error {
	r.State = Pending
	request, err := attributevalue.MarshalMap(r)
	if err != nil {
		return err
	}
	request["id"] = s("request/" + r.ID)
	_, err = l.DB.TransactWriteItems(ctx, &dynamodb.TransactWriteItemsInput{TransactItems: []types.TransactWriteItem{
		{Put: &types.Put{TableName: &l.Table, Item: request,
			ConditionExpression: aws.String("attribute_not_exists(#id)"), ExpressionAttributeNames: names("id")}},
		{Put: &types.Put{TableName: &l.Table, Item: map[string]types.AttributeValue{"id": s("token/" + r.JTI), "request": s(r.ID)},
			ConditionExpression: aws.String("attribute_not_exists(#id)"), ExpressionAttributeNames: names("id")}},
	}})
	return claimed(err)
}

func (l Ledger) Request(ctx context.Context, id string) (Request, error) {
	out, err := l.DB.GetItem(ctx, &dynamodb.GetItemInput{
		TableName: &l.Table, Key: key("request/" + id), ConsistentRead: aws.Bool(true),
	})
	if err != nil {
		return Request{}, err
	}
	if out.Item == nil {
		return Request{}, fmt.Errorf("%w: %s", ErrUnknown, id)
	}
	r := Request{ID: id}
	return r, attributevalue.UnmarshalMap(out.Item, &r)
}

// Counters gives each credential's last counter, as it was before assertion claimed it, if it did.
func (l Ledger) Counters(ctx context.Context, credentials [][]byte, assertion string) (map[string]uint32, error) {
	counters := map[string]uint32{}
	for _, credential := range credentials {
		out, err := l.DB.GetItem(ctx, &dynamodb.GetItemInput{
			TableName: &l.Table, Key: key(counterID(credential)), ConsistentRead: aws.Bool(true),
		})
		if err != nil {
			return nil, err
		}
		var c struct {
			Count     uint32 `dynamodbav:"count"`
			Previous  uint32 `dynamodbav:"previous"`
			Assertion string `dynamodbav:"assertion"`
		}
		if err := attributevalue.UnmarshalMap(out.Item, &c); err != nil {
			return nil, err
		}
		counters[string(credential)] = c.Count
		if c.Assertion == assertion {
			counters[string(credential)] = c.Previous
		}
	}
	return counters, nil
}

// Approve claims a pending request, before its deadline, and the credential's counter, for one assertion.
func (l Ledger) Approve(ctx context.Context, id, assertion string, credential []byte, count uint32, now time.Time) error {
	_, err := l.DB.TransactWriteItems(ctx, &dynamodb.TransactWriteItemsInput{TransactItems: []types.TransactWriteItem{
		{Update: &types.Update{
			TableName: &l.Table, Key: key("request/" + id),
			UpdateExpression:          aws.String("SET #state = :approved, #assertion = :assertion"),
			ConditionExpression:       aws.String("#state = :pending AND #deadline > :now"),
			ExpressionAttributeNames:  names("state", "assertion", "deadline"),
			ExpressionAttributeValues: map[string]types.AttributeValue{":approved": s(Approved), ":pending": s(Pending), ":assertion": s(assertion), ":now": n(now.Unix())},
		}},
		{Update: &types.Update{
			TableName: &l.Table, Key: key(counterID(credential)),
			UpdateExpression:          aws.String("SET #previous = if_not_exists(#count, :zero), #count = :count, #assertion = :assertion"),
			ConditionExpression:       aws.String("attribute_not_exists(#id) OR #count < :count"),
			ExpressionAttributeNames:  names("previous", "count", "assertion", "id"),
			ExpressionAttributeValues: map[string]types.AttributeValue{":count": n(int64(count)), ":zero": n(0), ":assertion": s(assertion)},
		}},
	}})
	return claimed(err)
}

// Activate records that what an assertion approved is done.
func (l Ledger) Activate(ctx context.Context, id, assertion string) error {
	_, err := l.DB.UpdateItem(ctx, &dynamodb.UpdateItemInput{
		TableName: &l.Table, Key: key("request/" + id),
		UpdateExpression:          aws.String("SET #state = :activated"),
		ConditionExpression:       aws.String("#state = :approved AND #assertion = :assertion"),
		ExpressionAttributeNames:  names("state", "assertion"),
		ExpressionAttributeValues: map[string]types.AttributeValue{":activated": s(Activated), ":approved": s(Approved), ":assertion": s(assertion)},
	})
	var failed *types.ConditionalCheckFailedException
	if errors.As(err, &failed) {
		return fmt.Errorf("%w: %v", ErrClaimed, err)
	}
	return err
}

func claimed(err error) error {
	var cancelled *types.TransactionCanceledException
	if errors.As(err, &cancelled) {
		for _, reason := range cancelled.CancellationReasons {
			if aws.ToString(reason.Code) == "ConditionalCheckFailed" {
				return fmt.Errorf("%w: %v", ErrClaimed, err)
			}
		}
	}
	return err
}

func counterID(credential []byte) string {
	return "counter/" + base64.RawURLEncoding.EncodeToString(credential)
}

// names stands in for every attribute an expression names, since DynamoDB reserves hundreds of words, assertion
// and state among them, and refuses a name an expression doesn't use
func names(attributes ...string) map[string]string {
	m := make(map[string]string, len(attributes))
	for _, a := range attributes {
		m["#"+a] = a
	}
	return m
}

func key(id string) map[string]types.AttributeValue {
	return map[string]types.AttributeValue{"id": s(id)}
}
func s(v string) types.AttributeValue { return &types.AttributeValueMemberS{Value: v} }
func n(v int64) types.AttributeValue  { return &types.AttributeValueMemberN{Value: fmt.Sprint(v)} }
