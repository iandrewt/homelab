data "aws_organizations_organization" "this" {
  provider = aws.management
}

data "aws_ssoadmin_instances" "this" {
  provider = aws.management
}

locals {
  identity_store = one(data.aws_ssoadmin_instances.this.identity_store_ids)

  # A person's session names Identity Center as its issuer, by trusted identity propagation, through
  # every role it chains to; a run's names GitHub, and a service's names nothing
  not_a_person = { StringNotEqualsIfExists = { "aws:OriginIdentity/Issuer" = one(data.aws_ssoadmin_instances.this.arns) } }
}

data "aws_caller_identity" "security_tooling" {}

# logging's, which this layer runs after
data "aws_cloudwatch_log_group" "trail" {
  name = "/aws/cloudtrail/management-events"
}

locals {
  security_tooling_id = data.aws_caller_identity.security_tooling.account_id
  tripwires_functions = "arn:aws:lambda:ap-southeast-2:${local.security_tooling_id}:function:tripwires*"

  # Every write, and bootstrap and root sessions: the function narrows them by what the organisation
  # says as it runs, so a new account changes nothing here
  watched = join(" || ", [
    "$.readOnly IS FALSE",
    "$.eventName = \"AssumeRoot\"",
    "($.eventName = \"AssumeRole\" && $.requestParameters.roleArn = \"*:role/OrganizationAccountAccessRole\")",
    "$.userIdentity.type = \"Root\"",
  ])

  environment = {
    IDENTITY_STORE = local.identity_store
    QUEUE          = aws_sqs_queue.tripwires.url
    RUNS           = "https://github.com/iandrewt/homelab/actions/runs/"
    TOPIC          = aws_sns_topic.tripwires.arn
    TRAIL          = data.aws_cloudwatch_log_group.trail.name
  }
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
        Action   = ["sqs:DeleteMessage", "sqs:GetQueueAttributes", "sqs:ReceiveMessage", "sqs:SendMessage"]
        Resource = aws_sqs_queue.tripwires.arn
      },
      {
        Effect   = "Allow"
        Action   = "sns:Publish"
        Resource = aws_sns_topic.tripwires.arn
      },
      {
        # Security Tooling reads them as a delegated administrator
        Effect   = "Allow"
        Action   = ["organizations:DescribeOrganization", "organizations:ListAccounts", "organizations:ListPolicies", "organizations:ListTargetsForPolicy"]
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = "identitystore:DescribeUser"
        Resource = [
          "arn:aws:identitystore::${data.aws_organizations_organization.this.master_account_id}:identitystore/${local.identity_store}",
          "arn:aws:identitystore:::user/*",
        ]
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
  description   = "Queues what the organisation trail logs that changes what bounds it"
  role          = aws_iam_role.tripwires.arn
  runtime       = "python3.15"
  architectures = ["arm64"]
  handler       = "tripwires.ingest"
  filename      = data.archive_file.tripwires.output_path
  code_sha256   = data.archive_file.tripwires.output_base64sha256
  timeout       = 60

  environment {
    variables = local.environment
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.tripwires.name
  }

  depends_on = [aws_iam_role_policy.tripwires]
}

resource "aws_lambda_function" "digest" {
  function_name = "tripwires-digest"
  description   = "Mails what the tripwires queued, one mail per person, run or alert"
  role          = aws_iam_role.tripwires.arn
  runtime       = "python3.15"
  architectures = ["arm64"]
  handler       = "tripwires.digest"
  filename      = data.archive_file.tripwires.output_path
  code_sha256   = data.archive_file.tripwires.output_base64sha256
  timeout       = 60

  environment {
    variables = local.environment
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

# Five minutes of an origin's changes are one mail, or two where its pollers split them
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
  function_name                      = aws_lambda_function.digest.arn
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

data "onepassword_vault" "security" {
  name = "Security"
}

data "onepassword_item" "alerts" {
  vault = data.onepassword_vault.security.uuid
  title = "Security Mailbox - Alerts"
}

resource "aws_sns_topic_subscription" "tripwires" {
  topic_arn = aws_sns_topic.tripwires.arn
  protocol  = "email"
  endpoint  = nonsensitive(data.onepassword_item.alerts.section_map["mailbox"].field_map["address"].value)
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
    failing     = { namespace = "AWS/Lambda", metric = "Errors", statistic = "Sum", threshold = 1, dimensions = { FunctionName = aws_lambda_function.tripwires.function_name } }
    stalled     = { namespace = "AWS/SQS", metric = "ApproximateAgeOfOldestMessage", statistic = "Maximum", threshold = 900, dimensions = { QueueName = aws_sqs_queue.tripwires.name } }
    undelivered = { namespace = "AWS/SQS", metric = "ApproximateNumberOfMessagesVisible", statistic = "Maximum", threshold = 1, dimensions = { QueueName = aws_sqs_queue.undelivered.name } }
  }

  alarm_name        = "tripwires-${each.key}"
  alarm_description = "The trail's tripwires aren't mailing: see /aws/lambda/tripwires in Security Tooling"

  namespace           = each.value.namespace
  metric_name         = each.value.metric
  dimensions          = each.value.dimensions
  statistic           = each.value.statistic
  period              = 300
  evaluation_periods  = 1
  threshold           = each.value.threshold
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.tripwires.arn]
}

# Nothing to mail and nothing delivered look the same to them. An hour holds hundreds of events, however quiet the day
resource "aws_cloudwatch_metric_alarm" "quiet" {
  alarm_name        = "tripwires-quiet"
  alarm_description = "The organisation's trail has delivered nothing for an hour, so the tripwires see nothing: check its status in CloudTrail"

  namespace           = "AWS/Logs"
  metric_name         = "IncomingLogEvents"
  dimensions          = { LogGroupName = data.aws_cloudwatch_log_group.trail.name }
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "breaching"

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
      Condition = { ArnEquals = { "aws:SourceArn" = concat(values(aws_cloudwatch_metric_alarm.tripwires)[*].arn, [aws_cloudwatch_metric_alarm.quiet.arn]) } }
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
        Resource  = local.tripwires_functions
        Condition = local.not_a_person
      },
      {
        Sid       = "TriggerIsPeoples"
        Effect    = "Deny"
        Action    = ["lambda:CreateEventSourceMapping", "lambda:DeleteEventSourceMapping", "lambda:UpdateEventSourceMapping"]
        Resource  = "*"
        Condition = merge(local.not_a_person, { ArnLike = { "lambda:FunctionArn" = local.tripwires_functions } })
      },
      {
        Sid       = "QueuesArePeoples"
        Effect    = "Deny"
        NotAction = ["sqs:ChangeMessageVisibility", "sqs:DeleteMessage", "sqs:GetQueueAttributes", "sqs:GetQueueUrl", "sqs:ReceiveMessage", "sqs:SendMessage"]
        Resource  = "arn:aws:sqs:*:*:tripwires*"
        Condition = local.not_a_person
      },
      {
        # Or a run could take its own changes off the queue before they're mailed, or forge others
        Sid       = "OnlyTheyUseTheQueue"
        Effect    = "Deny"
        Action    = ["sqs:ChangeMessageVisibility", "sqs:DeleteMessage", "sqs:ReceiveMessage", "sqs:SendMessage"]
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
