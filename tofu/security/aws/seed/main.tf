locals {
  management_id = data.aws_organizations_organization.this.master_account_id
}

module "github" {
  source = "../../../modules/github"
}

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

# What the organisation's layers need in management, and nothing that could widen OrgTofuApply's own
# reach: no IAM but reads, the account alias and clearing its own activation, no Identity Center, EventBridge or SNS, none of the
# seed's own policies, no member, which only a person enters, through bootstrap, and nothing standing
resource "aws_iam_policy" "org_tofu_apply_boundary" {
  name = "org-tofu-apply-boundary"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "Organisation"
        Effect   = "Allow"
        Action   = ["organizations:*", "account:*", "budgets:*", "ce:*"]
        Resource = "*"
      },
      {
        Sid      = "ServiceLinkedRoles"
        Effect   = "Allow"
        Action   = "iam:CreateServiceLinkedRole"
        Resource = "arn:aws:iam::${local.management_id}:role/aws-service-role/*"
      },
      {
        # Management's own baseline
        Sid    = "Baseline"
        Effect = "Allow"
        Action = [
          "ec2:DeleteInternetGateway",
          "ec2:DeleteSubnet",
          "ec2:DeleteVpc",
          "ec2:Describe*",
          "ec2:DetachInternetGateway",
          "ec2:DisableEbsEncryptionByDefault",
          "ec2:EnableEbsEncryptionByDefault",
          "ec2:GetEbsEncryptionByDefault",
          "iam:CreateAccountAlias",
          "iam:DeleteAccountAlias",
        ]
        Resource = "*"
      },
      {
        # A run clears its own activation once it's done: removing a tag only disarms it
        Sid      = "Deactivation"
        Effect   = "Allow"
        Action   = "iam:UntagRole"
        Resource = "arn:aws:iam::${local.management_id}:role/org/OrgTofuApply"
      },
      {
        Sid      = "Reads"
        Effect   = "Allow"
        Action   = ["guardduty:ListOrganizationAdminAccounts", "iam:Get*", "iam:List*", "sso:Describe*", "sso:Get*", "sso:List*", "tag:ListRequiredTags"]
        Resource = "*"
      },
      {
        # Delegating the organisation's policies, or changing a root's email, would outlast any activation
        Sid    = "NeverDestructive"
        Effect = "Deny"
        Action = [
          "account:AcceptPrimaryEmailUpdate",
          "account:StartPrimaryEmailUpdate",
          "organizations:CloseAccount",
          "organizations:DeleteOrganization",
          "organizations:DeleteResourcePolicy",
          "organizations:LeaveOrganization",
          "organizations:PutResourcePolicy",
          "organizations:RemoveAccountFromOrganization",
        ]
        Resource = "*"
      },
      {
        # Who joins, where an account sits, and which services, administered from which member, act
        # across every account: each would outlast the run, outside an OU's SCPs or by a service's roles
        Sid    = "NothingStanding"
        Effect = "Deny"
        Action = [
          "organizations:DeregisterDelegatedAdministrator",
          "organizations:DisableAWSServiceAccess",
          "organizations:EnableAWSServiceAccess",
          "organizations:InviteAccountToOrganization",
          "organizations:MoveAccount",
          "organizations:RegisterDelegatedAdministrator",
        ]
        Resource = "*"
      },
      {
        # The seed's policies are what an activation must not undo
        Sid      = "SeedPoliciesStay"
        Effect   = "Deny"
        Action   = ["organizations:DeletePolicy", "organizations:DetachPolicy", "organizations:UpdatePolicy"]
        Resource = [aws_organizations_policy.release.arn, aws_organizations_policy.approvals.arn]
      },
      {
        Sid      = "PolicyTypesStay"
        Effect   = "Deny"
        Action   = "organizations:DisablePolicyType"
        Resource = "*"
      },
    ]
  })
}

# Activated by ManagementAdministrator, which no SCP binds either
module "org_tofu_apply" {
  source = "../../../modules/org-tofu-apply"

  permissions_boundary = aws_iam_policy.org_tofu_apply_boundary.arn

  depends_on = [aws_iam_openid_connect_provider.github]
}

# Management's plans: management's permission sets go to users alone, so its own administrators plan here
module "tofu_plan" {
  source = "../../../modules/tofu-plan"

  environments    = ["tofu-plan-org"]
  permission_sets = ["ManagementAdministrator"]

  depends_on = [aws_iam_openid_connect_provider.github]
}
