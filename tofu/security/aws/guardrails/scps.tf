locals {
  bootstrap_role = "arn:aws:iam::*:role/OrganizationAccountAccessRole"
  org_tofu_apply = "arn:aws:iam::*:role/org/OrgTofuApply"

  # Allowed in every region: services with no regional resources of their own, and allow
  # inspecting resources in denied regions
  anywhere = [
    "access-analyzer:*",
    "account:*",
    "artifact:*",
    "autoscaling:Describe*",
    "aws-marketplace-management:*",
    "aws-marketplace:*",
    "aws-portal:*",
    "bcm-dashboards:*",
    "bcm-data-exports:*",
    "bcm-pricing-calculator:*",
    "bcm-recommended-actions:*",
    "billing:*",
    "billingconductor:*",
    "budgets:*",
    "ce:*",
    "chatbot:*",
    "cloudfront-keyvaluestore:*",
    "cloudfront:*",
    "cloudtrail:Describe*",
    "cloudtrail:Get*",
    "cloudtrail:List*",
    "cloudtrail:LookupEvents",
    "compute-optimizer:*",
    "consoleapp:*",
    "consolidatedbilling:*",
    "cost-optimization-hub:*",
    "cur:*",
    "ec2:Describe*",
    "ecs:List*",
    "freetier:*",
    "globalaccelerator:*",
    "health:*",
    "iam:*",
    "invoicing:*",
    "networkmanager:*",
    "notifications-contacts:*",
    "notifications:*",
    "organizations:*",
    "outposts:List*",
    "payments:*",
    "pricing:*",
    "pricingplanmanager:*",
    "purchase-orders:*",
    "rds:Describe*",
    "route53-recovery-cluster:*",
    "route53-recovery-control-config:*",
    "route53-recovery-readiness:*",
    "route53:*",
    "route53domains:*",
    "s3:*AccountPublicAccessBlock",
    "s3:*MultiRegionAccessPoint*",
    "s3:*StorageLens*",
    "s3:GetBucketLocation",
    "s3:ListAllMyBuckets",
    "savingsplans:*",
    "security-ir:*",
    "shield:*",
    "signin:*",
    "sts:*",
    "support-console:*",
    "support:*",
    "supportapp:*",
    "supportplans:*",
    "sustainability:*",
    "tax:*",
    "trustedadvisor:*",
    "waf:*",
  ]

  # Regional services that global ones depend on, allowed in the one region they have to be in.
  pinned = {
    "us-east-1" = [
      "acm:*",
      "cloudwatch:*",
      "ecr-public:*",
      "events:*",
      "fms:*",
      "kms:*",
      "logs:*",
      "sns:*",
      "wafv2:*",
    ]
  }

  # What a person may be in Deployments: a reader, the account's TofuPlan, their team's state role,
  # Activate, or bootstrap, which a person reaches by hand
  deployment_sets = ["SecurityAudit"]
  deployment_roles = [
    "arn:aws:iam::*:role/org/TofuPlan",
    "arn:aws:iam::*:role/org/Activate",
    "arn:aws:iam::*:role/tofu-state/*",
    local.bootstrap_role,
  ]
}

