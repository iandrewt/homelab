data "cloudflare_zero_trust_access_identity_providers" "this" {
  account_id = local.account
}

locals {
  entra = one([for p in data.cloudflare_zero_trust_access_identity_providers.this.result : p.id if p.type == "azureAD"])
}

module "groups" {
  source = "../../modules/entra-groups"

  names = toset([for ds in local.admin : module.tenancy.teams[one(distinct(ds[*].team))].title])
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

  destinations = flatten([
    for d in each.value : [
      for port in d.ports : {
        type        = "private"
        cidr        = "${d.ip}/${strcontains(d.ip, ":") ? 128 : 32}"
        port_range  = tostring(port)
        l4_protocol = d.protocol
      }
    ]
  ])

  policies = [{
    name       = module.tenancy.teams[one(distinct(each.value[*].team))].title
    decision   = "allow"
    precedence = 1
    include = [{
      azure_ad = {
        id                   = module.groups.object_ids[module.tenancy.teams[one(distinct(each.value[*].team))].title]
        identity_provider_id = local.entra
      }
    }]
  }]
}

locals {
  # Cloudflare numbers enrolled devices from the last two
  private = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7", "100.64.0.0/10", "2606:4700:cf1:1000::/64"]

  # What each name serves, as Gateway matches it
  traffic = {
    for kind, names in { shared = local.shared, admin = local.admin } : kind => {
      for name, ds in names : name => join(" or ", [
        for on, ips in { for d in ds : "net.protocol == \"${d.protocol}\" and net.dst.port in {${join(" ", d.ports)}}" => d.ip... } :
        "(${on} and net.dst.ip in {${join(" ", sort(distinct(ips)))}})"
      ])
    }
  }

  gateway_policies = merge(
    # A block ends evaluation before Access is asked, so what Access decides is let through to it. By port too,
    # or an application's other ports might be let through with nobody deciding
    {
      "Access applications" = {
        action     = "allow"
        traffic    = "access.private_app and (${join(" or ", values(local.traffic.admin))})"
        precedence = 1000
      }
    },
    # Precedences have to differ, and to stay as they are when another name comes or goes
    {
      for name, traffic in local.traffic.shared : name => {
        action     = "allow"
        traffic    = traffic
        precedence = 100000 + parseint(substr(sha256(name), 0, 4), 16)
      }
    },
    {
      "Everything else private" = {
        action     = "block"
        traffic    = "net.dst.ip in {${join(" ", concat(local.private, sort([for p in keys(local.routes) : p if strcontains(p, ":")])))}}"
        precedence = 200000
      }
    },
  )
}

resource "cloudflare_zero_trust_gateway_policy" "this" {
  for_each = local.gateway_policies

  account_id = local.account
  name       = each.key
  action     = each.value.action
  traffic    = each.value.traffic
  filters    = ["l4"]
  enabled    = true
  precedence = each.value.precedence
}
