module "accounts" {
  source = "../../../modules/accounts"

  providers = { aws = aws.management }
}

data "aws_organizations_organization" "this" {
  provider = aws.management
}

data "aws_ssoadmin_instances" "this" {
  provider = aws.management
}

locals {
  management_id = data.aws_organizations_organization.this.master_account_id

  # A person's session names Identity Center as its issuer, by trusted identity propagation, through
  # every role it chains to; a run's names GitHub, and a service's names nothing
  not_a_person = { StringNotEqualsIfExists = { "aws:OriginIdentity/Issuer" = one(data.aws_ssoadmin_instances.this.arns) } }

  # Every change in a release account is guarded, as the seed's Release SCP makes it a person's
  release_accounts = [
    for slug, account in module.accounts.accounts : module.accounts.ids[slug]
    if account.tier == "release" && contains(keys(module.accounts.ids), slug)
  ]
}

data "aws_caller_identity" "security_tooling" {}

# logging's, which this layer runs after
data "aws_cloudwatch_log_group" "trail" {
  name = "/aws/cloudtrail/management-events"
}

locals {
  security_tooling_id = data.aws_caller_identity.security_tooling.account_id
  tripwires_function  = "arn:aws:lambda:ap-southeast-2:${local.security_tooling_id}:function:tripwires"

  # What the function narrows: changes in the services it guards, bootstrap and root sessions, and
  # anything in a release account. Within the subscription's 1024 characters
  watched_sources = [
    "access-analyzer", "account", "account-access", "cloudtrail", "events", "guardduty", "iam", "identitystore",
    "kms", "lambda", "monitoring", "organizations", "s3", "sns", "sqs", "sso", "sso-directory",
  ]
  watched = join(" || ", concat(
    ["($.readOnly IS FALSE && (${join(" || ", [for s in local.watched_sources : "$.eventSource = \"${s}.*\""])}))"],
    ["($.eventSource = \"logs.*\" && ($.eventName = \"*SubscriptionFilter\" || $.eventName = \"DeleteLogGroup\"))"],
    ["$.eventName = \"AssumeRoot\"", "($.eventName = \"AssumeRole\" && $.requestParameters.roleArn = \"*:role/OrganizationAccountAccessRole\")"],
    ["$.userIdentity.type = \"Root\""],
    [for id in local.release_accounts : "$.recipientAccountId = \"${id}\""],
  ))
}

# Who a session's trusted identity propagation names, by name rather than ID
data "aws_identitystore_users" "people" {
  provider = aws.management

  identity_store_id = one(data.aws_ssoadmin_instances.this.identity_store_ids)
}

data "archive_file" "tripwires" {
  type        = "zip"
  source_file = "${path.module}/tripwires.py"
  output_path = "${path.module}/.terraform/tripwires.zip"
}

resource "aws_iam_role" "tripwires" {
  name = "tripwires"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.security_tooling_id } }
    }]
  })
}

resource "aws_iam_role_policy" "tripwires" {
  role = aws_iam_role.tripwires.id
  name = "tripwires"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.tripwires.arn}:log-stream:*"
      },
      {
        Effect   = "Allow"
        Action   = ["sqs:ChangeMessageVisibility", "sqs:DeleteMessage", "sqs:GetQueueAttributes", "sqs:ReceiveMessage", "sqs:SendMessage"]
        Resource = aws_sqs_queue.tripwires.arn
      },
      {
        Effect   = "Allow"
        Action   = "sns:Publish"
        Resource = aws_sns_topic.tripwires.arn
      },
    ]
  })
}

resource "aws_cloudwatch_log_group" "tripwires" {
  name              = "/aws/lambda/tripwires"
  retention_in_days = 14
}