resource "aws_organizations_policy" "guardrails" {
  name = "Guardrails"
  type = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "StayInTheOrganisation"
        Effect   = "Deny"
        Action   = "organizations:LeaveOrganization"
        Resource = "*"
      },
      {
        Sid      = "NoRootUser"
        Effect   = "Deny"
        Action   = "*"
        Resource = "*"
        Condition = {
          ArnLike = { "aws:PrincipalArn" = "arn:aws:iam::*:root" }
          Null    = { "aws:AssumedRoot" = "true" }
        }
      },
      {
        Sid      = "RegionsFromManagement"
        Effect   = "Deny"
        Action   = ["account:EnableRegion", "account:DisableRegion"]
        Resource = "*"
      },
      {
        Sid      = "NoDefaultVpcs"
        Effect   = "Deny"
        Action   = ["ec2:CreateDefaultVpc", "ec2:CreateDefaultSubnet"]
        Resource = "*"
      },
      {
        Sid    = "EntraOwnsIdentities"
        Effect = "Deny"
        Action = [
          "identitystore:Create*",
          "identitystore:Delete*",
          "identitystore:Update*",
          "sso-directory:CreateBearerToken",
          "sso:CreateInstanceAccessControlAttributeConfiguration",
          "sso:DeleteInstanceAccessControlAttributeConfiguration",
          "sso:UpdateInstanceAccessControlAttributeConfiguration",
        ]
        Resource = "*"
      },
      {
        # `aws login`'s sessions refresh without asking whoever granted the role, so outlive revoking
        # it; account access manager's own API serves the CLI instead
        Sid      = "NoAwsLogin"
        Effect   = "Deny"
        Action   = ["signin:AuthorizeOAuth2Access", "signin:CreateOAuth2Token"]
        Resource = "arn:aws:signin:*:*:oauth2/public-client/*"
      },
      {
        # Who may be what: identity-center's, as Identity's bootstrap or an activated run. Enabling and
        # deleting it are management's, which no SCP binds
        Sid    = "AccessIsIdentitys"
        Effect = "Deny"
        Action = [
          "account-access:CreateApplication",
          "account-access:CreateEntitlement",
          "account-access:DeleteApplication",
          "account-access:DeleteEntitlement",
          "account-access:TagResource",
          "account-access:UntagResource",
        ]
        Resource = "*"
        Condition = {
          ArnNotLike = {
            "aws:PrincipalArn" = [for role in ["OrganizationAccountAccessRole", "org/OrgTofuApply"] : "arn:aws:iam::${local.account_ids["identity"]}:role/${role}"]
          }
        }
      },
      {
        Sid      = "NoLongLivedCredentials"
        Effect   = "Deny"
        Action   = ["iam:CreateAccessKey", "iam:CreateLoginProfile", "iam:CreateUser"]
        Resource = "*"
      },
      {
        # The data perimeter's exemption keys, which mean nothing yet and so can't be granted until they do
        Sid       = "NoDataPerimeterTags"
        Effect    = "Deny"
        Action    = "*"
        Resource  = "*"
        Condition = { "ForAnyValue:StringLike" = { "aws:TagKeys" = ["dp:*", "Dp:*", "dP:*", "DP:*"] } }
      },
      {
        # .au has no transfer lock
        Sid    = "DomainsStay"
        Effect = "Deny"
        Action = [
          "route53domains:DisableDomainAutoRenew",
          "route53domains:RetrieveDomainAuthCode",
          "route53domains:TransferDomainToAnotherAwsAccount",
        ]
        Resource  = "*"
        Condition = { ArnNotLike = { "aws:PrincipalArn" = local.bootstrap_role } }
      },
      {
        Sid       = "RetentionIsBreakGlass"
        Effect    = "Deny"
        Action    = "s3:BypassGovernanceRetention"
        Resource  = "*"
        Condition = { ArnNotLike = { "aws:PrincipalArn" = local.bootstrap_role } }
      },
      {
        # CI never needs either, even activated; a person's session's SubjectType is `user`
        Sid      = "NeverWorkloads"
        Effect   = "Deny"
        Action   = ["s3:BypassGovernanceRetention", "route53domains:RetrieveDomainAuthCode", "route53domains:TransferDomainToAnotherAwsAccount"]
        Resource = "*"
        Condition = {
          StringEquals = { "aws:OriginIdentity/SubjectType" = "workload" }
        }
      },
      {
        Sid    = "DetectionStaysOn"
        Effect = "Deny"
        Action = [
          "access-analyzer:CreateArchiveRule",
          "access-analyzer:DeleteAnalyzer",
          "access-analyzer:UpdateArchiveRule",
          "cloudtrail:DeleteTrail",
          "cloudtrail:PutEventSelectors",
          "cloudtrail:StopLogging",
          "cloudtrail:UpdateTrail",
          "guardduty:CreateFilter",
          "guardduty:DeleteDetector",
          "guardduty:DeleteMembers",
          "guardduty:DisassociateFromAdministratorAccount",
          "guardduty:DisassociateFromMasterAccount",
          "guardduty:DisassociateMembers",
          "guardduty:StopMonitoringMembers",
          "guardduty:UpdateDetector",
          "guardduty:UpdateFilter",
        ]
        Resource  = "*"
        Condition = { ArnNotLike = { "aws:PrincipalArn" = [local.bootstrap_role, local.org_tofu_apply] } }
      },
    ]
  })
}

