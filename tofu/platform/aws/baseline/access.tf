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

# Everything, until something is refused to every team: then tightening it is one policy
resource "aws_iam_policy" "tenant_boundary" {
  for_each = local.team_tier
  provider = aws.account[each.key]

  name        = "tenant-boundary"
  path        = "/org/"
  description = "What a team's roles can never exceed"

  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "*", Resource = "*" }]
  })
}

# CI's alone: a person applies only by break-glass, through bootstrap. Anything a team-tier account
# holds is inside the SCPs, so within them it administers the account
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

resource "aws_iam_role_policy_attachment" "tofu_apply" {
  for_each = local.team_tier
  provider = aws.account[each.key]

  role       = aws_iam_role.tofu_apply[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}
