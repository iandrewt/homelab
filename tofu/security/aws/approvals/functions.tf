# The broker's code: a broker/v* release's zips, which you fetch into .release/ once `gh attestation verify`
# passes, pinned by release.json's digests, signed here by a profile only a person runs, and refused by Lambda
# otherwise. Until release.json exists, nothing runs, and the distribution has no /api/*

locals {
  released  = fileexists("${path.module}/release.json")
  release   = local.released ? jsondecode(file("${path.module}/release.json")) : { version = "", front = "", executor = "" }
  functions = local.released ? { front = aws_iam_role.front.arn, executor = aws_iam_role.executor.arn } : {}
}

resource "aws_s3_bucket" "artifacts" {
  bucket           = "approvals-artifacts-${local.account}-${data.aws_region.current.region}-an"
  bucket_namespace = "account-regional"
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Signer reads a source by its version
resource "aws_s3_bucket_versioning" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_signer_signing_profile" "broker" {
  name_prefix = "approvals_"
  platform_id = "AWSLambda-SHA384-ECDSA"
}

resource "aws_lambda_code_signing_config" "broker" {
  description = "Only what the broker's profile signed"

  allowed_publishers {
    signing_profile_version_arns = [aws_signer_signing_profile.broker.version_arn]
  }

  policies {
    untrusted_artifact_on_deployment = "Enforce"
  }
}

resource "aws_s3_object" "artifact" {
  for_each = local.functions

  bucket      = aws_s3_bucket.artifacts.id
  key         = "${local.release.version}/${each.key}.zip"
  source      = "${path.module}/.release/${each.key}.zip"
  source_hash = local.release[each.key]

  depends_on = [aws_s3_bucket_versioning.artifacts]

  lifecycle {
    precondition {
      condition     = filesha256("${path.module}/.release/${each.key}.zip") == local.release[each.key]
      error_message = "${each.key}.zip isn't ${local.release.version}'s: fetch it again and verify its attestation."
    }
  }
}

resource "aws_signer_signing_job" "artifact" {
  for_each = local.functions

  profile_name = aws_signer_signing_profile.broker.name

  source {
    s3 {
      bucket  = aws_s3_bucket.artifacts.id
      key     = aws_s3_object.artifact[each.key].key
      version = aws_s3_object.artifact[each.key].version_id
    }
  }

  destination {
    s3 {
      bucket = aws_s3_bucket.artifacts.id
      prefix = "signed/${local.release.version}/${each.key}/"
    }
  }

  ignore_signing_job_failure = false
}

resource "aws_lambda_function" "broker" {
  for_each = local.functions

  function_name           = "approvals-${each.key}"
  role                    = each.value
  runtime                 = "provided.al2023"
  architectures           = ["arm64"]
  handler                 = "bootstrap"
  s3_bucket               = aws_signer_signing_job.artifact[each.key].signed_object[0].s3[0].bucket
  s3_key                  = aws_signer_signing_job.artifact[each.key].signed_object[0].s3[0].key
  code_signing_config_arn = aws_lambda_code_signing_config.broker.arn
  memory_size             = 256
  # The executor fetches main's history and calls three services in turn
  timeout = each.key == "executor" ? 60 : 10

  environment {
    variables = each.key == "front" ? {
      REQUESTS = aws_dynamodb_table.requests.name
      } : {
      LEDGER = aws_dynamodb_table.ledger.name
      TOPIC  = aws_sns_topic.approvals.arn
    }
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.function[each.key].name
  }
}

resource "aws_lambda_function_url" "front" {
  count = local.released ? 1 : 0

  function_name      = aws_lambda_function.broker["front"].function_name
  authorization_type = "AWS_IAM"
}

# Only CloudFront reaches the front, by its OAC's signature, for this distribution alone
resource "aws_lambda_permission" "front_url" {
  count = local.released ? 1 : 0

  statement_id           = "CloudFrontURL"
  action                 = "lambda:InvokeFunctionUrl"
  function_name          = aws_lambda_function.broker["front"].function_name
  principal              = "cloudfront.amazonaws.com"
  source_arn             = aws_cloudfront_distribution.broker.arn
  function_url_auth_type = "AWS_IAM"
}

resource "aws_lambda_permission" "front_invoke" {
  count = local.released ? 1 : 0

  statement_id             = "CloudFrontInvoke"
  action                   = "lambda:InvokeFunction"
  function_name            = aws_lambda_function.broker["front"].function_name
  principal                = "cloudfront.amazonaws.com"
  source_arn               = aws_cloudfront_distribution.broker.arn
  invoked_via_function_url = true
}

# New rows alone, in order; a row the executor can't use is passed over by its own code, and one it fails on
# is retried, then halved, then given up to the queue
resource "aws_lambda_event_source_mapping" "executor" {
  count = local.released ? 1 : 0

  function_name                      = aws_lambda_function.broker["executor"].arn
  event_source_arn                   = aws_dynamodb_table.requests.stream_arn
  starting_position                  = "LATEST"
  batch_size                         = 10
  maximum_batching_window_in_seconds = 0
  function_response_types            = ["ReportBatchItemFailures"]
  bisect_batch_on_function_error     = true
  maximum_retry_attempts             = 5
  maximum_record_age_in_seconds      = 3600

  filter_criteria {
    filter {
      pattern = jsonencode({ eventName = ["INSERT"] })
    }
  }

  destination_config {
    on_failure {
      destination_arn = aws_sqs_queue.failed.arn
    }
  }
}