locals {
  # Every identity provider's issuer, as IAM's issuer keys give it: OIDC's host and path
  identity_provider_issuers = ["token.actions.githubusercontent.com"]

  identity_provider_actions = [
    "iam:CreateOpenIDConnectProvider",
    "iam:CreateSAMLProvider",
    "iam:UpdateOpenIDConnectProvider",
    "iam:UpdateSAMLProvider",
  ]
}

# An identity provider is the organisation's: platform/aws/baseline makes them, as an activated run,
# or bootstrap for a new account's first; a role's trust in one is its own. The issuer statements
# are AWS's own, for trusted identity propagation, and bind bootstrap too
resource "aws_organizations_policy" "identity_providers" {
  name = "Identity providers"
  type = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "ProvidersAreTheOrgs"
        Effect = "Deny"
        Action = concat(local.identity_provider_actions, [
          "iam:AddClientIDToOpenIDConnectProvider",
          "iam:DeleteOpenIDConnectProvider",
          "iam:DeleteSAMLProvider",
          "iam:RemoveClientIDFromOpenIDConnectProvider",
          "iam:TagOpenIDConnectProvider",
          "iam:TagSAMLProvider",
          "iam:UntagOpenIDConnectProvider",
          "iam:UntagSAMLProvider",
          "iam:UpdateOpenIDConnectProviderThumbprint",
        ])
        Resource  = "*"
        Condition = { ArnNotLike = { "aws:PrincipalArn" = [local.bootstrap_role, local.org_tofu_apply] } }
      },
      {
        Sid      = "OnlyApprovedIssuers"
        Effect   = "Deny"
        Action   = ["iam:CreateOpenIDConnectProvider", "iam:UpdateSAMLProvider"]
        Resource = "*"
        Condition = {
          Null                          = { "iam:RequestIdentityProviderIssuers" = "false" }
          "ForAnyValue:StringNotEquals" = { "iam:RequestIdentityProviderIssuers" = local.identity_provider_issuers }
        }
      },
      {
        # Federation is IAM's OIDC alone: no SAML, no Cognito identity pool, no Roles Anywhere until
        # the private CA, and no Identity Center but the organisation's
        Sid    = "OnlyIAMFederation"
        Effect = "Deny"
        Action = [
          "cognito-identity:CreateIdentityPool",
          "iam:CreateSAMLProvider",
          "rolesanywhere:CreateTrustAnchor",
          "sso:CreateInstance",
        ]
        Resource = "*"
      },
      {
        Sid      = "PropagationOnlyFromApprovedIssuers"
        Effect   = "Deny"
        Action   = local.identity_provider_actions
        Resource = "*"
        Condition = {
          Bool                          = { "iam:EnableIdentityPropagation" = "true" }
          Null                          = { "iam:ResourceIdentityProviderIssuers" = "false" }
          "ForAnyValue:StringNotEquals" = { "iam:ResourceIdentityProviderIssuers" = local.identity_provider_issuers }
        }
      },
      {
        Sid      = "PropagationOnlyFromKnownIssuers"
        Effect   = "Deny"
        Action   = local.identity_provider_actions
        Resource = "*"
        Condition = {
          Bool = { "iam:EnableIdentityPropagation" = "true" }
          Null = { "iam:ResourceIdentityProviderIssuers" = "true" }
        }
      },
    ]
  })
}

