package executor

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/credentials/stscreds"
	"github.com/aws/aws-sdk-go-v2/service/iam"
	iamtypes "github.com/aws/aws-sdk-go-v2/service/iam/types"
	"github.com/aws/aws-sdk-go-v2/service/scheduler"
	schedulertypes "github.com/aws/aws-sdk-go-v2/service/scheduler/types"
	"github.com/aws/aws-sdk-go-v2/service/sns"
	"github.com/aws/aws-sdk-go-v2/service/sts"
)

// The two tags images-release's boundary reads, and nothing else may be written
const (
	runTag     = "activation-run"
	attemptTag = "activation-attempt"
)

// ReleaseRole activates a release through the team's own role for the broker, in the release's account.
type ReleaseRole struct {
	Config aws.Config
	// ReleaseActivate, which may only tag Role with the two keys and schedule their removal as Expire
	Activate string
	Role     string
	Expire   string
	Group    string
}

func (r ReleaseRole) Tag(ctx context.Context, run, attempt int64, until time.Time) error {
	config := r.Config.Copy()
	config.Credentials = aws.NewCredentialsCache(stscreds.NewAssumeRoleProvider(sts.NewFromConfig(r.Config), r.Activate,
		func(o *stscreds.AssumeRoleOptions) { o.RoleSessionName = fmt.Sprintf("release-%d-%d", run, attempt) }))
	if err := r.expire(ctx, scheduler.NewFromConfig(config), until); err != nil {
		return fmt.Errorf("scheduling the untag: %w", err)
	}
	roles := iam.NewFromConfig(config)
	want := map[string]string{runTag: strconv.FormatInt(run, 10), attemptTag: strconv.FormatInt(attempt, 10)}
	tags := []iamtypes.Tag{}
	for k, v := range want {
		tags = append(tags, iamtypes.Tag{Key: aws.String(k), Value: aws.String(v)})
	}
	if _, err := roles.TagRole(ctx, &iam.TagRoleInput{RoleName: &r.Role, Tags: tags}); err != nil {
		return err
	}
	role, err := roles.GetRole(ctx, &iam.GetRoleInput{RoleName: &r.Role})
	if err != nil {
		return err
	}
	for _, t := range role.Role.Tags {
		if v, ok := want[aws.ToString(t.Key)]; ok && v == aws.ToString(t.Value) {
			delete(want, aws.ToString(t.Key))
		}
	}
	if len(want) > 0 {
		return fmt.Errorf("%s doesn't hold %v after tagging", r.Role, want)
	}
	return nil
}

// One schedule per role, since the role holds one activation at a time: each moves it
func (r ReleaseRole) expire(ctx context.Context, schedules *scheduler.Client, until time.Time) error {
	input, err := json.Marshal(map[string]any{"RoleName": r.Role, "TagKeys": []string{runTag, attemptTag}})
	if err != nil {
		return err
	}
	name := r.Role + "-expiry"
	expression := "at(" + until.UTC().Format("2006-01-02T15:04:05") + ")"
	target := &schedulertypes.Target{
		Arn: aws.String("arn:aws:scheduler:::aws-sdk:iam:untagRole"), RoleArn: &r.Expire, Input: aws.String(string(input)),
	}
	window := &schedulertypes.FlexibleTimeWindow{Mode: schedulertypes.FlexibleTimeWindowModeOff}
	_, err = schedules.UpdateSchedule(ctx, &scheduler.UpdateScheduleInput{
		Name: &name, GroupName: &r.Group, ScheduleExpression: &expression, ScheduleExpressionTimezone: aws.String("UTC"),
		Target: target, FlexibleTimeWindow: window, ActionAfterCompletion: schedulertypes.ActionAfterCompletionDelete,
	})
	var missing *schedulertypes.ResourceNotFoundException
	if errors.As(err, &missing) {
		_, err = schedules.CreateSchedule(ctx, &scheduler.CreateScheduleInput{
			Name: &name, GroupName: &r.Group, ScheduleExpression: &expression, ScheduleExpressionTimezone: aws.String("UTC"),
			Target: target, FlexibleTimeWindow: window, ActionAfterCompletion: schedulertypes.ActionAfterCompletionDelete,
		})
	}
	return err
}

type Topic struct {
	SNS *sns.Client
	ARN string
}

func (t Topic) Mail(ctx context.Context, subject, body string) error {
	if len(subject) > 100 {
		subject = subject[:100]
	}
	_, err := t.SNS.Publish(ctx, &sns.PublishInput{TopicArn: &t.ARN, Subject: &subject, Message: &body})
	return err
}
