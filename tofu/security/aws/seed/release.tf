module "accounts" {
  source = "../../../modules/accounts"
}

locals {
  # A person's session names Identity Center as its issuer, by trusted identity propagation, through
  # every role it chains to; a run's names GitHub, and a service's or a StackSet's names nothing
  not_a_person = { StringNotEqualsIfExists = { "aws:OriginIdentity/Issuer" = local.sso_instance_arn } }

  release_accounts = {
    for slug, account in module.accounts.accounts : slug => module.accounts.ids[slug]
    if account.tier == "release" && contains(keys(module.accounts.ids), slug)
  }
}

# What signs, and what reports a change to it, is a person's to change, however a session reached it:
# an activated run holds the org tier, and must not hold the release tier too. baseline's
# roles and policies, under /org/, stay the org tier's. On each account, so moving it keeps it
resource "aws_organizations_policy" "release" {
  name        = "Release"
  description = "What signs is changed by a person alone"
  type        = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # images-release signs once activated, and TofuPlan reads. A service's own key, which only it uses and
        # no one changes, is anyone's: Lambda decrypts a function's environment as the function
        Sid      = "KeysArePeoples"
        Effect   = "Deny"
        Action   = "kms:*"
        Resource = "*"
        Condition = merge(local.not_a_person, {
          ArnNotLike                   = { "aws:PrincipalArn" = ["arn:aws:iam::*:role/images-release", "arn:aws:iam::*:role/org/TofuPlan"] }
          "ForAllValues:StringNotLike" = { "kms:ResourceAliases" = "alias/aws/*" }
        })
      },
      {
        Sid       = "EventsArePeoples"
        Effect    = "Deny"
        Action    = "events:*"
        Resource  = "*"
        Condition = merge(local.not_a_person, { ArnNotLike = { "aws:PrincipalArn" = "arn:aws:iam::*:role/org/TofuPlan" } })
      },
      {
        Sid    = "RolesArePeoples"
        Effect = "Deny"
        Action = [
          "iam:AttachRolePolicy",
          "iam:CreatePolicy",
          "iam:CreatePolicyVersion",
          "iam:CreateRole",
          "iam:DeletePolicy",
          "iam:DeletePolicyVersion",
          "iam:DeleteRole",
          "iam:DeleteRolePermissionsBoundary",
          "iam:DeleteRolePolicy",
          "iam:DetachRolePolicy",
          "iam:PutRolePermissionsBoundary",
          "iam:PutRolePolicy",
          "iam:SetDefaultPolicyVersion",
          "iam:TagPolicy",
          "iam:UntagPolicy",
          "iam:UpdateAssumeRolePolicy",
          "iam:UpdateRole",
        ]
        NotResource = ["arn:aws:iam::*:role/org/*", "arn:aws:iam::*:policy/org/*"]
        Condition   = local.not_a_person
      },
      {
        Sid         = "TagsArePeoples"
        Effect      = "Deny"
        Action      = ["iam:TagRole", "iam:UntagRole"]
        NotResource = ["arn:aws:iam::*:role/org/*", "arn:aws:iam::*:role/images-release"]
        Condition   = local.not_a_person
      },
      # A release is activated by its tags: by a person, or the broker once you've approved it. A run removes
      # its own as it ends, and the broker's schedule if it doesn't, which only disarms it
      {
        Sid       = "ReleasesAreActivatedByPeople"
        Effect    = "Deny"
        Action    = "iam:TagRole"
        Resource  = "arn:aws:iam::*:role/images-release"
        Condition = merge(local.not_a_person, { ArnNotLike = { "aws:PrincipalArn" = "arn:aws:iam::*:role/release/ReleaseActivate" } })
      },
      {
        Sid       = "ARunDeactivatesItself"
        Effect    = "Deny"
        Action    = "iam:UntagRole"
        Resource  = "arn:aws:iam::*:role/images-release"
        Condition = merge(local.not_a_person, { ArnNotLike = { "aws:PrincipalArn" = ["arn:aws:iam::*:role/images-release", "arn:aws:iam::*:role/release/*"] } })
      },
      {
        Sid       = "AnActivationIsItsTwoTags"
        Effect    = "Deny"
        Action    = ["iam:TagRole", "iam:UntagRole"]
        Resource  = "arn:aws:iam::*:role/images-release"
        Condition = merge(local.not_a_person, { "ForAnyValue:StringNotEquals" = { "aws:TagKeys" = ["activation-run", "activation-attempt"] } })
      },
    ]
  })
}

resource "aws_organizations_policy_attachment" "release" {
  for_each = local.release_accounts

  policy_id = aws_organizations_policy.release.id
  target_id = each.value
}