# The organisation's own: its accounts stay in it, its regions and domains are its, and what
# detects and retains stays on
resource "aws_organizations_policy" "organisation" {
  name = "Organisation"
  type = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "StayInTheOrganisation"
        Effect   = "Deny"
        Action   = "organizations:LeaveOrganization"
        Resource = "*"
      },
      {
        Sid      = "NoRootUser"
        Effect   = "Deny"
        Action   = "*"
        Resource = "*"
        Condition = {
          ArnLike = { "aws:PrincipalArn" = "arn:aws:iam::*:root" }
          Null    = { "aws:AssumedRoot" = "true" }
        }
      },
      {
        Sid      = "RegionsFromManagement"
        Effect   = "Deny"
        Action   = ["account:EnableRegion", "account:DisableRegion"]
        Resource = "*"
      },
      {
        Sid      = "NoDefaultVpcs"
        Effect   = "Deny"
        Action   = ["ec2:CreateDefaultVpc", "ec2:CreateDefaultSubnet"]
        Resource = "*"
      },
      {
        # .au has no transfer lock
        Sid    = "DomainsStay"
        Effect = "Deny"
        Action = [
          "route53domains:DisableDomainAutoRenew",
          "route53domains:RetrieveDomainAuthCode",
          "route53domains:TransferDomainToAnotherAwsAccount",
        ]
        Resource  = "*"
        Condition = { ArnNotLike = { "aws:PrincipalArn" = local.bootstrap_role } }
      },
      {
        Sid       = "RetentionIsBreakGlass"
        Effect    = "Deny"
        Action    = "s3:BypassGovernanceRetention"
        Resource  = "*"
        Condition = { ArnNotLike = { "aws:PrincipalArn" = local.bootstrap_role } }
      },
      {
        # CI never needs either, even activated; a person's session's SubjectType is `user`
        Sid      = "NeverWorkloads"
        Effect   = "Deny"
        Action   = ["s3:BypassGovernanceRetention", "route53domains:RetrieveDomainAuthCode", "route53domains:TransferDomainToAnotherAwsAccount"]
        Resource = "*"
        Condition = {
          StringEquals = { "aws:OriginIdentity/SubjectType" = "workload" }
        }
      },
      {
        Sid    = "DetectionStaysOn"
        Effect = "Deny"
        Action = [
          "access-analyzer:CreateArchiveRule",
          "access-analyzer:DeleteAnalyzer",
          "access-analyzer:UpdateArchiveRule",
          "cloudtrail:DeleteTrail",
          "cloudtrail:PutEventSelectors",
          "cloudtrail:StopLogging",
          "cloudtrail:UpdateTrail",
          "guardduty:CreateFilter",
          "guardduty:DeleteDetector",
          "guardduty:DeleteMembers",
          "guardduty:DisassociateFromAdministratorAccount",
          "guardduty:DisassociateFromMasterAccount",
          "guardduty:DisassociateMembers",
          "guardduty:StopMonitoringMembers",
          "guardduty:UpdateDetector",
          "guardduty:UpdateFilter",
        ]
        Resource  = "*"
        Condition = { ArnNotLike = { "aws:PrincipalArn" = [local.bootstrap_role, local.org_tofu_apply] } }
      },
    ]
  })
}

