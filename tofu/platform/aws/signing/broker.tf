# Platform trusts the approvals broker to activate a release after your YubiKey: a role of its own, which
# only the broker's executor assumes, and only from its function, that may write the activation's two tags
# on images-release and schedule their removal. Outside /org/, so no activated run changes it

module "accounts" {
  source    = "../../../modules/accounts"
  providers = { aws = aws.management }
}

module "broker" {
  source  = "../../../modules/broker"
  account = module.accounts.ids["approvals"]
}

locals {
  account = data.aws_caller_identity.current.account_id
  # One schedule per role, which each activation moves, as the executor names it
  expiry       = "${aws_iam_role.release.name}-expiry"
  expiry_group = "release-expiry"
}

data "aws_region" "current" {}

resource "aws_scheduler_schedule_group" "release_expiry" {
  name = local.expiry_group
}

resource "aws_iam_role" "release_activate" {
  name = "ReleaseActivate"
  path = "/release/"

  # The executor's role, which its own policy lets assume this only from the executor's code: a trust policy
  # can't read lambda:SourceFunctionArn
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = module.broker.executor.role_arn }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "release_activate" {
  role = aws_iam_role.release_activate.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "Activation"
        Effect    = "Allow"
        Action    = "iam:TagRole"
        Resource  = aws_iam_role.release.arn
        Condition = { "ForAllValues:StringEquals" = { "aws:TagKeys" = local.activation } }
      },
      {
        Sid      = "ReadBack"
        Effect   = "Allow"
        Action   = "iam:GetRole"
        Resource = aws_iam_role.release.arn
      },
      {
        Sid      = "Expiry"
        Effect   = "Allow"
        Action   = ["scheduler:CreateSchedule", "scheduler:UpdateSchedule"]
        Resource = "arn:aws:scheduler:*:${local.account}:schedule/${aws_scheduler_schedule_group.release_expiry.name}/${local.expiry}"
      },
      {
        Sid       = "ExpiryRole"
        Effect    = "Allow"
        Action    = "iam:PassRole"
        Resource  = aws_iam_role.release_expire.arn
        Condition = { StringEquals = { "iam:PassedToService" = "scheduler.amazonaws.com" } }
      },
    ]
  })
}

# What the schedule runs as: it may only remove an activation
resource "aws_iam_role" "release_expire" {
  name = "ReleaseExpire"
  path = "/release/"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "scheduler.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = { "aws:SourceAccount" = local.account }
        # By name, so the trust is known at plan time
        ArnEquals = { "aws:SourceArn" = "arn:aws:scheduler:${data.aws_region.current.region}:${local.account}:schedule-group/${local.expiry_group}" }
      }
    }]
  })
}

resource "aws_iam_role_policy" "release_expire" {
  role = aws_iam_role.release_expire.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "iam:UntagRole"
      Resource  = aws_iam_role.release.arn
      Condition = { "ForAllValues:StringEquals" = { "aws:TagKeys" = local.activation } }
    }]
  })
}
