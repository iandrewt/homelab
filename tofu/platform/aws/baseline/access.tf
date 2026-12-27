# What every member needs for CI to reach it: GitHub's issuer, which any workload's roles may
# federate through within the Identity providers SCP, the roles tofu runs as, and what activates
# one. Management's are the seed's. Through bootstrap alone, since SCPs let nothing else change either

locals {
  members   = { for slug, account in local.catalogue : slug => account }
  team_tier = { for slug, account in local.catalogue : slug => account if account.tier == "team" }
}

module "github" {
  source = "../../../modules/github"
}

resource "aws_iam_openid_connect_provider" "github" {
  for_each = local.members
  provider = aws.account[each.key]

  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

module "issuers" {
  source = "../../../modules/issuers"
}

# Outlives its cluster: AWS reads the keys from the issuer, so rebuilding one changes nothing here
resource "aws_iam_openid_connect_provider" "cluster" {
  for_each = merge([
    for slug, account in local.catalogue : {
      for cluster in try(account.clusters, []) : "${slug}/${cluster}" => { account = slug, cluster = cluster }
    }
  ]...)
  provider = aws.account[each.value.account]

  url            = "https://${module.issuers.kubernetes}/${each.value.cluster}"
  client_id_list = ["sts.amazonaws.com"]
}

module "account_access" {
  source = "../../../modules/account-access"

  providers = { aws = aws.account["management"] }
}

# A new account has none until this applies there, so that first apply is by hand
module "tofu_plan" {
  source   = "../../../modules/tofu-plan"
  for_each = { for slug, account in local.members : slug => account.owner }

  environments   = ["tofu-plan-${each.value}", "tofu-plan-org"]
  account_access = module.account_access.application

  providers  = { aws = aws.account[each.key] }
  depends_on = [aws_iam_openid_connect_provider.github]
}

module "org_tofu_apply" {
  source   = "../../../modules/org-tofu-apply"
  for_each = local.members

  providers  = { aws = aws.account[each.key] }
  depends_on = [aws_iam_openid_connect_provider.github]
}

# What makes an activation: an Administrator, through account access manager, tags OrgTofuApply
# with the run it may apply. Only bootstrap changes it, by ActivationIsFixed
resource "aws_iam_role" "activate" {
  for_each = local.members
  provider = aws.account[each.key]

  name        = "Activate"
  path        = "/org/"
  description = "Activates OrgTofuApply for one run"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      # It passes the identity source's attributes as session tags, and fails without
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
    }]
  })
}

resource "aws_iam_role_policy" "activate" {
  for_each = local.members
  provider = aws.account[each.key]

  role = aws_iam_role.activate[each.key].name
  name = "activation"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "Activation"
        Effect    = "Allow"
        Action    = ["iam:TagRole", "iam:UntagRole"]
        Resource  = module.org_tofu_apply[each.key].arn
        Condition = { "ForAllValues:StringEquals" = { "aws:TagKeys" = ["activation-run", "activation-attempt", "activation-plans"] } }
      },
      {
        Sid      = "Read"
        Effect   = "Allow"
        Action   = ["iam:GetRole", "iam:ListRoleTags"]
        Resource = module.org_tofu_apply[each.key].arn
      },
    ]
  })
}

# Everything but escaping it: a role is made or changed only under it, and nothing removes it, so
# nothing a team's role makes outlasts it with more than a team may hold
resource "aws_iam_policy" "tenant_boundary" {
  for_each = local.team_tier
  provider = aws.account[each.key]

  name        = "tenant-boundary"
  path        = "/org/"
  description = "What a team's roles can never exceed"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "Everything", Effect = "Allow", Action = "*", Resource = "*" },
      {
        Sid    = "RolesAreBounded"
        Effect = "Deny"
        Action = [
          "iam:AttachRolePolicy",
          "iam:CreateRole",
          "iam:DeleteRolePolicy",
          "iam:DetachRolePolicy",
          "iam:PutRolePermissionsBoundary",
          "iam:PutRolePolicy",
        ]
        Resource  = "*"
        Condition = { StringNotEquals = { "iam:PermissionsBoundary" = "arn:aws:iam::$${aws:PrincipalAccount}:policy/org/tenant-boundary" } }
      },
      { Sid = "BoundariesStay", Effect = "Deny", Action = "iam:DeleteRolePermissionsBoundary", Resource = "*" },
    ]
  })
}

