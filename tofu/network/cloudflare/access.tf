data "cloudflare_zero_trust_access_identity_providers" "this" {
  account_id = local.account
}

locals {
  entra = one([for p in data.cloudflare_zero_trust_access_identity_providers.this.result : p.id if p.type == "azureAD"])

  policies = toset(flatten([for a in local.applications : a.policies]))
  teams    = { for p in local.policies : p => module.tenancy.teams[p].title if p != "people" }
}

module "groups" {
  source = "../../modules/entra-groups"

  names = toset(concat(values(local.teams), [local.travellers]))
}

resource "cloudflare_zero_trust_access_policy" "this" {
  for_each = local.policies

  account_id = local.account
  name       = lookup(local.teams, each.key, "People")
  decision   = "allow"
  include = [
    each.key == "people"
    ? { login_method = { id = local.entra }, azure_ad = null }
    : { login_method = null, azure_ad = { id = module.groups.object_ids[local.teams[each.key]], identity_provider_id = local.entra } }
  ]
}

resource "cloudflare_zero_trust_access_application" "this" {
  for_each = local.applications

  account_id = local.account
  type       = "self_hosted"
  name       = each.value.name
  # kubectl and ssh can't follow a redirect to sign in
  allow_authenticate_via_warp = true
  app_launcher_visible        = false

  destinations = [
    for s in each.value.serves : {
      type        = "private"
      hostname    = s.hostname
      port_range  = tostring(s.port)
      l4_protocol = s.protocol
    }
  ]

  policies = [for i, p in each.value.policies : { id = cloudflare_zero_trust_access_policy.this[p].id, precedence = i + 1 }]
}

locals {
  private = concat(
    ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7"],
    # Enrolled devices' own, numbered by Cloudflare
    ["100.64.0.0/10", "2606:4700:cf1:1000::/64"],
    # What it answers for a name it routes
    ["172.64.128.0/20", "2606:4700:cf1:4000::/64"],
    # Our global IPv6, each block no other holds
    sort([
      for p in local.prefixes : p.prefix
      if p.v6 && !anytrue([for q in local.prefixes : q.length < p.length && cidrcontains(q.prefix, p.prefix) if q.v6])
    ]),
  )

  team_ports = distinct(flatten([for a in local.applications : a.serves[*].port if !contains(a.policies, "people")]))

  gateway_policies = {
    # Signing in with WARP takes the organisation's one session length, whatever an application's own says. That's as
    # long as people's files can go, so what's a team's is held to less, by port: Gateway can't match SSH by name
    "Teams' applications" = {
      action     = "allow"
      traffic    = "access.private_app and net.dst.port in {${join(" ", sort(local.team_ports))}}"
      precedence = 500
      session    = "8h0m0s"
    }
    # A block ends evaluation before Access is asked, so what Access decides is let through to it
    "Access applications" = {
      action     = "allow"
      traffic    = "access.private_app"
      precedence = 1000
    }
    # Ours, but anyone's to reach, so a device sending everything this way reaches them too
    "Open to the internet" = {
      action = "allow"
      traffic = "net.dst.ip in {${join(" ", sort([
        for p in local.prefixes : p.prefix
        if p.v6 && contains([for id in p.audience.audience : local.role_slugs[id]], "internet")
      ]))}}"
      precedence = 2000
    }
    "Everything else private" = {
      action     = "block"
      traffic    = "net.dst.ip in {${join(" ", distinct(local.private))}}"
      precedence = 200000
    }
  }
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

  rule_settings = try({ check_session = { enforce = true, duration = each.value.session } }, null)
}
