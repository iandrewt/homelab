locals {
  # Whose resource policies can grant outside the organisation, as AWS's identity perimeter example
  # has them; Cognito's identity pools exist for outsiders. Not acm-pca, which Access Analyzer refuses
  # in an RCP though Organizations takes it: the private CA is step-ca
  perimeter_services = [
    "aoss", "cloudtrail-data", "codeartifact", "cognito-identity", "cognito-idp", "dsql",
    "dynamodb", "ecr", "elasticfilesystem", "events", "kms", "logs", "s3", "schemas",
    "secretsmanager", "signer", "sns", "sqs", "ssm-incidents", "sts",
  ]
}

locals {
  perimeter_actions = concat(
    [for service in local.perimeter_services : "${service}:*" if !contains(["cognito-identity", "sts"], service)],
    [
      "sts:AssumeRole",
      "sts:DecodeAuthorizationMessage",
      "sts:GetAccessKeyInfo",
      "sts:GetFederationToken",
      "sts:GetServiceBearerToken",
      "sts:GetSessionToken",
    ],
  )
}

resource "aws_organizations_policy" "identity_perimeter" {
  name = "Identity perimeter"
  type = "RESOURCE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Not sts:SetContext, as AWS's example has it: a GitHub run's propagated identity sets
        # context on the role it federates to, as a principal outside the organisation
        Sid       = "OnlyTheOrganisation"
        Effect    = "Deny"
        Principal = "*"
        Action    = local.perimeter_actions
        Resource  = "*"
        Condition = {
          StringNotEqualsIfExists = { "aws:PrincipalOrgID" = local.organization_id }
          StringNotEquals         = { "aws:PrincipalType" = "Anonymous" }
          BoolIfExists            = { "aws:PrincipalIsAWSService" = "false" }
        }
      },
      {
        Sid       = "AnonymousOnlyThroughTheOrganisation"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = "*"
        Condition = {
          StringEquals            = { "aws:PrincipalType" = "Anonymous" }
          StringNotEqualsIfExists = { "aws:VpceOrgID" = local.organization_id }
        }
      },
      {
        Sid       = "OnlyServicesActingForTheOrganisation"
        Effect    = "Deny"
        Principal = "*"
        Action    = [for service in local.perimeter_services : "${service}:*"]
        Resource  = "*"
        Condition = {
          StringNotEqualsIfExists = { "aws:SourceOrgID" = local.organization_id }
          Null                    = { "aws:SourceAccount" = "false" }
          Bool                    = { "aws:PrincipalIsAWSService" = "true" }
        }
      },
      {
        Sid       = "OnlyTls"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = "*"
        Condition = { BoolIfExists = { "aws:SecureTransport" = "false" } }
      },
    ]
  })
}

module "github" {
  source = "../../../modules/github"
}

locals {
  # By OU, or the organisation's where one isn't named. Whether an account has a provider at all is baseline's
  usable_issuers = {
    organisation = local.identity_provider_issuers
    Deployments  = [local.github_issuer]
    Security     = [local.github_issuer]
  }

  only_issuers = {
    for where, issuers in local.usable_issuers : where => {
      Sid       = "OnlyTheseProviders"
      Effect    = "Deny"
      Principal = "*"
      Action    = "sts:AssumeRoleWithWebIdentity"
      Resource  = "*"
      Condition = {
        Null          = { "aws:FederatedProvider" = "false" }
        StringNotLike = { "aws:FederatedProvider" = [for issuer in issuers : "arn:aws:iam::*:oidc-provider/${issuer}"] }
      }
    }
  }
}

# Which issuers' tokens may take a role, and each one's outer limit, inside which a role's trust is its own: GitHub's
# federate only from this repository's own workflows, at main or a tag, which only you push, or at a
# pull request's merge ref to read. A subject's environment proves nothing: naming one makes it
resource "aws_organizations_policy" "federation" {
  name = "Federation"
  type = "RESOURCE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [
      local.only_issuers.organisation,
      {
        Sid       = "OnlyThisRepository"
        Effect    = "Deny"
        Principal = "*"
        Action    = "sts:AssumeRoleWithWebIdentity"
        Resource  = "*"
        Condition = {
          Null            = { "token.actions.githubusercontent.com:repository_id" = "false" }
          StringNotEquals = { "token.actions.githubusercontent.com:repository_id" = module.github.repository_id }
        }
      },
      {
        Sid       = "OnlyItsWorkflows"
        Effect    = "Deny"
        Principal = "*"
        Action    = "sts:AssumeRoleWithWebIdentity"
        Resource  = "*"
        Condition = {
          Null = { "token.actions.githubusercontent.com:repository_id" = "false" }
          StringNotLike = {
            "token.actions.githubusercontent.com:job_workflow_ref" = [
              for ref in ["refs/heads/main", "refs/tags/*", "refs/pull/*/merge"] : "${module.github.workflows}/*@${ref}"
            ]
          }
        }
      },
      {
        # Fixed roles keeps them reading
        Sid         = "PullRequestsOnlyRead"
        Effect      = "Deny"
        Principal   = "*"
        Action      = "sts:AssumeRoleWithWebIdentity"
        NotResource = local.readers
        Condition   = { StringLike = { "token.actions.githubusercontent.com:job_workflow_ref" = "*@refs/pull/*" } }
      },
    ]
  })
}

resource "aws_organizations_policy" "ou_federation" {
  for_each = { for ou, statement in local.only_issuers : ou => statement if ou != "organisation" }

  name    = "Federation - ${each.key}"
  type    = "RESOURCE_CONTROL_POLICY"
  content = jsonencode({ Version = "2012-10-17", Statement = [each.value] })
}

resource "aws_organizations_policy_attachment" "ou_federation" {
  for_each = aws_organizations_policy.ou_federation

  policy_id = each.value.id
  target_id = local.ou_ids[each.key]
}

# Nothing of the organisation's reaches into the lab but management, through bootstrap
resource "aws_organizations_policy" "sandbox_rcp" {
  name = "Sandbox"
  type = "RESOURCE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "OnlySandboxReachesIn"
      Effect    = "Deny"
      Principal = "*"
      Action    = local.perimeter_actions
      Resource  = "*"
      Condition = merge({
        StringEquals    = { "aws:PrincipalOrgID" = local.organization_id }
        StringNotEquals = { "aws:PrincipalAccount" = local.management_id }
        BoolIfExists    = { "aws:PrincipalIsAWSService" = "false" }
      }, local.sandbox)
    }]
  })
}

resource "aws_organizations_policy_attachment" "sandbox_rcp" {
  policy_id = aws_organizations_policy.sandbox_rcp.id
  target_id = local.ou_ids["Sandbox"]
}

resource "aws_organizations_policy_attachment" "root_rcps" {
  for_each = {
    identity_perimeter = aws_organizations_policy.identity_perimeter.id
    federation         = aws_organizations_policy.federation.id
  }

  policy_id = each.value
  target_id = local.root_id
}
