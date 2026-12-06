terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
  }
}

variable "permissions_boundary" {
  description = "What caps it whatever its policy says: management's, which no SCP binds; null in a member."
  type        = string
  default     = null
}

data "aws_caller_identity" "current" {}

module "github" {
  source = "../github"
}

# The organisation's change, by the org tier's apply job alone. It holds nothing but for the run its
# own tags name, which only /org/Activate writes. No session tags, which would outrank them
resource "aws_iam_role" "this" {
  name                 = "OrgTofuApply"
  path                 = "/org/"
  description          = "Applies the organisation's layers, from CI, for the run it's activated for"
  permissions_boundary = var.permissions_boundary
  max_session_duration = 5400

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "Workflow"
      Effect    = "Allow"
      Principal = { Federated = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/token.actions.githubusercontent.com" }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud"              = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub"              = "repo:${module.github.repository}:environment:tofu-apply-org"
          "token.actions.githubusercontent.com:job_workflow_ref" = module.github.workflow
          "token.actions.githubusercontent.com:actor_id"         = module.github.operator
        }
      }
    }]
  })
}

# An untagged role matches no run, and a re-run is another attempt
resource "aws_iam_role_policy" "activated_run" {
  role = aws_iam_role.this.name
  name = "activated-run"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "ActivatedRun"
      Effect   = "Allow"
      Action   = "*"
      Resource = "*"
      Condition = {
        StringEquals = {
          "aws:TransactionContext/IdentityProvider/run_id"      = "$${aws:PrincipalTag/activation-run}"
          "aws:TransactionContext/IdentityProvider/run_attempt" = "$${aws:PrincipalTag/activation-attempt}"
        }
      }
    }]
  })
}

# Everything, but for the run its role's tags name. Two statements, since a Deny's keys must all
# differ before it applies; an untagged role takes the default, which no run matches
resource "aws_iam_policy" "activated_run" {
  name        = "activated-run"
  path        = "/org/"
  description = "Denies all but the run its role's tags name"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "ThisRun"
        Effect    = "Deny"
        Action    = "*"
        Resource  = "*"
        Condition = { StringNotEquals = { "aws:TransactionContext/IdentityProvider/run_id" = "$${aws:PrincipalTag/activation-run, 'none'}" } }
      },
      {
        Sid       = "ThisAttempt"
        Effect    = "Deny"
        Action    = "*"
        Resource  = "*"
        Condition = { StringNotEquals = { "aws:TransactionContext/IdentityProvider/run_attempt" = "$${aws:PrincipalTag/activation-attempt, 'none'}" } }
      },
    ]
  })
}

resource "aws_iam_role_policy_attachment" "this" {
  for_each = {
    activated_run = aws_iam_policy.activated_run.arn
    administrator = "arn:aws:iam::aws:policy/AdministratorAccess"
  }

  role       = aws_iam_role.this.name
  policy_arn = each.value
}

output "arn" {
  description = "The role's ARN."
  value       = aws_iam_role.this.arn
}
