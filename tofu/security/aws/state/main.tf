data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

resource "aws_s3_bucket" "state" {
  bucket           = "tofu-state-${data.aws_caller_identity.current.account_id}-${data.aws_region.current.region}-an"
  bucket_namespace = "account-regional"

  object_lock_enabled = true

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id

  versioning_configuration {
    status = "Enabled"
  }
}

# As long as an old version is kept, and only the bootstrap role may bypass it
resource "aws_s3_bucket_object_lock_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    default_retention {
      mode = "GOVERNANCE"
      days = 90
    }
  }

  depends_on = [aws_s3_bucket_versioning.state]
}

resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    id     = "old-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = 90
    }

    expiration {
      expired_object_delete_marker = true
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.state]
}

locals {
  account        = data.aws_caller_identity.current.account_id
  bootstrap_role = "arn:aws:iam::${local.account}:role/OrganizationAccountAccessRole"
  state_roles    = "arn:aws:iam::${local.account}:role/tofu-state/*"
}

module "github" {
  source = "../../../modules/github"
}

resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "OnlyStateRoles"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = "${aws_s3_bucket.state.arn}/*"
        Condition = { ArnNotLike = { "aws:PrincipalArn" = [local.state_roles, local.bootstrap_role] } }
      },
      {
        # A plan job shares its team's state role, and runs a pull request's code
        Sid       = "PlansDontWriteState"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:DeleteObject", "s3:PutObject"]
        Resource  = "${aws_s3_bucket.state.arn}/*terraform.tfstate"
        Condition = { StringLike = { "aws:TransactionContext/IdentityProvider/environment" = "tofu-plan-*" } }
      },
      {
        Sid       = "ConfigurationIsBootstrap"
        Effect    = "Deny"
        Principal = "*"
        NotAction = ["s3:Get*", "s3:List*"]
        Resource  = aws_s3_bucket.state.arn
        Condition = { ArnNotLike = { "aws:PrincipalArn" = local.bootstrap_role } }
      },
    ]
  })
}

# Encrypts every layer's state and plans. IAM decides which team decrypts what, by encryption
# context, but only for a state role; the key itself is the bootstrap role's.
resource "aws_kms_key" "state" {
  description             = "OpenTofu state and plan encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "Administration"
        Effect    = "Allow"
        Principal = { AWS = local.bootstrap_role }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        # Access Analyzer's role and SecurityAudit, by IAM: the policy, never the key
        Sid       = "Readers"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${local.account}:root" }
        Action    = ["kms:DescribeKey", "kms:GetKeyPolicy", "kms:GetKeyRotationStatus", "kms:ListGrants", "kms:ListKeyPolicies", "kms:ListResourceTags"]
        Resource  = "*"
      },
      {
        Sid       = "StateRoles"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${local.account}:root" }
        Action    = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource  = "*"
        Condition = { ArnLike = { "aws:PrincipalArn" = local.state_roles } }
      },
    ]
  })

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "state" {
  name          = "alias/tofu-state"
  target_key_id = aws_kms_key.state.key_id
}

module "tenancy" {
  source = "../../../modules/tenancy"
}

locals {
  teams = toset(keys(module.tenancy.teams))
}

# One role per team, and one policy for them all: the role's own `team` tag is what scopes
# it. Who may become the team is the trust policy's: a member, through TofuState with the tag
# Entra gives their session or by account access manager's entitlement, or CI, in the team's plan
# or apply environments or the org tier's. A session tag outranks the role's, and account access
# manager tags its sessions with the identity source's attributes, so none may be `team`.
resource "aws_iam_role" "state" {
  for_each = local.teams

  name = "tofu-state-${each.key}"
  path = "/tofu-state/"
  tags = { team = each.key }

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "Members"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${local.account}:root" }
        Action    = "sts:AssumeRole"
        Condition = {
          StringEquals = { "aws:PrincipalTag/team-${each.key}" = "true" }
          ArnLike      = { "aws:PrincipalArn" = "arn:aws:iam::${local.account}:role/aws-reserved/sso.amazonaws.com/*/AWSReservedSSO_TofuState_*" }
        }
      },
      {
        Sid       = "Plans"
        Effect    = "Allow"
        Principal = { Federated = "arn:aws:iam::${local.account}:oidc-provider/token.actions.githubusercontent.com" }
        Action    = "sts:AssumeRoleWithWebIdentity"
        Condition = {
          StringEquals = {
            "token.actions.githubusercontent.com:aud"              = "sts.amazonaws.com"
            "token.actions.githubusercontent.com:job_workflow_ref" = module.github.workflow
            "token.actions.githubusercontent.com:actor_id"         = module.github.planners
            "token.actions.githubusercontent.com:sub" = [
              for environment in ["tofu-plan-${each.key}", "tofu-plan-org"] : "repo:${module.github.repository}:environment:${environment}"
            ]
          }
        }
      },
      {
        Sid       = "Applies"
        Effect    = "Allow"
        Principal = { Federated = "arn:aws:iam::${local.account}:oidc-provider/token.actions.githubusercontent.com" }
        Action    = "sts:AssumeRoleWithWebIdentity"
        Condition = {
          StringEquals = {
            "token.actions.githubusercontent.com:aud"              = "sts.amazonaws.com"
            "token.actions.githubusercontent.com:job_workflow_ref" = module.github.workflow
            "token.actions.githubusercontent.com:actor_id"         = module.github.operator
            "token.actions.githubusercontent.com:sub" = [
              for environment in ["tofu-${each.key}", "tofu-org"] : "repo:${module.github.repository}:environment:${environment}"
            ]
          }
        }
      },
      {
        Sid       = "AccountAccess"
        Effect    = "Allow"
        Principal = { Service = "account-access.amazonaws.com" }
        Action    = ["sts:AssumeRole", "sts:SetContext", "sts:TagSession"]
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = module.account_access.application.account
            "aws:SourceArn"     = module.account_access.application.arn
          }
        }
      },
      {
        Sid       = "NoTeamTag"
        Effect    = "Deny"
        Principal = "*"
        Action    = "sts:TagSession"
        Condition = { "ForAnyValue:StringEqualsIgnoreCase" = { "aws:TagKeys" = "team" } }
      },
    ]
  })
}

resource "aws_iam_policy" "state" {
  name = "tofu-state"
  path = "/tofu-state/"

  # A layer's state lives under its path in tofu/, which starts with its team, and its
  # encryption context is that same key
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Without it a state not yet written is a 403, not a 404
        Sid      = "List"
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = aws_s3_bucket.state.arn
      },
      {
        Sid      = "States"
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.state.arn}/$${aws:PrincipalTag/team}/*"
      },
      {
        Sid       = "Keys"
        Effect    = "Allow"
        Action    = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource  = aws_kms_key.state.arn
        Condition = { StringLike = { "kms:EncryptionContext:state" = "$${aws:PrincipalTag/team}/*" } }
      },
    ]
  })
}

resource "aws_iam_role_policy_attachment" "state" {
  for_each = local.teams

  role       = aws_iam_role.state[each.key].name
  policy_arn = aws_iam_policy.state.arn
}

# `aws login`, for whoever signs in through account access manager
resource "aws_iam_role_policy_attachment" "sign_in" {
  for_each = local.teams

  role       = aws_iam_role.state[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/SignInLocalDevelopmentAccess"
}
