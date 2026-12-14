package front

import (
	"context"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
)

type Requests struct {
	DB    *dynamodb.Client
	Table string
}

// Put never overwrites: a row once written is the executor's to read as it was
func (r Requests) Put(ctx context.Context, item map[string]types.AttributeValue) error {
	_, err := r.DB.PutItem(ctx, &dynamodb.PutItemInput{
		TableName: &r.Table, Item: item, ConditionExpression: aws.String("attribute_not_exists(id)"),
	})
	return err
}

func (r Requests) Get(ctx context.Context, id string) (map[string]types.AttributeValue, error) {
	out, err := r.DB.GetItem(ctx, &dynamodb.GetItemInput{
		TableName: &r.Table, Key: map[string]types.AttributeValue{"id": &types.AttributeValueMemberS{Value: id}},
	})
	if err != nil {
		return nil, err
	}
	return out.Item, nil
}