resource "aws_lambda_function" "tripwires" {
  function_name = "tripwires"
  description   = "Mails the organisation trail's changes to what bounds it, one mail per person, run or alert"
  role          = aws_iam_role.tripwires.arn
  runtime       = "python3.15"
  architectures = ["arm64"]
  handler       = "tripwires.handler"
  filename      = data.archive_file.tripwires.output_path
  code_sha256   = data.archive_file.tripwires.output_base64sha256
  timeout       = 60

  environment {
    variables = {
      ACCOUNTS   = jsonencode({ for slug, id in module.accounts.ids : id => slug })
      MANAGEMENT = local.management_id
      PEOPLE     = jsonencode({ for user in data.aws_identitystore_users.people.users : user.user_id => user.display_name })
      QUEUE      = aws_sqs_queue.tripwires.url
      RELEASE    = jsonencode(local.release_accounts)
      RUNS       = "https://github.com/iandrewt/homelab/actions/runs/"
      TOPIC      = aws_sns_topic.tripwires.arn
    }
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.tripwires.name
  }

  depends_on = [aws_iam_role_policy.tripwires]
}

resource "aws_lambda_permission" "tripwires" {
  function_name = aws_lambda_function.tripwires.function_name
  action        = "lambda:InvokeFunction"
  principal     = "logs.amazonaws.com"
  source_arn    = "${data.aws_cloudwatch_log_group.trail.arn}:*"
}

resource "aws_cloudwatch_log_subscription_filter" "tripwires" {
  name            = "tripwires"
  log_group_name  = data.aws_cloudwatch_log_group.trail.name
  filter_pattern  = "{ ${local.watched} }"
  destination_arn = aws_lambda_function.tripwires.arn

  depends_on = [aws_lambda_permission.tripwires]
}

# Five minutes of an origin's changes are one mail
resource "aws_sqs_queue" "tripwires" {
  name                       = "tripwires"
  visibility_timeout_seconds = 360
  message_retention_seconds  = 345600
  sqs_managed_sse_enabled    = true

  redrive_policy = jsonencode({ deadLetterTargetArn = aws_sqs_queue.undelivered.arn, maxReceiveCount = 3 })
}

resource "aws_sqs_queue" "undelivered" {
  name                      = "tripwires-undelivered"
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true
}

resource "aws_lambda_event_source_mapping" "tripwires" {
  function_name                      = aws_lambda_function.tripwires.arn
  event_source_arn                   = aws_sqs_queue.tripwires.arn
  batch_size                         = 1000
  maximum_batching_window_in_seconds = 300

  scaling_config {
    maximum_concurrency = 2
  }
}

resource "aws_sns_topic" "tripwires" {
  name = "tripwires"
}

resource "aws_sns_topic_subscription" "tripwires" {
  topic_arn = aws_sns_topic.tripwires.arn
  protocol  = "email"
  endpoint  = data.aws_organizations_organization.this.master_account_email
}

check "tripwires_confirmed" {
  assert {
    condition     = !aws_sns_topic_subscription.tripwires.pending_confirmation
    error_message = "Unconfirmed: the tripwires in Security Tooling. Confirm its email."
  }
}

# The mail itself says nothing when it fails
resource "aws_cloudwatch_metric_alarm" "tripwires" {
  for_each = {
    failing     = { namespace = "AWS/Lambda", metric = "Errors", dimensions = { FunctionName = aws_lambda_function.tripwires.function_name } }
    undelivered = { namespace = "AWS/SQS", metric = "ApproximateNumberOfMessagesVisible", dimensions = { QueueName = aws_sqs_queue.undelivered.name } }
  }

  alarm_name        = "tripwires-${each.key}"
  alarm_description = "The trail's tripwires aren't mailing: see /aws/lambda/tripwires in Security Tooling"

  namespace           = each.value.namespace
  metric_name         = each.value.metric
  dimensions          = each.value.dimensions
  statistic           = each.key == "failing" ? "Sum" : "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.tripwires.arn]
}

resource "aws_sns_topic_policy" "tripwires" {
  arn = aws_sns_topic.tripwires.arn

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "AlarmsPublish"
      Effect    = "Allow"
      Principal = { Service = "cloudwatch.amazonaws.com" }
      Action    = "sns:Publish"
      Resource  = aws_sns_topic.tripwires.arn
      Condition = { ArnEquals = { "aws:SourceArn" = [for alarm in aws_cloudwatch_metric_alarm.tripwires : alarm.arn] } }
    }]
  })
}

