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
  org_tofu_apply = "arn:aws:iam::${local.account}:role/org/OrgTofuApply"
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
        # A plan shares its team's state role, so only an apply environment's run writes state
        Sid       = "OnlyAppliesWriteState"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:DeleteObject", "s3:PutObject"]
        Resource  = "${aws_s3_bucket.state.arn}/*terraform.tfstate"
        Condition = {
          StringEquals  = { "aws:OriginIdentity/SubjectType" = "workload" }
          StringNotLike = { "aws:TransactionContext/IdentityProvider/environment" = "tofu-apply-*" }
        }
      },
      {
        # Every person's session and every run's names its issuer, by trusted identity propagation,
        # so the trail names someone for every read
        Sid       = "EveryAccessIsSomeone"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:DeleteObject", "s3:GetObject", "s3:PutObject"]
        Resource  = "${aws_s3_bucket.state.arn}/*"
        Condition = { Null = { "aws:OriginIdentity/Issuer" = "true" } }
      },
      {
        Sid       = "ConfigurationIsTheOrgTiers"
        Effect    = "Deny"
        Principal = "*"
        NotAction = ["s3:Get*", "s3:List*"]
        Resource  = aws_s3_bucket.state.arn
        Condition = { ArnNotLike = { "aws:PrincipalArn" = [local.bootstrap_role, local.org_tofu_apply] } }
      },
    ]
  })
}

# Encrypts every layer's state and plans. IAM decides which team decrypts what, by encryption
# context, but only for a state role; the key itself is bootstrap's and an activated run's.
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
        Principal = { AWS = [local.bootstrap_role, local.org_tofu_apply] }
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
      {
        # The bucket's guard again, on what state is actually read with: tofu encrypts it itself
        Sid       = "EveryUseIsSomeone"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource  = "*"
        Condition = { Null = { "aws:OriginIdentity/Issuer" = "true" } }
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

module "accounts" {
  source = "../../../modules/accounts"

  providers = { aws = aws.management }
}

locals {
  teams = toset(keys(module.tenancy.teams))

  # Where CI runs a team's stacks: the org tier's pipeline if it owns an account there, its own
  # jobs if it owns one in the team tier
  environments = {
    for team in local.teams : team => concat(
      anytrue([for account in values(module.accounts.accounts) : account.owner == team && account.tier != "team"]) ? ["org"] : [],
      anytrue([for account in values(module.accounts.accounts) : account.owner == team && account.tier == "team"]) ? [team] : [],
    )
  }

  # Whose runs each stage is: anyone's who may plan, or yours
  stages = {
    plan  = { sid = "Plans", actors = module.github.planners }
    apply = { sid = "Applies", actors = [module.github.operator] }
  }
}

# One role per team, whose policy names the team: a tag would do, but a session tag outranks a
# role's, and account access manager tags its sessions with Entra's claims. Who may become the
# team is the trust policy's: a member, by account access manager's entitlement, or CI, in the
# environments that run the team's stacks.
resource "aws_iam_role" "state" {
  for_each = local.teams

  name = "tofu-state-${each.key}"
  path = "/tofu-state/"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      for stage, s in local.stages : {
        Sid       = s.sid
        Effect    = "Allow"
        Principal = { Federated = "arn:aws:iam::${local.account}:oidc-provider/token.actions.githubusercontent.com" }
        Action    = "sts:AssumeRoleWithWebIdentity"
        Condition = {
          StringEquals = {
            "token.actions.githubusercontent.com:aud"              = "sts.amazonaws.com"
            "token.actions.githubusercontent.com:job_workflow_ref" = module.github.workflow
            "token.actions.githubusercontent.com:actor_id"         = s.actors
            "token.actions.githubusercontent.com:sub" = [
              for environment in local.environments[each.key] : "repo:${module.github.repository}:environment:tofu-${stage}-${environment}"
            ]
          }
        }
      } if length(local.environments[each.key]) > 0
      ], !contains(local.environments[each.key], "org") ? [] : [
      {
        Sid       = "PullRequests"
        Effect    = "Allow"
        Principal = { Federated = "arn:aws:iam::${local.account}:oidc-provider/token.actions.githubusercontent.com" }
        Action    = "sts:AssumeRoleWithWebIdentity"
        Condition = {
          StringEquals = {
            "token.actions.githubusercontent.com:aud"      = "sts.amazonaws.com"
            "token.actions.githubusercontent.com:sub"      = module.github.pull_requests.subject
            "token.actions.githubusercontent.com:actor_id" = module.github.planners
          }
          StringLike = { "token.actions.githubusercontent.com:job_workflow_ref" = module.github.pull_requests.workflow }
        }
      },
      ], [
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
    ])
  })
}

resource "aws_iam_role_policy" "state" {
  for_each = local.teams

  name = "tofu-state"
  role = aws_iam_role.state[each.key].name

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
        Resource = "${aws_s3_bucket.state.arn}/${each.key}/*"
      },
      {
        Sid       = "Keys"
        Effect    = "Allow"
        Action    = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource  = aws_kms_key.state.arn
        Condition = { StringLike = { "kms:EncryptionContext:state" = "${each.key}/*" } }
      },
    ]
  })
}

