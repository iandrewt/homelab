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
        Action = concat(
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
        Resource = "*"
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

# The outer limit on GitHub's tokens, inside which each role's trust is its own: only this
# repository's federate, however loose a trust is. A token without the claim is another issuer's,
# which the Identity providers SCP already limits
resource "aws_organizations_policy" "github" {
  name = "GitHub"
  type = "RESOURCE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "OnlyThisRepository"
      Effect    = "Deny"
      Principal = "*"
      Action    = "sts:AssumeRoleWithWebIdentity"
      Resource  = "*"
      Condition = {
        Null            = { "token.actions.githubusercontent.com:repository_id" = "false" }
        StringNotEquals = { "token.actions.githubusercontent.com:repository_id" = module.github.repository_id }
      }
    }]
  })
}

# Each approved issuer's outer limit, inside which a role's trust is its own: GitHub's tokens
# federate only from this repository, however loose a trust is. A token without the claim is
# another issuer's, which the Identity SCP limits; a cluster's will pin its subjects to its team's accounts
resource "aws_organizations_policy" "federation" {
  name = "Federation"
  type = "RESOURCE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "OnlyThisRepository"
      Effect    = "Deny"
      Principal = "*"
      Action    = "sts:AssumeRoleWithWebIdentity"
      Resource  = "*"
      Condition = {
        Null            = { "token.actions.githubusercontent.com:repository_id" = "false" }
        StringNotEquals = { "token.actions.githubusercontent.com:repository_id" = module.github.repository_id }
      }
    }]
  })
}

resource "aws_organizations_policy_attachment" "root_rcps" {
  for_each = {
    identity_perimeter = aws_organizations_policy.identity_perimeter.id
    github             = aws_organizations_policy.github.id
    federation         = aws_organizations_policy.federation.id
  }

  policy_id = each.value
  target_id = local.root_id
}
