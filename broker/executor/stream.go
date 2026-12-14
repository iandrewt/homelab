package executor

import (
	"context"
	"fmt"
	"log/slog"

	"github.com/aws/aws-lambda-go/events"
)

// Handle takes the front's table's new rows in order. A refused or malformed row is logged and passed over,
// since retrying it changes nothing; any other failure stops the batch there, to be retried from that row.
func (e *Executor) Handle(ctx context.Context, event events.DynamoDBEvent) (events.DynamoDBEventResponse, error) {
	var response events.DynamoDBEventResponse
	for _, record := range event.Records {
		if record.EventName != string(events.DynamoDBOperationTypeInsert) {
			continue
		}
		err := e.row(ctx, record.Change.NewImage)
		switch {
		case err == nil:
		case Refused(err):
			slog.WarnContext(ctx, "refused", "row", record.Change.SequenceNumber, "error", err)
		default:
			slog.ErrorContext(ctx, "failed", "row", record.Change.SequenceNumber, "error", err)
			response.BatchItemFailures = append(response.BatchItemFailures,
				events.DynamoDBBatchItemFailure{ItemIdentifier: record.Change.SequenceNumber})
			return response, nil
		}
	}
	return response, nil
}

func (e *Executor) row(ctx context.Context, image map[string]events.DynamoDBAttributeValue) error {
	field := func(name string, t events.DynamoDBDataType) (events.DynamoDBAttributeValue, error) {
		v, ok := image[name]
		if !ok || v.DataType() != t {
			return v, fmt.Errorf("%w: a row without %s", ErrRefused, name)
		}
		return v, nil
	}
	id, err := field("id", events.DataTypeString)
	if err != nil {
		return err
	}
	kind, err := field("kind", events.DataTypeString)
	if err != nil {
		return err
	}
	switch kind.String() {
	case "request":
		raw, err := field("token", events.DataTypeString)
		if err != nil {
			return err
		}
		tag, err := field("tag", events.DataTypeBinary)
		if err != nil {
			return err
		}
		return e.Open(ctx, RequestRow{ID: id.String(), Token: raw.String(), Tag: tag.Binary()})
	case "assertion":
		request, err := field("request", events.DataTypeString)
		if err != nil {
			return err
		}
		credential, err := field("credential", events.DataTypeString)
		if err != nil {
			return err
		}
		return e.Approve(ctx, AssertionRow{ID: id.String(), Request: request.String(), Credential: []byte(credential.String())})
	}
	return fmt.Errorf("%w: a row of kind %q", ErrRefused, kind.String())
}