locals {
  # The organisation's, which a team's applies read but never change; IAM is theirs for their own
  # roles alone, which the boundary keeps under it
  withheld = [
    "access-analyzer:*",
    "account:*",
    "aws-portal:*",
    "billing:*",
    "budgets:*",
    "ce:*",
    "cloudtrail:*",
    "config:*",
    "consolidatedbilling:*",
    "controltower:*",
    "cur:*",
    "detective:*",
    "fms:*",
    "freetier:*",
    "guardduty:*",
    "iam:*",
    "identitystore:*",
    "inspector2:*",
    "invoicing:*",
    "macie2:*",
    "organizations:*",
    "payments:*",
    "purchase-orders:*",
    "ram:*",
    "savingsplans:*",
    "securityhub:*",
    "sso-directory:*",
    "sso:*",
    "tax:*",
  ]
  teams_iam = [
    "iam:AddRoleToInstanceProfile",
    "iam:AttachRolePolicy",
    "iam:CreateInstanceProfile",
    "iam:CreatePolicy",
    "iam:CreatePolicyVersion",
    "iam:CreateRole",
    "iam:CreateServiceLinkedRole",
    "iam:DeleteInstanceProfile",
    "iam:DeletePolicy",
    "iam:DeletePolicyVersion",
    "iam:DeleteRole",
    "iam:DeleteRolePolicy",
    "iam:DeleteServiceLinkedRole",
    "iam:DetachRolePolicy",
    "iam:PassRole",
    "iam:PutRolePermissionsBoundary",
    "iam:PutRolePolicy",
    "iam:RemoveRoleFromInstanceProfile",
    "iam:SetDefaultPolicyVersion",
    "iam:TagInstanceProfile",
    "iam:TagPolicy",
    "iam:TagRole",
    "iam:UntagInstanceProfile",
    "iam:UntagPolicy",
    "iam:UntagRole",
    "iam:UpdateAssumeRolePolicy",
    "iam:UpdateRole",
    "iam:UpdateRoleDescription",
  ]
}

resource "aws_iam_policy" "tofu_apply" {
  for_each = local.team_tier
  provider = aws.account[each.key]

  name        = "tofu-apply"
  path        = "/org/"
  description = "What a team's applies may change"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "AllButTheOrganisations", Effect = "Allow", NotAction = local.withheld, Resource = "*" },
      { Sid = "TheirOwnRoles", Effect = "Allow", Action = local.teams_iam, Resource = "*" },
    ]
  })
}

# CI's alone: a person reaches the same as Operator, elevated
resource "aws_iam_role" "tofu_apply" {
  for_each = local.team_tier
  provider = aws.account[each.key]

  name                 = "TofuApply"
  path                 = "/org/"
  description          = "Applies the ${each.value.owner} team's layers, from CI"
  permissions_boundary = aws_iam_policy.tenant_boundary[each.key].arn

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github[each.key].arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud"              = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub"              = "repo:${module.github.repository}:environment:tofu-apply-${each.value.owner}"
          "token.actions.githubusercontent.com:job_workflow_ref" = module.github.workflow
          "token.actions.githubusercontent.com:actor_id"         = module.github.operator
        }
      }
    }]
  })
}

resource "aws_iam_role_policy_attachments_exclusive" "tofu_apply" {
  for_each = local.team_tier
  provider = aws.account[each.key]

  role_name   = aws_iam_role.tofu_apply[each.key].name
  policy_arns = [aws_iam_policy.tofu_apply[each.key].arn, "arn:aws:iam::aws:policy/ReadOnlyAccess"]
}

data "aws_organizations_organization" "this" {
  provider = aws.account["management"]
}

data "aws_organizations_organizational_units" "top" {
  provider = aws.account["management"]

  parent_id = data.aws_organizations_organization.this.roots[0].id
}

data "aws_organizations_organizational_unit_descendant_accounts" "sandbox" {
  provider = aws.account["management"]

  parent_id = one([for ou in data.aws_organizations_organizational_units.top.children : ou.id if ou.name == "Sandbox"])
}

locals {
  # By the OU's actual membership, as identity-center entitles it, so only an account under the
  # Sandbox's controls is one
  sandbox = toset(data.aws_organizations_organizational_unit_descendant_accounts.sandbox.accounts[*].name)

  # The lab's operators administer it; a team's reach what its applies do, so repairing by hand
  # needs no more than a merge already has
  operators = merge(
    { for slug in keys(local.team_tier) : slug => [aws_iam_policy.tofu_apply[slug].arn, "arn:aws:iam::aws:policy/ReadOnlyAccess"] },
    { for slug, account in local.members : slug => ["arn:aws:iam::aws:policy/AdministratorAccess"] if contains(local.sandbox, account.name) },
  )
}

# Standing but empty: account access manager hands it to the owner's operators, whom PIM makes
# members for an hour behind a YubiKey
resource "aws_iam_role" "operator" {
  for_each = local.operators
  provider = aws.account[each.key]

  name                 = "Operator"
  path                 = "/org/"
  description          = "Operates the account while the ${local.members[each.key].owner} team's operators are elevated"
  permissions_boundary = try(aws_iam_policy.tenant_boundary[each.key].arn, null)

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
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
    }]
  })
}

resource "aws_iam_role_policy_attachments_exclusive" "operator" {
  for_each = local.operators
  provider = aws.account[each.key]

  role_name   = aws_iam_role.operator[each.key].name
  policy_arns = each.value
}
