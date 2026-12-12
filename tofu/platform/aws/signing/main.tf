data "aws_caller_identity" "current" {}

data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

module "github" {
  source = "../../../modules/github"
}

locals {
  # What UEFI, the kernel's verity check, systemd-measure and OpenPGP all verify
  signing_algorithm = "RSASSA_PKCS1_V1_5_SHA_256"
  alias             = "alias/images"
  bootstrap_role    = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/OrganizationAccountAccessRole"
  # A release signs its images and extensions, and a promotion the stable channel's sums
  environments = ["image-release", "image-promote", "extension-release", "extension-promote"]
  activation   = ["activation-run", "activation-attempt"]
}

resource "aws_kms_key" "signing" {
  description              = "Signs Platform's UKIs, the verity of its images and extensions, the PCR 11 values they expect, and their update manifests"
  customer_master_key_spec = "RSA_2048"
  key_usage                = "SIGN_VERIFY"
  deletion_window_in_days  = 30

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # A person's bootstrap, by trusted identity propagation: a run's, even activated, never
        Sid       = "Administration"
        Effect    = "Allow"
        Principal = { AWS = local.bootstrap_role }
        Action    = "kms:*"
        Resource  = "*"
        Condition = { StringEquals = { "aws:OriginIdentity/Issuer" = one(data.aws_ssoadmin_instances.this.arns) } }
      },
      {
        # IAM decides, so that the role signs only for the run its tags name
        Sid       = "ReleasesSignAsIAMAllows"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:Sign"
        Resource  = "*"
        Condition = {
          ArnEquals    = { "aws:PrincipalArn" = aws_iam_role.release.arn }
          StringEquals = { "kms:SigningAlgorithm" = local.signing_algorithm, "kms:MessageType" = "DIGEST" }
        }
      },
      # Administration's kms:* would sign too
      {
        Sid       = "OnlyReleasesSign"
        Effect    = "Deny"
        Principal = "*"
        Action    = "kms:Sign"
        Resource  = "*"
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.release.arn } }
      },
      {
        # TofuPlan's refresh, Access Analyzer's and SecurityAudit's, by IAM: the policy, never the key
        Sid       = "Readers"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = ["kms:DescribeKey", "kms:GetKeyPolicy", "kms:GetKeyRotationStatus", "kms:ListGrants", "kms:ListKeyPolicies", "kms:ListResourceTags"]
        Resource  = "*"
      },
      # Its public half is what db and the update keyring are made of, read by whoever makes them
      {
        Sid       = "OrganisationReads"
        Effect    = "Allow"
        Principal = { AWS = "*" }
        Action    = ["kms:GetPublicKey", "kms:DescribeKey"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:PrincipalOrgID" = data.aws_organizations_organization.this.id } }
      },
    ]
  })

  # A new key is a new db certificate in every machine's firmware
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "signing" {
  name          = local.alias
  target_key_id = aws_kms_key.signing.key_id
}

# Only images.yml at a tag of yours, in a release or promote environment, each taken by its own tags; it
# signs only for the run and attempt its tags name, which only a person writes
resource "aws_iam_role" "release" {
  name                 = "images-release"
  permissions_boundary = aws_iam_policy.release_boundary.arn

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = data.aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud"      = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub"      = [for e in local.environments : "repo:${module.github.repository}:environment:${e}"]
          "token.actions.githubusercontent.com:actor_id" = module.github.operator
        }
        StringLike = { "token.actions.githubusercontent.com:job_workflow_ref" = module.github.release_workflow }
      }
    }]
  })
}

# The gate: outside /org/, so the Release SCP leaves it to a person, since an activated run holds /org/. An
# untagged role matches no run. By the key's alias, since the key's policy names the role
resource "aws_iam_policy" "release_boundary" {
  name = "images-release-boundary"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "Key"
        Effect    = "Allow"
        Action    = ["kms:DescribeKey", "kms:GetPublicKey"]
        Resource  = "arn:aws:kms:*:${data.aws_caller_identity.current.account_id}:key/*"
        Condition = { "ForAnyValue:StringEquals" = { "kms:ResourceAliases" = local.alias } }
      },
      {
        Sid      = "ActivatedRun"
        Effect   = "Allow"
        Action   = "kms:Sign"
        Resource = "arn:aws:kms:*:${data.aws_caller_identity.current.account_id}:key/*"
        Condition = {
          "ForAnyValue:StringEquals" = { "kms:ResourceAliases" = local.alias }
          StringEquals = {
            "kms:SigningAlgorithm"                                = local.signing_algorithm
            "kms:MessageType"                                     = "DIGEST"
            "aws:TransactionContext/IdentityProvider/run_id"      = "$${aws:PrincipalTag/activation-run, 'none'}"
            "aws:TransactionContext/IdentityProvider/run_attempt" = "$${aws:PrincipalTag/activation-attempt, 'none'}"
          }
        }
      },
      {
        Sid       = "Deactivation"
        Effect    = "Allow"
        Action    = "iam:UntagRole"
        Resource  = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/images-release"
        Condition = { "ForAllValues:StringEquals" = { "aws:TagKeys" = local.activation } }
      },
    ]
  })
}

# A run removes its own activation as its signing ends, which only disarms it
resource "aws_iam_role_policy" "release" {
  role = aws_iam_role.release.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["kms:GetPublicKey", "kms:DescribeKey", "kms:Sign"]
        Resource = aws_kms_key.signing.arn
      },
      {
        Effect    = "Allow"
        Action    = "iam:UntagRole"
        Resource  = aws_iam_role.release.arn
        Condition = { "ForAllValues:StringEquals" = { "aws:TagKeys" = local.activation } }
      },
    ]
  })
}
