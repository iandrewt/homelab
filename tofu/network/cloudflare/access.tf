data "cloudflare_zero_trust_access_identity_providers" "this" {
  account_id = local.account
}

locals {
  entra = one([for p in data.cloudflare_zero_trust_access_identity_providers.this.result : p.id if p.type == "azureAD"])
}

module "groups" {
  source = "../../modules/entra-groups"

  names = toset([for ds in local.admin : module.tenancy.teams[ds[0].team].title])
}

resource "cloudflare_zero_trust_access_application" "admin" {
  for_each = local.admin

  account_id       = local.account
  type             = "self_hosted"
  name             = each.key
  session_duration = "8h"
  # kubectl and ssh can't follow a redirect to sign in
  allow_authenticate_via_warp = true
  app_launcher_visible        = false

  destinations = [for d in each.value : { type = "private", cidr = d.prefix }]

  policies = [{
    name       = module.tenancy.teams[one(distinct(each.value[*].team))].title
    decision   = "allow"
    precedence = 1
    include = [{
      azure_ad = {
        id                   = module.groups.object_ids[module.tenancy.teams[each.value[0].team].title]
        identity_provider_id = local.entra
      }
    }]
  }]
}

locals {
  # Cloudflare numbers enrolled devices from the last two
  private = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7", "100.64.0.0/10", "2606:4700:cf1:1000::/64"]

  # In order. A block ends evaluation before Access is asked, so what Access decides is let through to it
  gateway_policies = {
    "Access applications" = { action = "allow", traffic = "access.private_app" }
    "Open to everyone" = {
      action  = "allow"
      traffic = "net.dst.ip in {${join(" ", sort(keys(local.shared)))}}"
    }
    "Everything else private" = {
      action  = "block"
      traffic = "net.dst.ip in {${join(" ", concat(local.private, sort(keys(local.destinations))))}}"
    }
  }
  gateway_order = ["Access applications", "Open to everyone", "Everything else private"]
}

resource "cloudflare_zero_trust_gateway_policy" "this" {
  for_each = local.gateway_policies

  account_id = local.account
  name       = each.key
  action     = each.value.action
  traffic    = each.value.traffic
  filters    = ["l4"]
  enabled    = true
  precedence = 1000 * (1 + index(local.gateway_order, each.key))
}