# An activated run holds Security Tooling, and would silence the tripwires before anything else. What
# they read, the trail itself, is logging's
resource "aws_organizations_policy" "tripwires" {
  provider = aws.management

  name        = "Tripwires"
  description = "What mails a change is changed by a person alone"
  type        = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "SubscriptionIsPeoples"
        Effect    = "Deny"
        Action    = ["logs:DeleteSubscriptionFilter", "logs:PutSubscriptionFilter"]
        Resource  = "${data.aws_cloudwatch_log_group.trail.arn}:*"
        Condition = local.not_a_person
      },
      {
        # The queue's service invokes it, which no SCP binds
        Sid       = "FunctionIsPeoples"
        Effect    = "Deny"
        NotAction = ["lambda:Get*", "lambda:List*"]
        Resource  = [local.tripwires_function, "${local.tripwires_function}:*"]
        Condition = local.not_a_person
      },
      {
        Sid       = "TriggerIsPeoples"
        Effect    = "Deny"
        Action    = ["lambda:CreateEventSourceMapping", "lambda:DeleteEventSourceMapping", "lambda:UpdateEventSourceMapping"]
        Resource  = "*"
        Condition = merge(local.not_a_person, { ArnLike = { "lambda:FunctionArn" = local.tripwires_function } })
      },
      {
        Sid       = "QueuesArePeoples"
        Effect    = "Deny"
        NotAction = ["sqs:ChangeMessageVisibility", "sqs:DeleteMessage", "sqs:GetQueueAttributes", "sqs:GetQueueUrl", "sqs:ReceiveMessage", "sqs:SendMessage"]
        Resource  = "arn:aws:sqs:*:*:tripwires*"
        Condition = local.not_a_person
      },
      {
        # Or a run could take its own changes off the queue before they're mailed
        Sid       = "OnlyTheyReadTheQueue"
        Effect    = "Deny"
        Action    = ["sqs:ChangeMessageVisibility", "sqs:DeleteMessage", "sqs:ReceiveMessage"]
        Resource  = "arn:aws:sqs:*:*:tripwires*"
        Condition = merge(local.not_a_person, { ArnNotLike = { "aws:PrincipalArn" = "arn:aws:iam::*:role/tripwires" } })
      },
      {
        Sid       = "TopicIsPeoples"
        Effect    = "Deny"
        NotAction = ["sns:Get*", "sns:List*", "sns:Publish"]
        Resource  = "arn:aws:sns:*:*:tripwires"
        Condition = local.not_a_person
      },
      {
        Sid       = "AlarmsArePeoples"
        Effect    = "Deny"
        Action    = ["cloudwatch:DeleteAlarms", "cloudwatch:DisableAlarmActions", "cloudwatch:PutMetricAlarm", "cloudwatch:SetAlarmState"]
        Resource  = "arn:aws:cloudwatch:*:*:alarm:tripwires-*"
        Condition = local.not_a_person
      },
      {
        Sid    = "RoleIsPeoples"
        Effect = "Deny"
        Action = [
          "iam:AttachRolePolicy", "iam:CreateRole", "iam:DeleteRole", "iam:DeleteRolePermissionsBoundary", "iam:DeleteRolePolicy",
          "iam:DetachRolePolicy", "iam:PassRole", "iam:PutRolePermissionsBoundary", "iam:PutRolePolicy", "iam:UpdateAssumeRolePolicy",
          "iam:UpdateRole",
        ]
        Resource  = "arn:aws:iam::*:role/tripwires"
        Condition = local.not_a_person
      },
    ]
  })
}

resource "aws_organizations_policy_attachment" "tripwires" {
  provider = aws.management

  policy_id = aws_organizations_policy.tripwires.id
  target_id = local.security_tooling_id
}
