# What NetBox runs on that Git can't hold: kubernetes/teams/network/netbox is the rest

locals {
  clusters = {
    for f in fileset("${path.module}/../../platform/kubernetes/clusters", "*.yaml") :
    trimsuffix(f, ".yaml") => yamldecode(file("${path.module}/../../platform/kubernetes/clusters/${f}"))
  }
  name    = one([for name, c in local.clusters : name if can(c.namespaces.netbox)])
  cluster = local.clusters[local.name]

  # Raised to make every secret again. A new pepper needs every token issued again
  secrets_version = 1
}

ephemeral "random_password" "this" {
  for_each = toset(["secret_key", "pepper", "admin", "queue", "cache"])

  length  = 64
  special = false
}

resource "aws_ssm_parameter" "secrets" {
  name        = "/${local.name}/network/netbox"
  description = "NetBox's own secrets"
  type        = "SecureString"
  key_id      = "alias/cluster-secrets"
  value_wo = jsonencode({
    secret_key = ephemeral.random_password.this["secret_key"].result
    api_token_peppers = jsonencode({
      # netbox-docker's published default, which every token from before the move is hashed with. New ones take
      # the highest: out once each has been issued again
      1 = "Qy+F=OTeGskWQ(wTMgjc+NPPlz6YwFXY=KHIIg=wpYXT&e(6u8"
      2 = ephemeral.random_password.this["pepper"].result
    })
    admin_password = ephemeral.random_password.this["admin"].result
    queue_password = ephemeral.random_password.this["queue"].result
    cache_password = ephemeral.random_password.this["cache"].result
  })
  value_wo_version = local.secrets_version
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

# None of it is secret, but it's the cluster's way to read what a layer knows
resource "aws_ssm_parameter" "sign_in" {
  name        = "/${local.name}/network/netbox-sign-in"
  description = "Who signs in to NetBox, and as what"
  type        = "SecureString"
  key_id      = "alias/cluster-secrets"
  value = yamlencode({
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
