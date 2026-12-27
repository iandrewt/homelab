locals {
  bootstrap_role = "arn:aws:iam::*:role/OrganizationAccountAccessRole"
  org_tofu_apply = "arn:aws:iam::*:role/org/OrgTofuApply"

  # Allowed in every region: services with no regional resources of their own, and those that join
  # networks where they are, since a connection or core network can't be held in Australia
  anywhere = [
    "access-analyzer:*",
    "account:*",
    "artifact:*",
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
    "compute-optimizer:*",
    "consoleapp:*",
    "consolidatedbilling:*",
    "cost-optimization-hub:*",
    "cur:*",
    "directconnect:*",
    "freetier:*",
    "globalaccelerator:*",
    "health:*",
    "iam:*",
    "interconnect:*",
    "invoicing:*",
    "networkmanager:*",
    "notifications-contacts:*",
    "notifications:*",
    "organizations:*",
    "payments:*",
    "pricing:*",
    "pricingplanmanager:*",
    "purchase-orders:*",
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

  # Regional services that global ones depend on, allowed in the regions they have to be in: us-east-1
  # for what's global, and us-west-2 for Network Manager's events and metrics. Disjoint, since each
  # group's statement refuses its actions everywhere else
  pinned = [
    {
      regions = ["us-east-1", "us-west-2"]
      actions = ["cloudwatch:*", "events:*", "logs:*"]
    },
    {
      regions = ["us-east-1"]
      actions = ["acm:*", "ecr-public:*", "fms:*", "kms:*", "q:*", "sns:*", "wafv2:*"]
    },
  ]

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

locals {
  # Every identity provider's issuer, as IAM's issuer keys give it: OIDC's host and path
  github_issuer             = "token.actions.githubusercontent.com"
  identity_provider_issuers = [local.github_issuer, "${module.issuers.kubernetes}/*"]

  identity_provider_actions = [
    "iam:CreateOpenIDConnectProvider",
    "iam:CreateSAMLProvider",
    "iam:UpdateOpenIDConnectProvider",
    "iam:UpdateSAMLProvider",
  ]
}

locals {
  # What a person may do by an Identity Center set outside Sandbox: NotAction takes no wildcard
  # service, so each service is named, by its read verbs. LogReader decrypts the trail
  identity_center_reads = {
    "access-analyzer"       = ["Get*", "List*"]
    "account"               = ["Get*", "List*"]
    "account-access"        = ["Get*", "List*"]
    "acm"                   = ["Describe*", "Get*", "List*", "Search*"]
    "aws-portal"            = ["Get*", "View*"]
    "billing"               = ["Get*", "List*"]
    "budgets"               = ["Describe*", "List*", "View*"]
    "ce"                    = ["Describe*", "Get*", "List*"]
    "cloudfront"            = ["Describe*", "Get*", "List*"]
    "cloudtrail"            = ["Describe*", "Get*", "List*", "Lookup*", "Search*"]
    "cloudwatch"            = ["BatchGet*", "Describe*", "Get*", "List*", "Search*"]
    "cost-optimization-hub" = ["Get*", "List*"]
    "ec2"                   = ["Describe*", "Get*", "List*", "Search*"]
    "events"                = ["Describe*", "Get*", "List*"]
    "freetier"              = ["Get*", "List*"]
    "guardduty"             = ["Describe*", "Get*", "List*"]
    "health"                = ["Describe*"]
    "iam"                   = ["Get*", "List*"]
    "identitystore"         = ["Describe*", "Get*", "List*"]
    "kms"                   = ["Decrypt", "Describe*", "Get*", "List*"]
    "lambda"                = ["Get*", "List*"]
    "logs"                  = ["Describe*", "FilterLogEvents", "Get*", "List*", "StartQuery", "StopQuery"]
    "notifications"         = ["Get*", "List*"]
    "organizations"         = ["Describe*", "List*"]
    "pricingplanmanager"    = ["Get*", "List*"]
    "resource-explorer-2"   = ["BatchGet*", "Get*", "List*", "Search*"]
    "route53"               = ["Get*", "List*"]
    "route53domains"        = ["Get*", "List*", "View*"]
    "s3"                    = ["Describe*", "Get*", "List*"]
    "servicequotas"         = ["Get*", "List*"]
    "sns"                   = ["Get*", "List*"]
    "sso"                   = ["Describe*", "Get*", "List*", "Search*"]
    "sts"                   = ["Get*"]
    "support"               = ["Describe*", "Get*", "List*", "Search*"]
    "tag"                   = ["Describe*", "Get*", "List*"]
    "trustedadvisor"        = ["Describe*", "Get*", "List*"]
    "wafv2"                 = ["Describe*", "Get*", "List*"]
  }
}

locals {
  # What anyone may launch: every burstable family, which trn1 isn't, and flex. A family beyond these
  # is a launcher's, a role under /org/, which only an activated run or bootstrap makes
  instance_types = ["t?.*", "t??.*", "*-flex.*"]
  launchers      = "arn:aws:iam::*:role/org/launchers/*"

  # What the record is read with: the trail's objects and every state
  record_keys = ["alias/cloudtrail", "alias/tofu-state"]
}

# The organisation's own: its accounts stay in it, its regions, domains and commitments are its, and
# what detects and retains stays on, readable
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
        # Bought in management, where they cover every account
        Sid    = "NoCommitments"
        Effect = "Deny"
        Action = [
          "aws-marketplace:AcceptAgreementApprovalRequest",
          "aws-marketplace:AcceptAgreementRequest",
          "aws-marketplace:Subscribe",
          "bedrock:CreateProvisionedModelThroughput",
          "dynamodb:PurchaseReservedCapacityOfferings",
          "ec2:AcceptReservedInstancesExchangeQuote",
          "ec2:PurchaseCapacityBlock",
          "ec2:PurchaseCapacityBlockExtension",
          "ec2:PurchaseHostReservation",
          "ec2:PurchaseReservedInstancesOffering",
          "ec2:PurchaseScheduledInstances",
          "elasticache:PurchaseReservedCacheNodesOffering",
          "es:PurchaseReservedElasticsearchInstanceOffering",
          "es:PurchaseReservedInstanceOffering",
          "memorydb:PurchaseReservedNodesOffering",
          "rds:PurchaseReservedDBInstancesOffering",
          "redshift:PurchaseReservedNodeOffering",
          "route53domains:RegisterDomain",
          "route53domains:TransferDomain",
          "sagemaker:CreateTrainingPlan",
          "savingsplans:CreateSavingsPlan",
          "shield:CreateSubscription",
          "supportplans:CreateSupportPlanSchedule",
        ]
        Resource = "*"
      },
      {
        # Whoever asks: a person, a run, an instance or a function. Starting one covers a resize, which
        # needs it stopped
        Sid      = "LaunchSmall"
        Effect   = "Deny"
        Action   = ["ec2:CreateFleet", "ec2:RunInstances", "ec2:StartInstances"]
        Resource = "arn:aws:ec2:*:*:instance/*"
        Condition = {
          StringNotLike = { "ec2:InstanceType" = local.instance_types }
          ArnNotLike    = { "aws:PrincipalArn" = local.launchers }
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
      {
        # Object Lock keeps the objects, not the key they're unreadable without
        Sid      = "RecordKeysStay"
        Effect   = "Deny"
        Action   = ["kms:DisableKey", "kms:ScheduleKeyDeletion"]
        Resource = "*"
        Condition = {
          "ForAnyValue:StringEquals" = { "kms:ResourceAliases" = local.record_keys }
          ArnNotLike                 = { "aws:PrincipalArn" = local.bootstrap_role }
        }
      },
      {
        # Or an alias moved off its key no longer names it above
        Sid       = "RecordAliasesStay"
        Effect    = "Deny"
        Action    = ["kms:DeleteAlias", "kms:UpdateAlias"]
        Resource  = [for alias in local.record_keys : "arn:aws:kms:*:*:${alias}"]
        Condition = { ArnNotLike = { "aws:PrincipalArn" = local.bootstrap_role } }
      },
      {
        # A key policy its writer can't administer locks everyone out for good
        Sid      = "NoKeyLockout"
        Effect   = "Deny"
        Action   = ["kms:CreateKey", "kms:PutKeyPolicy"]
        Resource = "*"
        Condition = {
          Bool       = { "kms:BypassPolicyLockoutSafetyCheck" = "true" }
          ArnNotLike = { "aws:PrincipalArn" = local.bootstrap_role }
        }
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
        # A stolen session or a rogue set reads and runs guests, and changes nothing else: a change is Tofu's. Sandbox is the lab
        Sid       = "IdentityCenterReads"
        Effect    = "Deny"
        NotAction = concat(flatten([for service, verbs in local.identity_center_reads : [for verb in verbs : "${service}:${verb}"]]), module.runbook.aws_actions)
        Resource  = "*"
        Condition = merge({
          ArnLike = { "aws:PrincipalArn" = "arn:aws:iam::*:role/aws-reserved/sso.amazonaws.com/*" }
        }, local.sandbox)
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
          Null                        = { "iam:RequestIdentityProviderIssuers" = "false" }
          "ForAnyValue:StringNotLike" = { "iam:RequestIdentityProviderIssuers" = local.identity_provider_issuers }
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
          Bool                        = { "iam:EnableIdentityPropagation" = "true" }
          Null                        = { "iam:ResourceIdentityProviderIssuers" = "false" }
          "ForAnyValue:StringNotLike" = { "iam:ResourceIdentityProviderIssuers" = local.identity_provider_issuers }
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

# Nothing leaves the organisation by a share, a grant, a public URL or a write. Joining another
# network to ours is the platform's, as an activated run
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
      {
        Sid       = "NoExternalResourceShares"
        Effect    = "Deny"
        Action    = ["ram:CreateResourceShare", "ram:UpdateResourceShare"]
        Resource  = "*"
        Condition = { Bool = { "ram:RequestedAllowsExternalPrincipals" = "true" } }
      },
      {
        Sid       = "NoPromotingToExternalShares"
        Effect    = "Deny"
        Action    = "ram:PromoteResourceShareCreatedFromPolicy"
        Resource  = "*"
        Condition = { Bool = { "ram:AllowsExternalPrincipals" = "true" } }
      },
      {
        # What shares beyond a resource policy the identity perimeter sees
        Sid    = "NoSharingOutside"
        Effect = "Deny"
        Action = [
          "appstream:UpdateImagePermissions",
          "auditmanager:StartAssessmentFrameworkShare",
          "cloud9:CreateEnvironmentMembership",
          "config:PutAggregationAuthorization",
          "config:PutConfigurationAggregator",
          "connect:BatchAssociateAnalyticsDataSet",
          "detective:CreateMembers",
          "directconnect:CreateDirectConnectGatewayAssociationProposal",
          "ds:ShareDirectory",
          "ec2:CreateNetworkInterfacePermission",
          "ec2:EnableAddressTransfer",
          "ec2:ModifyFpgaImageAttribute",
          "ec2:ModifyImageAttribute",
          "ec2:ModifySnapshotAttribute",
          "ec2:ModifyVpcEndpointServicePermissions",
          "fis:CreateTargetAccountConfiguration",
          "globalaccelerator:CreateCrossAccountAttachment",
          "guardduty:CreateMembers",
          "guardduty:InviteMembers",
          "lakeformation:BatchGrantPermissions",
          "lakeformation:GrantPermissions",
          "macie2:CreateInvitations",
          "macie2:CreateMember",
          "oam:CreateLink",
          "rds:ModifyDBClusterSnapshotAttribute",
          "rds:ModifyDBSnapshotAttribute",
          "redshift-serverless:PutResourcePolicy",
          "redshift:AuthorizeDataShare",
          "redshift:AuthorizeEndpointAccess",
          "redshift:AuthorizeSnapshotAccess",
          "securityhub:CreateMembers",
          "securityhub:InviteMembers",
          "servicecatalog:CreatePortfolioShare",
          "servicecatalog:UpdatePortfolioShare",
          "ssm:ModifyDocumentPermission",
          "workspaces:UpdateWorkspaceImagePermission",
        ]
        Resource  = "*"
        Condition = { ArnNotLike = { "aws:PrincipalArn" = [local.bootstrap_role, local.org_tofu_apply] } }
      },
      {
        Sid      = "KeyGrantsAreServices"
        Effect   = "Deny"
        Action   = "kms:CreateGrant"
        Resource = "*"
        Condition = {
          BoolIfExists = { "kms:GrantIsForAWSResource" = "false", "aws:PrincipalIsAWSService" = "false" }
        }
      },
      {
        Sid       = "NoPublicFunctionUrls"
        Effect    = "Deny"
        Action    = ["lambda:AddPermission", "lambda:CreateFunctionUrlConfig", "lambda:UpdateFunctionUrlConfig"]
        Resource  = "*"
        Condition = { StringEquals = { "lambda:FunctionUrlAuthType" = "NONE" } }
      },
      {
        # But in the lab, where joining is what's being tried
        Sid    = "JoiningIsThePlatforms"
        Effect = "Deny"
        Action = [
          "ec2:AcceptTransitGatewayPeeringAttachment",
          "ec2:AcceptVpcEndpointConnections",
          "ec2:AcceptVpcPeeringConnection",
          "ec2:CreateTransitGatewayPeeringAttachment",
          "ec2:CreateVpcEndpointServiceConfiguration",
          "ec2:CreateVpcPeeringConnection",
          "route53:AssociateVPCWithHostedZone",
          "route53:CreateVPCAssociationAuthorization",
        ]
        Resource  = "*"
        Condition = merge({ ArnNotLike = { "aws:PrincipalArn" = [local.bootstrap_role, local.org_tofu_apply] } }, local.sandbox)
      },
      {
        # A write to a bucket outside the organisation, any account's or none's, is data leaving
        Sid       = "WritesStayInside"
        Effect    = "Deny"
        Action    = ["s3:PutObject*", "s3:ReplicateObject", "s3:RestoreObject"]
        Resource  = "*"
        Condition = { StringNotEqualsIfExists = { "aws:ResourceOrgID" = local.organization_id } }
      },
    ]
  })
}

