terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
  }
}

variable "environments" {
  description = "The GitHub environments whose plans read this account: its owner's, and the org tier's."
  type        = list(string)
}

variable "permission_sets" {
  description = "The Identity Center permission sets whose sessions in the account plan here: management's, which account access manager never reaches."
  type        = list(string)
  default     = []
}

variable "account_access" {
  description = "Account access manager's application, which people sign in through as this role; null in management, which it never reaches."
  type        = object({ arn = string, account = string })
  default     = null
}

data "aws_caller_identity" "current" {}

module "github" {
  source = "../github"
}

locals {
  account = data.aws_caller_identity.current.account_id
}

# One role for every plan, a person's or CI's, so a plan that works locally works in a PR. It reads
# contents too, as drift and ephemeral values need: what a plan sees is scoped by who may assume it.
# The account's GitHub provider must exist first
resource "aws_iam_role" "this" {
  name        = "TofuPlan"
  path        = "/org/"
  description = "Reads what OpenTofu refreshes, for a plan"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Sid       = "Workflow"
        Effect    = "Allow"
        Principal = { Federated = "arn:aws:iam::${local.account}:oidc-provider/token.actions.githubusercontent.com" }
        Action    = "sts:AssumeRoleWithWebIdentity"
        Condition = {
          StringEquals = {
            "token.actions.githubusercontent.com:aud"              = "sts.amazonaws.com"
            "token.actions.githubusercontent.com:job_workflow_ref" = module.github.workflow
            "token.actions.githubusercontent.com:environment"      = var.environments
            "token.actions.githubusercontent.com:actor_id"         = module.github.planners
          }
          StringLike = { "token.actions.githubusercontent.com:sub" = "repo:${module.github.repository}:environment:tofu-plan-*" }
        }
      },
      {
        Sid       = "PullRequests"
        Effect    = "Allow"
        Principal = { Federated = "arn:aws:iam::${local.account}:oidc-provider/token.actions.githubusercontent.com" }
        Action    = "sts:AssumeRoleWithWebIdentity"
        Condition = {
          StringEquals = {
            "token.actions.githubusercontent.com:aud"         = "sts.amazonaws.com"
            "token.actions.githubusercontent.com:sub"         = "repo:${module.github.repository}:environment:${module.github.pull_requests.environment}"
            "token.actions.githubusercontent.com:environment" = module.github.pull_requests.environment
            "token.actions.githubusercontent.com:actor_id"    = module.github.planners
          }
          StringLike = { "token.actions.githubusercontent.com:job_workflow_ref" = module.github.pull_requests.workflow }
        }
      },
      ], length(var.permission_sets) == 0 ? [] : [
      {
        Sid       = "People"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${local.account}:root" }
        Action    = "sts:AssumeRole"
        Condition = {
          ArnLike = {
            "aws:PrincipalArn" = [for set in var.permission_sets : "arn:aws:iam::${local.account}:role/aws-reserved/sso.amazonaws.com/*/AWSReservedSSO_${set}_*"]
          }
        }
      },
      ], var.account_access == null ? [] : [{
        # It passes the identity source's attributes as session tags, and fails without
        Sid       = "AccountAccess"
        Effect    = "Allow"
        Principal = { Service = "account-access.amazonaws.com" }
        Action    = ["sts:AssumeRole", "sts:SetContext", "sts:TagSession"]
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = var.account_access.account
            "aws:SourceArn"     = var.account_access.arn
          }
        }
    }])
  })
}

# ReadOnlyAccess, and AWS's own read policies for what's newer than it
resource "aws_iam_role_policy_attachment" "read_only" {
  for_each = toset(["ReadOnlyAccess", "PricingPlanManagerReadonlyAccess"])

  role       = aws_iam_role.this.name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}

# The AWS provider checks a plan against the tag policy's required tags, which no read policy grants
resource "aws_iam_role_policy" "required_tags" {
  role = aws_iam_role.this.name
  name = "required-tags"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "RequiredTags"
      Effect   = "Allow"
      Action   = "tag:ListRequiredTags"
      Resource = "*"
    }]
  })
}