# Who is whom: Entra's people, Identity's access, and the organisation's identity providers, which
# platform/aws/baseline makes as an activated run, or bootstrap for a new account's first; a role's
# trust in one is its own. The issuer statements are AWS's own, for trusted identity propagation,
# and bind bootstrap too
resource "aws_organizations_policy" "identity" {
  name = "Identity"
  type = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EntraOwnsIdentities"
        Effect = "Deny"
        Action = [
          "identitystore:Create*",
          "identitystore:Delete*",
          "identitystore:Update*",
          "sso-directory:CreateBearerToken",
          "sso:CreateInstanceAccessControlAttributeConfiguration",
          "sso:DeleteInstanceAccessControlAttributeConfiguration",
          "sso:UpdateInstanceAccessControlAttributeConfiguration",
        ]
        Resource = "*"
      },
      {
        # `aws login`'s sessions refresh without asking whoever granted the role, so outlive revoking
        # it; account access manager's own API serves the CLI instead
        Sid      = "NoAwsLogin"
        Effect   = "Deny"
        Action   = ["signin:AuthorizeOAuth2Access", "signin:CreateOAuth2Token"]
        Resource = "arn:aws:signin:*:*:oauth2/public-client/*"
      },
      {
        # Who may be what: identity-center's, as Identity's bootstrap or an activated run. Enabling and
        # deleting it are management's, which no SCP binds
        Sid    = "AccessIsIdentitys"
        Effect = "Deny"
        Action = [
          "account-access:CreateApplication",
          "account-access:CreateEntitlement",
          "account-access:DeleteApplication",
          "account-access:DeleteEntitlement",
          "account-access:TagResource",
          "account-access:UntagResource",
        ]
        Resource = "*"
        Condition = {
          ArnNotLike = {
            "aws:PrincipalArn" = [for role in ["OrganizationAccountAccessRole", "org/OrgTofuApply"] : "arn:aws:iam::${local.account_ids["identity"]}:role/${role}"]
          }
        }
      },
      {
        Sid      = "NoLongLivedCredentials"
        Effect   = "Deny"
        Action   = ["iam:CreateAccessKey", "iam:CreateLoginProfile", "iam:CreateUser"]
        Resource = "*"
      },
      {
        Sid    = "ProvidersAreTheOrgs"
        Effect = "Deny"
        Action = concat(local.identity_provider_actions, [
          "iam:AddClientIDToOpenIDConnectProvider",
          "iam:DeleteOpenIDConnectProvider",
          "iam:DeleteSAMLProvider",
          "iam:RemoveClientIDFromOpenIDConnectProvider",
          "iam:TagOpenIDConnectProvider",
          "iam:TagSAMLProvider",
          "iam:UntagOpenIDConnectProvider",
          "iam:UntagSAMLProvider",
          "iam:UpdateOpenIDConnectProviderThumbprint",
        ])
        Resource  = "*"
        Condition = { ArnNotLike = { "aws:PrincipalArn" = [local.bootstrap_role, local.org_tofu_apply] } }
      },
      {
        Sid      = "OnlyApprovedIssuers"
        Effect   = "Deny"
        Action   = ["iam:CreateOpenIDConnectProvider", "iam:UpdateSAMLProvider"]
        Resource = "*"
        Condition = {
          Null                          = { "iam:RequestIdentityProviderIssuers" = "false" }
          "ForAnyValue:StringNotEquals" = { "iam:RequestIdentityProviderIssuers" = local.identity_provider_issuers }
        }
      },
      {
        # Federation is IAM's OIDC alone: no SAML, no Cognito identity pool, no Roles Anywhere until
        # the private CA, and no Identity Center but the organisation's
        Sid    = "OnlyIAMFederation"
        Effect = "Deny"
        Action = [
          "cognito-identity:CreateIdentityPool",
          "iam:CreateSAMLProvider",
          "rolesanywhere:CreateTrustAnchor",
          "sso:CreateInstance",
        ]
        Resource = "*"
      },
      {
        Sid      = "PropagationOnlyFromApprovedIssuers"
        Effect   = "Deny"
        Action   = local.identity_provider_actions
        Resource = "*"
        Condition = {
          Bool                          = { "iam:EnableIdentityPropagation" = "true" }
          Null                          = { "iam:ResourceIdentityProviderIssuers" = "false" }
          "ForAnyValue:StringNotEquals" = { "iam:ResourceIdentityProviderIssuers" = local.identity_provider_issuers }
        }
      },
      {
        Sid      = "PropagationOnlyFromKnownIssuers"
        Effect   = "Deny"
        Action   = local.identity_provider_actions
        Resource = "*"
        Condition = {
          Bool = { "iam:EnableIdentityPropagation" = "true" }
          Null = { "iam:ResourceIdentityProviderIssuers" = "true" }
        }
      },
    ]
  })
}

