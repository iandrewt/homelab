data "aws_ssoadmin_instances" "this" {}

module "tenancy" {
  source = "../../../modules/tenancy"
}

module "runbook" {
  source = "../../../modules/runbook"
}

locals {
  instance_arn      = one(data.aws_ssoadmin_instances.this.arns)
  identity_store_id = one(data.aws_ssoadmin_instances.this.identity_store_ids)

  accounts    = module.accounts.accounts
  account_ids = module.accounts.ids

  trail_bucket = "arn:aws:s3:::cloudtrail-${local.account_ids["log-archive"]}-ap-southeast-2-an"
  # The tripwires' copy, which each of their mails links to
  trail_logs = "arn:aws:logs:ap-southeast-2:${local.account_ids["security-tooling"]}:log-group:/aws/cloudtrail/management-events"

  permission_sets = {
    Administrator = { description = "Administers an account", managed = ["AdministratorAccess"] }
    SecurityAudit = { description = "Reads configuration and findings", managed = ["SecurityAudit"] }
    Runbook = {
      description = "Runs a team's own instances: power, console output and snapshots"
      inline = jsonencode({
        Version = "2012-10-17"
        Statement = [
          {
            Sid      = "Read"
            Effect   = "Allow"
            Action   = ["ec2:Describe*", "ec2:GetConsoleOutput", "ec2:GetConsoleScreenshot"]
            Resource = "*"
          },
          {
            Sid      = "Power"
            Effect   = "Allow"
            Action   = ["ec2:RebootInstances", "ec2:StartInstances", "ec2:StopInstances"]
            Resource = "arn:aws:ec2:*:*:instance/*"
          },
          {
            Sid      = "SnapshotFrom"
            Effect   = "Allow"
            Action   = ["ec2:CreateSnapshot", "ec2:CreateSnapshots"]
            Resource = ["arn:aws:ec2:*:*:instance/*", "arn:aws:ec2:*:*:volume/*"]
          },
          {
            # Marked as its own as it's made, so it deletes only what it made
            Sid       = "Snapshot"
            Effect    = "Allow"
            Action    = ["ec2:CreateSnapshot", "ec2:CreateSnapshots"]
            Resource  = "arn:aws:ec2:*::snapshot/*"
            Condition = { StringEquals = { "aws:RequestTag/managed-by" = "runbook" } }
          },
          {
            Sid       = "TagAsMade"
            Effect    = "Allow"
            Action    = "ec2:CreateTags"
            Resource  = "arn:aws:ec2:*::snapshot/*"
            Condition = { StringEquals = { "ec2:CreateAction" = ["CreateSnapshot", "CreateSnapshots"] } }
          },
          {
            Sid       = "DeleteOwn"
            Effect    = "Allow"
            Action    = "ec2:DeleteSnapshot"
            Resource  = "arn:aws:ec2:*::snapshot/*"
            Condition = { StringEquals = { "aws:ResourceTag/managed-by" = "runbook" } }
          },
        ]
      })
    }
    LogReader = {
      description = "Reads the organisation's trail"
      inline = jsonencode({
        Version = "2012-10-17"
        Statement = [
          {
            Sid      = "Trail"
            Effect   = "Allow"
            Action   = ["s3:GetObject", "s3:ListBucket"]
            Resource = [local.trail_bucket, "${local.trail_bucket}/*"]
          },
          {
            Sid       = "TrailKey"
            Effect    = "Allow"
            Action    = "kms:Decrypt"
            Resource  = "arn:aws:kms:ap-southeast-2:${local.account_ids["log-archive"]}:key/*"
            Condition = { "ForAnyValue:StringEquals" = { "kms:ResourceAliases" = "alias/cloudtrail" } }
          },
          {
            Sid      = "TrailLogs"
            Effect   = "Allow"
            Action   = ["logs:DescribeLogStreams", "logs:FilterLogEvents", "logs:GetLogEvents", "logs:StartQuery"]
            Resource = [local.trail_logs, "${local.trail_logs}:*"]
          },
          {
            Sid      = "Queries"
            Effect   = "Allow"
            Action   = ["logs:DescribeLogGroups", "logs:DescribeQueries", "logs:GetQueryResults", "logs:StopQuery"]
            Resource = "*"
          },
        ]
      })
    }
  }

  members = [for slug in keys(local.accounts) : slug if contains(keys(local.account_ids), slug)]

  # The owner and Administrators read every account, by account access manager's entitlements below,
  # and change only the lab by hand: a change anywhere else is code, or break-glass through bootstrap.
  # By the OU's actual membership, so only an account under the Sandbox's controls is one
  sandbox = toset(data.aws_organizations_organizational_unit_descendant_accounts.sandbox.accounts[*].id)
  access = {
    for slug in local.members : slug => toset(["Administrators", module.tenancy.teams[local.accounts[slug].owner].title])
  }

  assignments = concat(
    flatten([
      for slug, groups in local.access : [
        for group in groups : { set = "Administrator", group = group, account = slug }
      ] if contains(local.sandbox, local.account_ids[slug])
    ]),
    [for slug in local.members : { set = "SecurityAudit", group = "Security", account = slug }],
    [
      for slug in local.members : { set = "Runbook", group = module.tenancy.teams[local.accounts[slug].owner].title, account = slug }
      if local.accounts[slug].tier == "team"
    ],
    [for slug in ["log-archive", "security-tooling"] : { set = "LogReader", group = "Security", account = slug }],
  )
}

