data "aws_caller_identity" "current" {}

data "aws_region" "current" {}

data "aws_organizations_organization" "this" {
  provider = aws.management
}

module "accounts" {
  source    = "../../../modules/accounts"
  providers = { aws = aws.management }
}

module "broker" {
  source  = "../../../modules/broker"
  account = data.aws_caller_identity.current.account_id
  region  = data.aws_region.current.region
}

locals {
  account = data.aws_caller_identity.current.account_id
  # What a release's approval opens, as the rules compiled into the executor name it
  release_activate = "arn:aws:iam::${module.accounts.ids["artifact-signing"]}:role/release/ReleaseActivate"
  # The front's rows, which the executor reads and never writes
  writes = ["dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem", "dynamodb:BatchWriteItem", "dynamodb:PartiQLInsert", "dynamodb:PartiQLUpdate", "dynamodb:PartiQLDelete"]
}

# What the front writes: requests and assertions, each read by the executor from the stream as it was put
resource "aws_dynamodb_table" "requests" {
  name             = "approvals-requests"
  billing_mode     = "PAY_PER_REQUEST"
  hash_key         = "id"
  stream_enabled   = true
  stream_view_type = "NEW_IMAGE"

  attribute {
    name = "id"
    type = "S"
  }

  ttl {
    attribute_name = "expires"
    enabled        = true
  }
}

resource "aws_dynamodb_resource_policy" "requests" {
  resource_arn = aws_dynamodb_table.requests.arn

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "OnlyTheFrontWrites"
      Effect    = "Deny"
      Principal = "*"
      Action    = local.writes
      Resource  = aws_dynamodb_table.requests.arn
      Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.front.arn } }
    }]
  })
}

# The executor's own record, which the front can't reach: each request, token and counter claimed once
resource "aws_dynamodb_table" "ledger" {
  name                        = "approvals-ledger"
  billing_mode                = "PAY_PER_REQUEST"
  hash_key                    = "id"
  deletion_protection_enabled = true

  attribute {
    name = "id"
    type = "S"
  }

  point_in_time_recovery {
    enabled = true
  }
}

resource "aws_dynamodb_resource_policy" "ledger" {
  resource_arn = aws_dynamodb_table.ledger.arn

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "OnlyTheExecutorWrites"
      Effect    = "Deny"
      Principal = "*"
      Action    = concat(local.writes, ["dynamodb:ConditionCheckItem"])
      Resource  = aws_dynamodb_table.ledger.arn
      Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.executor.arn } }
    }]
  })
}

# The executor mails you; the front never does. Unencrypted: CloudWatch's alarm can't use SNS's own key, and
# what it holds is what the mail carries in the clear
resource "aws_sns_topic" "approvals" {
  name = "approvals"
}

resource "aws_sns_topic_subscription" "approvals" {
  topic_arn = aws_sns_topic.approvals.arn
  protocol  = "email"
  endpoint  = data.aws_organizations_organization.this.master_account_email
}

check "approvals_confirmed" {
  assert {
    condition     = !aws_sns_topic_subscription.approvals.pending_confirmation
    error_message = "Unconfirmed: the approvals broker's mail. Confirm its email."
  }
}

# A row the executor failed on, every retry spent
resource "aws_sqs_queue" "failed" {
  name                      = "approvals-executor-failed"
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true
}

resource "aws_cloudwatch_metric_alarm" "failed" {
  alarm_name          = "approvals-executor-failed"
  alarm_description   = "The executor gave up on a row: read it from the queue"
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = aws_sqs_queue.failed.name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.approvals.arn]
}

data "aws_iam_policy_document" "lambda" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account]
    }
  }
}

resource "aws_iam_role" "front" {
  name               = "front"
  path               = "/broker/"
  assume_role_policy = data.aws_iam_policy_document.lambda.json
}

resource "aws_iam_role_policy" "front" {
  role = aws_iam_role.front.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "Rows"
        Effect   = "Allow"
        Action   = ["dynamodb:PutItem", "dynamodb:GetItem"]
        Resource = aws_dynamodb_table.requests.arn
      },
      {
        Sid      = "Logs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.function["front"].arn}:*"
      },
    ]
  })
}

resource "aws_iam_role" "executor" {
  name               = module.broker.executor.role_name
  path               = module.broker.executor.role_path
  assume_role_policy = data.aws_iam_policy_document.lambda.json
}

resource "aws_iam_role_policy" "executor" {
  role = aws_iam_role.executor.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "Stream"
        Effect   = "Allow"
        Action   = ["dynamodb:DescribeStream", "dynamodb:GetRecords", "dynamodb:GetShardIterator", "dynamodb:ListStreams"]
        Resource = aws_dynamodb_table.requests.stream_arn
      },
      {
        Sid      = "Ledger"
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:ConditionCheckItem"]
        Resource = aws_dynamodb_table.ledger.arn
      },
      {
        Sid      = "Mail"
        Effect   = "Allow"
        Action   = "sns:Publish"
        Resource = aws_sns_topic.approvals.arn
      },
      {
        Sid      = "GivenUp"
        Effect   = "Allow"
        Action   = "sqs:SendMessage"
        Resource = aws_sqs_queue.failed.arn
      },
      # Only from the executor's code, which a trust can't check: lambda:SourceFunctionArn is for identity policies
      {
        Sid       = "Release"
        Effect    = "Allow"
        Action    = "sts:AssumeRole"
        Resource  = local.release_activate
        Condition = { ArnEquals = { "lambda:SourceFunctionArn" = module.broker.executor.function_arn } }
      },
      {
        Sid      = "Logs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.function["executor"].arn}:*"
      },
    ]
  })
}

resource "aws_cloudwatch_log_group" "function" {
  for_each          = toset(["front", "executor"])
  name              = "/aws/lambda/approvals-${each.key}"
  retention_in_days = 365
}