# Data is written only in Australia, and read beyond it only to find what shouldn't be there: baseline
# deletes every region's default VPC through the bootstrap role or OrgTofuApply, and plans it as
# TofuPlan, which reads alone, as SecurityAudit does. Sandbox holds none of the organisation's data, so
# tries what Australia hasn't got. Bedrock's global inference is refused with the rest: AWS evaluates it
# in region "unspecified"
locals {
  everywhere = [
    local.bootstrap_role,
    local.org_tofu_apply,
    "arn:aws:iam::*:role/org/TofuPlan",
    "arn:aws:iam::*:role/aws-reserved/sso.amazonaws.com/*/AWSReservedSSO_SecurityAudit_*",
  ]
}

resource "aws_organizations_policy" "regions" {
  name = "Regions"
  type = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Sid       = "OnlyTheseRegions"
          Effect    = "Deny"
          NotAction = concat(local.anywhere, flatten(local.pinned[*].actions))
          Resource  = "*"
          Condition = merge({
            StringNotEquals = { "aws:RequestedRegion" = local.regions }
            ArnNotLike      = { "aws:PrincipalArn" = local.everywhere }
          }, local.sandbox)
        },
        {
          # Amazon Q answers in us-east-1, and reads what you can as you to do it
          Sid       = "QReadsOnlySandbox"
          Effect    = "Deny"
          Action    = "q:PassRequest"
          Resource  = "*"
          Condition = local.sandbox
        },
      ],
      [for pin in local.pinned : {
        Sid      = "PinnedTo${join("", [for region in pin.regions : replace(title(replace(region, "-", " ")), " ", "")])}"
        Effect   = "Deny"
        Action   = pin.actions
        Resource = "*"
        Condition = merge({
          StringNotEquals = { "aws:RequestedRegion" = concat(local.regions, pin.regions) }
          ArnNotLike      = { "aws:PrincipalArn" = local.everywhere }
        }, local.sandbox)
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
  readers  = ["arn:aws:iam::*:role/org/TofuPlan", "arn:aws:iam::*:role/tofu-state/*"]
}

# Bootstrap's role, and Identity Center's, to everyone; what activates a run, the gate it opens, and what
# a pull request's run reaches, to all but bootstrap; the organisation's other roles and policies, under
# /org/, to all but bootstrap and an activated run. A team's others are its own
resource "aws_organizations_policy" "bootstrap_role" {
  name = "Fixed roles"
  type = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Its service-linked role writes them, which no SCP binds; and the guardrails exempt a set by
        # this path, so a role made here could pass for one
        Sid      = "IdentityCentersRolesAreFixed"
        Effect   = "Deny"
        Action   = concat(local.role_changes, ["iam:TagRole", "iam:UntagRole"])
        Resource = "arn:aws:iam::*:role/aws-reserved/*"
      },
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
        # Changed by a run, they'd hand its access to every pull request after it
        Sid       = "ReadersAreFixed"
        Effect    = "Deny"
        Action    = local.role_changes
        Resource  = local.readers
        Condition = { ArnNotLike = { "aws:PrincipalArn" = local.bootstrap_role } }
      },
      {
        # Any key: a condition key's name ignores case, so Activation-Run would activate a run too
        Sid      = "OnlyActivateActivates"
        Effect   = "Deny"
        Action   = ["iam:CreateRole", "iam:TagRole"]
        Resource = local.org_tofu_apply
        Condition = {
          ArnNotLike = { "aws:PrincipalArn" = [local.bootstrap_role, local.activate] }
          Null       = { "aws:TagKeys" = "false" }
        }
      },
      {
        # Removing a tag only disarms it, so a run clears its own once it's done
        Sid      = "OnlyActivateOrTheRunClears"
        Effect   = "Deny"
        Action   = "iam:UntagRole"
        Resource = local.org_tofu_apply
        Condition = {
          ArnNotLike = { "aws:PrincipalArn" = [local.bootstrap_role, local.activate, local.org_tofu_apply] }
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

# The lab reaches nothing of the organisation's but itself, as nothing else reaches it (the Sandbox RCP).
# Reading what the organisation is answers consoles that ask
resource "aws_organizations_policy" "sandbox" {
  name = "Sandbox"
  type = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "StaysInSandbox"
      Effect    = "Deny"
      NotAction = ["organizations:Describe*", "organizations:List*"]
      Resource  = "*"
      Condition = {
        StringEquals                 = { "aws:ResourceOrgID" = local.organization_id }
        "ForAllValues:StringNotLike" = { "aws:ResourceOrgPaths" = "${local.organization_id}/${local.root_id}/${local.ou_ids["Sandbox"]}/*" }
      }
    }]
  })
}

resource "aws_organizations_policy_attachment" "sandbox" {
  policy_id = aws_organizations_policy.sandbox.id
  target_id = local.ou_ids["Sandbox"]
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
    regions        = aws_organizations_policy.regions.id
    identity       = aws_organizations_policy.identity.id
    data_perimeter = aws_organizations_policy.data_perimeter.id
    organisation   = aws_organizations_policy.organisation.id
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
