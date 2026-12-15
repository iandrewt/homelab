package ledger_test

import (
	"context"
	"regexp"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"

	"github.com/iandrewt/homelab/broker/ledger"
)

type expression struct {
	texts  []*string
	names  map[string]string
	values map[string]types.AttributeValue
}

type recorder struct{ expressions []expression }

func (r *recorder) GetItem(context.Context, *dynamodb.GetItemInput, ...func(*dynamodb.Options)) (*dynamodb.GetItemOutput, error) {
	return &dynamodb.GetItemOutput{}, nil
}

func (r *recorder) TransactWriteItems(_ context.Context, in *dynamodb.TransactWriteItemsInput, _ ...func(*dynamodb.Options)) (*dynamodb.TransactWriteItemsOutput, error) {
	for _, item := range in.TransactItems {
		switch {
		case item.Put != nil:
			r.expressions = append(r.expressions, expression{[]*string{item.Put.ConditionExpression}, item.Put.ExpressionAttributeNames, item.Put.ExpressionAttributeValues})
		case item.Update != nil:
			r.expressions = append(r.expressions, expression{[]*string{item.Update.UpdateExpression, item.Update.ConditionExpression}, item.Update.ExpressionAttributeNames, item.Update.ExpressionAttributeValues})
		}
	}
	return &dynamodb.TransactWriteItemsOutput{}, nil
}

func (r *recorder) UpdateItem(_ context.Context, in *dynamodb.UpdateItemInput, _ ...func(*dynamodb.Options)) (*dynamodb.UpdateItemOutput, error) {
	r.expressions = append(r.expressions, expression{[]*string{in.UpdateExpression, in.ConditionExpression}, in.ExpressionAttributeNames, in.ExpressionAttributeValues})
	return &dynamodb.UpdateItemOutput{}, nil
}

var (
	word    = regexp.MustCompile(`[#:]?[A-Za-z_][A-Za-z0-9_]*`)
	grammar = map[string]bool{"SET": true, "AND": true, "OR": true, "attribute_not_exists": true, "if_not_exists": true}
)

// DynamoDB reserves hundreds of words, assertion among them, so every attribute goes by a placeholder; and it
// refuses a placeholder that's undefined, or defined and unused
func TestEveryExpressionIsOneDynamoDBTakes(t *testing.T) {
	db := &recorder{}
	l := ledger.Ledger{DB: db, Table: "ledger"}
	ctx, now := context.Background(), time.Unix(1797300000, 0)
	for _, err := range []error{
		l.Open(ctx, ledger.Request{ID: "r", JTI: "j", Deadline: now.Add(time.Hour).Unix()}),
		l.Approve(ctx, "r", "a", []byte("key"), 7, now),
		l.Activate(ctx, "r", "a"),
	} {
		if err != nil {
			t.Fatal(err)
		}
	}
	for _, e := range db.expressions {
		used := map[string]bool{}
		for _, text := range e.texts {
			for _, w := range word.FindAllString(aws.ToString(text), -1) {
				switch {
				case grammar[w]:
				case w[0] == '#' || w[0] == ':':
					used[w] = true
				default:
					t.Errorf("%q names %s itself", aws.ToString(text), w)
				}
			}
		}
		for w := range used {
			if _, ok := e.names[w]; w[0] == '#' && !ok {
				t.Errorf("%s is undefined", w)
			}
			if _, ok := e.values[w]; w[0] == ':' && !ok {
				t.Errorf("%s is undefined", w)
			}
		}
		for w := range e.names {
			if !used[w] {
				t.Errorf("%s is unused", w)
			}
		}
		for w := range e.values {
			if !used[w] {
				t.Errorf("%s is unused", w)
			}
		}
	}
	if len(db.expressions) != 5 {
		t.Fatalf("%d expressions", len(db.expressions))
	}
}
