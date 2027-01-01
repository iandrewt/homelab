# What NetBox runs on that Git can't hold: kubernetes/teams/network/netbox is the rest

locals {
  clusters = {
    for f in fileset("${path.module}/../../platform/kubernetes/clusters", "*.yaml") :
    trimsuffix(f, ".yaml") => yamldecode(file("${path.module}/../../platform/kubernetes/clusters/${f}"))
  }
  name    = one([for name, c in local.clusters : name if can(c.namespaces.netbox)])
  cluster = local.clusters[local.name]

  # Raised to make every secret but the peppers again
  secrets_version = 1

  # Each is made once. A token stays hashed with the highest there was when it was issued, so to replace one: add the
  # next, issue every token again, then take the old one out
  peppers = [2]
}

ephemeral "random_password" "this" {
  for_each = toset(["secret_key", "admin", "queue", "cache"])

  length  = 64
  special = false
}

resource "aws_ssm_parameter" "secrets" {
  name        = "/${local.name}/network/netbox"
  description = "NetBox's own secrets"
  type        = "SecureString"
  key_id      = "alias/cluster-secrets"
  value_wo = jsonencode({
    secret_key     = ephemeral.random_password.this["secret_key"].result
    admin_password = ephemeral.random_password.this["admin"].result
    queue_password = ephemeral.random_password.this["queue"].result
    cache_password = ephemeral.random_password.this["cache"].result
  })
  value_wo_version = local.secrets_version
}

ephemeral "random_password" "pepper" {
  for_each = toset([for n in local.peppers : tostring(n)])

  length  = 64
  special = false
}

resource "aws_ssm_parameter" "pepper" {
  for_each = toset([for n in local.peppers : tostring(n)])

  name             = "/${local.name}/network/netbox-pepper-${each.key}"
  description      = "What NetBox hashes its API tokens with"
  type             = "SecureString"
  key_id           = "alias/cluster-secrets"
  value_wo         = ephemeral.random_password.pepper[each.key].result
  value_wo_version = 1
}

# The only account that may change users and permissions
resource "onepassword_item" "admin" {
  vault    = data.onepassword_vault.network.uuid
  title    = "NetBox Login - admin"
  category = "login"
  url      = "https://netbox.go.titmuss.zone"
  tags     = ["homelab/managed-by-tofu"]

  username            = "admin"
  password_wo         = ephemeral.random_password.this["admin"].result
  password_wo_version = local.secrets_version
}

data "azuread_client_config" "this" {}

# identity/entra/apps'
data "azuread_application" "netbox" {
  display_name = "NetBox"
}

module "groups" {
  source = "../../modules/entra-groups"

  names = values(module.tenancy.teams)[*].title
}

# None of it is secret, so a plan shows what changes
resource "aws_ssm_parameter" "sign_in" {
  name        = "/${local.name}/network/netbox-sign-in"
  description = "Who signs in to NetBox, and as what"
  type        = "String"
  insecure_value = yamlencode({
    SOCIAL_AUTH_ENTRA_OIDC_ENDPOINT = "https://login.microsoftonline.com/${data.azuread_client_config.this.tenant_id}/v2.0"
    SOCIAL_AUTH_ENTRA_KEY           = data.azuread_application.netbox.client_id
    # netbox/schema.yaml's groups: Network edits, and every other team reads
    SOCIAL_AUTH_ENTRA_GROUPS = {
      for name, id in module.groups.object_ids : id => name == module.tenancy.teams["network"].title ? "network" : "readers"
    }
  })
}

# Where NetBox's short name leads, and where a challenge for it does: the cluster's own names, which it writes
resource "dns_cname_record" "netbox" {
  for_each = toset(["netbox", "_acme-challenge.netbox"])

  zone  = "network.int.titmuss.zone."
  name  = each.key
  cname = "${each.key}.netbox.apps.${join(".", reverse(split("-", local.name)))}.sys.titmuss.zone."
  ttl   = 300
}
