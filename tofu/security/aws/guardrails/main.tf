# Platform's organisation, which Security only writes the policies of
data "aws_organizations_organization" "this" {}

module "accounts" {
  source = "../../../modules/accounts"
}

module "regions" {
  source = "../../../modules/regions"
}

module "issuers" {
  source = "../../../modules/issuers"
}

module "runbook" {
  source = "../../../modules/runbook"
}

data "aws_organizations_organizational_units" "top" {
  parent_id = local.root_id
}

data "aws_ssoadmin_instances" "this" {}

locals {
  regions = module.regions.names

  organization_id = data.aws_organizations_organization.this.id
  root_id         = data.aws_organizations_organization.this.roots[0].id
  management_id   = data.aws_organizations_organization.this.master_account_id

  account_ids = module.accounts.ids
  ou_ids      = { for ou in data.aws_organizations_organizational_units.top.children : ou.name => ou.id }

  # The lab: looser inside, and reaching nothing of the organisation's outside it
  sandbox = { "ForAllValues:StringNotLike" = { "aws:PrincipalOrgPaths" = "${local.organization_id}/${local.root_id}/${local.ou_ids["Sandbox"]}/*" } }

  # What a person's session names as its issuer, by trusted identity propagation
  people = one(data.aws_ssoadmin_instances.this.arns)
}
