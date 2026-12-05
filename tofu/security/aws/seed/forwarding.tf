# Management's EventBridge sees only management's events, so a release account sends its own changes to
# management's buses, where the tripwires mail them. Only a person changes the forwarders, by the Release SCP

data "aws_caller_identity" "artifact_signing" {
  provider = aws.artifact_signing
}

locals {
  artifact_signing_id = data.aws_caller_identity.artifact_signing.account_id
  forwarded           = { eventSource = ["events.amazonaws.com", "iam.amazonaws.com", "kms.amazonaws.com"], readOnly = [false] }
  management_buses    = { for region in local.regions : region => "arn:aws:events:${region}:${local.management_id}:event-bus/default" }
}

resource "aws_iam_role" "forward" {
  provider = aws.artifact_signing

  name        = "tripwires"
  description = "Sends the account's changes to management's tripwires"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "events.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.artifact_signing_id } }
    }]
  })
}

resource "aws_iam_role_policy" "forward" {
  provider = aws.artifact_signing

  role = aws_iam_role.forward.id
  name = "management"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "events:PutEvents"
      Resource = values(local.management_buses)
    }]
  })
}

resource "aws_cloudwatch_event_rule" "forward" {
  for_each = local.regions
  provider = aws.artifact_signing

  region = each.key
  name   = "tripwires"

  event_pattern = jsonencode({
    "detail-type" = [local.api_call]
    detail        = local.forwarded
  })
}

resource "aws_cloudwatch_event_target" "forward" {
  for_each = local.regions
  provider = aws.artifact_signing

  region   = each.key
  rule     = aws_cloudwatch_event_rule.forward[each.key].name
  arn      = local.management_buses[each.key]
  role_arn = aws_iam_role.forward.arn
}

resource "aws_cloudwatch_event_bus_policy" "forwarded" {
  for_each = local.regions

  region         = each.key
  event_bus_name = "default"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "ReleaseAccountsForward"
      Effect    = "Allow"
      Principal = { AWS = aws_iam_role.forward.arn }
      Action    = "events:PutEvents"
      Resource  = local.management_buses[each.key]
    }]
  })
}