resource "aws_organizations_policy" "data_perimeter" {
  name = "Data perimeter"
  type = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # The data perimeter's exemption keys, which mean nothing yet and so can't be granted until they do
        Sid       = "NoDataPerimeterTags"
        Effect    = "Deny"
        Action    = "*"
        Resource  = "*"
        Condition = { "ForAnyValue:StringLike" = { "aws:TagKeys" = ["dp:*", "Dp:*", "dP:*", "DP:*"] } }
      },
    ]
  })
}

# baseline deletes every region's default VPC through the bootstrap role or OrgTofuApply, and plans
# it as TofuPlan, which reads alone; only bootstrap and an activated run can change them
locals {
  everywhere = [local.bootstrap_role, local.org_tofu_apply, "arn:aws:iam::*:role/org/TofuPlan"]
}

resource "aws_organizations_policy" "regions" {
  name = "Regions"
  type = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [{
        Sid       = "OnlyTheseRegions"
        Effect    = "Deny"
        NotAction = concat(local.anywhere, flatten(values(local.pinned)))
        Resource  = "*"
        Condition = {
          StringNotEquals = { "aws:RequestedRegion" = local.regions }
          ArnNotLike      = { "aws:PrincipalArn" = local.everywhere }
        }
      }],
      [for region, actions in local.pinned : {
        Sid      = "PinnedTo${replace(title(replace(region, "-", " ")), " ", "")}"
        Effect   = "Deny"
        Action   = actions
        Resource = "*"
        Condition = {
          StringNotEquals = { "aws:RequestedRegion" = concat(local.regions, [region]) }
          ArnNotLike      = { "aws:PrincipalArn" = local.everywhere }
        }
      }],
    )
  })
}

locals {
  role_changes = [
    "iam:AttachRolePolicy",
    "iam:CreateRole",
    "iam:DeleteRole",
    "iam:DeleteRolePermissionsBoundary",
    "iam:DeleteRolePolicy",
    "iam:DetachRolePolicy",
    "iam:PutRolePermissionsBoundary",
    "iam:PutRolePolicy",
    "iam:UpdateAssumeRolePolicy",
    "iam:UpdateRole",
    "iam:UpdateRoleDescription",
  ]

  policy_changes = ["iam:CreatePolicy", "iam:CreatePolicyVersion", "iam:DeletePolicy", "iam:DeletePolicyVersion", "iam:SetDefaultPolicyVersion"]
}

locals {
  activate = "arn:aws:iam::*:role/org/Activate"
  run_gate = "arn:aws:iam::*:policy/org/activated-run"
}

# Bootstrap's role, to everyone; what activates a run, and the gate it opens, to all but bootstrap; the
# organisation's own roles and policies, under /org/, to all but bootstrap and an activated run. A team's others are its own
resource "aws_organizations_policy" "bootstrap_role" {
  name = "Fixed roles"
  type = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "BootstrapRoleIsFixed"
        Effect   = "Deny"
        Action   = local.role_changes
        Resource = local.bootstrap_role
      },
      {
        Sid       = "ActivationIsFixed"
        Effect    = "Deny"
        Action    = local.role_changes
        Resource  = local.activate
        Condition = { ArnNotLike = { "aws:PrincipalArn" = local.bootstrap_role } }
      },
      {
        # Any key: a condition key's name ignores case, so Activation-Run would activate a run too
        Sid      = "OnlyActivateActivates"
        Effect   = "Deny"
        Action   = ["iam:CreateRole", "iam:TagRole", "iam:UntagRole"]
        Resource = local.org_tofu_apply
        Condition = {
          ArnNotLike = { "aws:PrincipalArn" = [local.bootstrap_role, local.activate] }
          Null       = { "aws:TagKeys" = "false" }
        }
      },
      {
        Sid       = "RunGateIsFixed"
        Effect    = "Deny"
        Action    = local.policy_changes
        Resource  = local.run_gate
        Condition = { ArnNotLike = { "aws:PrincipalArn" = local.bootstrap_role } }
      },
      {
        # Without it, OrgTofuApply is AdministratorAccess to any run
        Sid      = "RunGateStays"
        Effect   = "Deny"
        Action   = "iam:DetachRolePolicy"
        Resource = local.org_tofu_apply
        Condition = {
          ArnNotLike = { "aws:PrincipalArn" = local.bootstrap_role }
          ArnLike    = { "iam:PolicyARN" = local.run_gate }
        }
      },
      {
        Sid       = "OrgRolesAreFixed"
        Effect    = "Deny"
        Action    = local.role_changes
        Resource  = "arn:aws:iam::*:role/org/*"
        Condition = { ArnNotLike = { "aws:PrincipalArn" = [local.bootstrap_role, local.org_tofu_apply] } }
      },
      {
        Sid       = "OrgPoliciesAreFixed"
        Effect    = "Deny"
        Action    = local.policy_changes
        Resource  = "arn:aws:iam::*:policy/org/*"
        Condition = { ArnNotLike = { "aws:PrincipalArn" = [local.bootstrap_role, local.org_tofu_apply] } }
      },
    ]
  })
}

