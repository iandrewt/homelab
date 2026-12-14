// The front: CloudFront's /api/*, writing what passes its checks to the requests table.
package main

import (
	"context"
	"log"
	"os"
	"time"

	"github.com/aws/aws-lambda-go/lambda"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/coreos/go-oidc/v3/oidc"

	"github.com/iandrewt/homelab/broker/front"
	"github.com/iandrewt/homelab/broker/rules"
	"github.com/iandrewt/homelab/broker/tag"
	"github.com/iandrewt/homelab/broker/token"
)

func main() {
	ctx := context.Background()
	r, err := rules.Load()
	if err != nil {
		log.Fatal(err)
	}
	aws, err := config.LoadDefaultConfig(ctx)
	if err != nil {
		log.Fatal(err)
	}
	f := &front.Front{
		Token: token.NewVerifier(r.Token, oidc.NewRemoteKeySet(ctx, token.Keys)).Release,
		Tag: func(raw []byte, ref, commit string) (string, error) {
			return tag.Check(raw, ref, commit, r.Keyring)
		},
		Approvers: r.Approvers,
		RPID:      r.RPID,
		Origin:    r.Origin,
		Keep:      r.ApproveWithin + time.Hour,
		Table:     front.Requests{DB: dynamodb.NewFromConfig(aws), Table: os.Getenv("REQUESTS")},
		Now:       time.Now,
	}
	lambda.Start(f.Handle)
}