data "aws_organizations_organizational_units" "top" {
  provider = aws.management

  parent_id = data.aws_organizations_organization.this.roots[0].id
}

data "aws_organizations_organization" "this" {
  provider = aws.management
}

data "aws_organizations_organizational_unit_descendant_accounts" "sandbox" {
  provider = aws.management

  parent_id = one([for ou in data.aws_organizations_organizational_units.top.children : ou.id if ou.name == "Sandbox"])
}

# Entra's, synced by SCIM: every group assigned to the AWS app, whose members it provisions
data "aws_identitystore_group" "this" {
  for_each = toset(module.tenancy.aws_groups)

  identity_store_id = local.identity_store_id

  alternate_identifier {
    unique_attribute {
      attribute_path  = "DisplayName"
      attribute_value = each.key
    }
  }
}

resource "aws_ssoadmin_permission_set" "this" {
  for_each = local.permission_sets

  instance_arn = local.instance_arn
  name         = each.key
  description  = each.value.description
}

resource "aws_ssoadmin_managed_policy_attachment" "this" {
  for_each = merge([
    for set, config in local.permission_sets : {
      for policy in try(config.managed, []) : "${set}/${policy}" => { set = set, policy = policy }
    }
  ]...)

  instance_arn       = local.instance_arn
  permission_set_arn = aws_ssoadmin_permission_set.this[each.value.set].arn
  managed_policy_arn = "arn:aws:iam::aws:policy/${each.value.policy}"
}

resource "aws_ssoadmin_permission_set_inline_policy" "this" {
  for_each = { for set, config in local.permission_sets : set => config.inline if can(config.inline) }

  instance_arn       = local.instance_arn
  permission_set_arn = aws_ssoadmin_permission_set.this[each.key].arn
  inline_policy      = each.value
}

resource "aws_ssoadmin_account_assignment" "this" {
  for_each = { for a in local.assignments : "${a.set}/${a.group}/${a.account}" => a }

  instance_arn       = local.instance_arn
  permission_set_arn = aws_ssoadmin_permission_set.this[each.value.set].arn
  principal_type     = "GROUP"
  principal_id       = data.aws_identitystore_group.this[each.value.group].group_id
  target_type        = "AWS_ACCOUNT"
  target_id          = local.account_ids[each.value.account]
}

module "account_access" {
  source = "../../../modules/account-access"

  providers = { aws = aws.management }
}

# The roles CI plans and keeps state as, for the people who'd otherwise chain to them: TofuPlan to
# the owner and Administrators, and each team's state role to the team; Activate to Administrators;
# Operator, in the lab and the team tier, to the owner's operators, whom PIM elevates. And what a team asks for in
# its file: a role it made in its own account, whose trust is its consent and the entitlement Identity's
locals {
  requested = flatten([
    for team, t in module.tenancy.teams : [
      for account, roles in try(t.roles, {}) : [
        for role in roles : { group = t.title, role = "arn:aws:iam::${local.account_ids[account]}:role/${role}", account = account, asked_by = team }
      ]
    ]
  ])

  entitlements = concat(
    flatten([
      for slug, groups in local.access : [
        for group in groups : { group = group, role = "arn:aws:iam::${local.account_ids[slug]}:role/org/TofuPlan", account = slug, asked_by = null }
      ]
    ]),
    [
      for slug in local.members :
      { group = "Administrators", role = "arn:aws:iam::${local.account_ids[slug]}:role/org/Activate", account = slug, asked_by = null }
    ],
    [
      for team, t in module.tenancy.teams :
      { group = t.title, role = "arn:aws:iam::${local.account_ids["tofu-state"]}:role/tofu-state/tofu-state-${team}", account = "tofu-state", asked_by = null }
    ],
    [
      for slug in local.members :
      { group = module.tenancy.operators.aws[local.accounts[slug].owner], role = "arn:aws:iam::${local.account_ids[slug]}:role/org/Operator", account = slug, asked_by = null }
      if contains(local.sandbox, local.account_ids[slug]) || local.accounts[slug].tier == "team"
    ],
    local.requested,
  )
}

# Replaced, never updated: keyed by what it grants, so a change is a different key
resource "aws_accountaccess_entitlement" "this" {
  for_each = { for e in local.entitlements : "${e.group}/${e.role}" => e }

  application_arn = module.account_access.application.arn

  entitlement {
    principal_role {
      principal {
        identity_center {
          group_id = data.aws_identitystore_group.this[each.value.group].group_id
        }
      }
      role_arn = each.value.role
    }
  }

  # Its trust lets account access manager hand it to anyone, so only the account's owner may ask
  lifecycle {
    precondition {
      condition     = each.value.asked_by == null || local.accounts[each.value.account].owner == each.value.asked_by
      error_message = "${coalesce(each.value.asked_by, "-")} asks for ${each.value.role}, in ${local.accounts[each.value.account].owner}'s account."
    }
  }
}