# Release machinery is administered by bootstrap alone. Every role in such an account was made by
# something already trusted, so the ways in from outside are Identity Center's: whoever
# administers its sets, or account access manager, could assign themselves anything here. The
# first statement holds even if trusted identity propagation is ever turned off
resource "aws_organizations_policy" "deployments" {
  name = "Deployments"
  type = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "OnlyReadingSets"
        Effect   = "Deny"
        Action   = "*"
        Resource = "*"
        Condition = {
          ArnLike = { "aws:PrincipalArn" = "arn:aws:iam::*:role/aws-reserved/sso.amazonaws.com/*" }
          ArnNotLike = {
            "aws:PrincipalArn" = [for set in local.deployment_sets : "arn:aws:iam::*:role/aws-reserved/sso.amazonaws.com/*/AWSReservedSSO_${set}_*"]
          }
        }
      },
      {
        Sid      = "PeopleOnlyPlanAndState"
        Effect   = "Deny"
        Action   = "*"
        Resource = "*"
        Condition = {
          StringEquals = { "aws:OriginIdentity/Issuer" = local.people }
          ArnNotLike = {
            "aws:PrincipalArn" = concat(
              local.deployment_roles,
              [for set in local.deployment_sets : "arn:aws:iam::*:role/aws-reserved/sso.amazonaws.com/*/AWSReservedSSO_${set}_*"],
            )
          }
        }
      },
    ]
  })
}

resource "aws_organizations_policy" "suspended" {
  name = "Suspended"
  type = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Sid = "Nothing", Effect = "Deny", Action = "*", Resource = "*" }]
  })
}

resource "aws_organizations_policy_attachment" "root_scps" {
  for_each = {
    guardrails         = aws_organizations_policy.guardrails.id
    regions            = aws_organizations_policy.regions.id
    identity_providers = aws_organizations_policy.identity_providers.id
    identity           = aws_organizations_policy.identity.id
    data_perimeter     = aws_organizations_policy.data_perimeter.id
    organisation       = aws_organizations_policy.organisation.id
  }

  policy_id = each.value
  target_id = local.root_id
}

# On the OUs, not the root: a new account is created in the root, where Organizations makes
# the role, and moved after
resource "aws_organizations_policy_attachment" "bootstrap_role" {
  for_each = local.ou_ids

  policy_id = aws_organizations_policy.bootstrap_role.id
  target_id = each.value
}

resource "aws_organizations_policy_attachment" "deployments" {
  policy_id = aws_organizations_policy.deployments.id
  target_id = local.ou_ids["Deployments"]
}

resource "aws_organizations_policy_attachment" "suspended" {
  policy_id = aws_organizations_policy.suspended.id
  target_id = local.ou_ids["Suspended"]
}
