// The executor: the front's table's stream, checked against the rules compiled in, acted on through the
// roles the rules name.
package main

import (
	"context"
	"log"
	"os"
	"time"

	"github.com/aws/aws-lambda-go/lambda"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/sns"
	"github.com/coreos/go-oidc/v3/oidc"

	"github.com/iandrewt/homelab/broker/executor"
	"github.com/iandrewt/homelab/broker/history"
	"github.com/iandrewt/homelab/broker/ledger"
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
	tokens := token.NewVerifier(r.Token, oidc.NewRemoteKeySet(ctx, token.Keys))
	release := executor.ReleaseRole{Config: aws, Activate: r.Release.Activate, Role: r.Release.Role,
		Expire: r.Release.Expire, Group: r.Release.Group}
	e := &executor.Executor{
		Token: tokens.Release,
		Tag: func(raw []byte, ref, commit string) (string, error) {
			return tag.Check(raw, ref, commit, r.Keyring)
		},
		OnMain:        history.Main{URL: r.Main}.Has,
		Approvers:     r.Approvers,
		RPID:          r.RPID,
		Origin:        r.Origin,
		ApproveWithin: r.ApproveWithin,
		Window:        r.Window,
		Ledger:        ledger.Ledger{DB: dynamodb.NewFromConfig(aws), Table: os.Getenv("LEDGER")},
		Activate:      release.Tag,
		Mail:          executor.Topic{SNS: sns.NewFromConfig(aws), ARN: os.Getenv("TOPIC")}.Mail,
		Now:           time.Now,
	}
	lambda.Start(e.Handle)
}
