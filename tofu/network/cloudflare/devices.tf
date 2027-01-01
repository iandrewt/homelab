data "cloudflare_zero_trust_organization" "this" {
  account_id = local.account
}

locals {
  # The client adds the addresses Cloudflare answers our names with
  include = [{ host = data.cloudflare_zero_trust_organization.this.auth_domain, description = "Signing in" }]

  # So a bare name works away too, where no lease of ours says where to look
  search = [{ suffix = "titmuss.house", description = "Home" }]

  # Resolved by whatever network the device is on, as WARP has them by default
  local_domains = [
    for suffix in [
      "corp", "domain", "home", "home.arpa", "host", "internal", "intranet", "invalid", "lan", "local", "localdomain",
      "localhost", "private", "test",
    ] : { suffix = suffix }
  ]

  # Over IPv4, which reaches it from every site
  recursor = one([for a in local.addresses : a.ip if a.name == "dns.titmuss.zone" && !a.v6])

  travellers = "Cloudflare Travel"

  # What's on the network a device is on, as WARP leaves out by default
  nearby = [
    for range in [
      "10.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24", "192.168.0.0/16", "224.0.0.0/4",
      "240.0.0.0/4", "fc00::/7", "fe80::/10", "ff00::/8",
    ] : { address = range }
  ]

  # What people reach directly at home. A client may follow a CNAME itself, so what an entrypoint leads to is here too.
  # Not a name its team administers as well, since that's through Cloudflare alone
  home_domains = concat(
    ["titmuss.house", "home.titmuss.zone"],
    sort([
      for name in setsubtract(
        flatten([for a in local.applications : a.serves[*].hostname if contains(a.policies, "people")]),
        flatten([for a in local.applications : a.serves[*].hostname if !contains(a.policies, "people")]),
      ) : name
      if !endswith(name, ".titmuss.house")
    ]),
  )
}

# Every device's, wherever it is, unless the beacon says it's on one of our networks
resource "cloudflare_zero_trust_device_default_profile" "away" {
  account_id = local.account

  service_mode_v2     = { mode = "warp" }
  tunnel_protocol     = "masque"
  include             = local.include
  dns_search_suffixes = local.search
}

# None of ours: a name is matched only if Cloudflare answers for it
resource "cloudflare_zero_trust_device_default_profile_local_domain_fallback" "away" {
  account_id = local.account

  domains = local.local_domains

  # The provider fails a profile whose fallback domains change while it's updating it
  depends_on = [cloudflare_zero_trust_device_default_profile.away]
}

# The resolvers serve this certificate on the recursor's address, which only our networks reach
resource "cloudflare_zero_trust_device_managed_networks" "home" {
  account_id = local.account

  name = "Home"
  type = "tls"
  config = {
    tls_sockaddr = "${local.recursor}:443"
    sha256       = "505ad8951a6890d670b6f41d53164d47c0dcc31b93f1f66077b0a2fbb647312b"
  }
}

resource "cloudflare_zero_trust_device_custom_profile" "home" {
  account_id = local.account

  name       = "Home"
  match      = "network == \"${cloudflare_zero_trust_device_managed_networks.home.name}\""
  precedence = 100

  service_mode_v2     = { mode = "warp" }
  tunnel_protocol     = "masque"
  include             = local.include
  dns_search_suffixes = local.search
}

resource "cloudflare_zero_trust_device_custom_profile_local_domain_fallback" "home" {
  account_id = local.account
  policy_id  = cloudflare_zero_trust_device_custom_profile.home.id

  # The recursor by address: a Linux client's own resolver could send some of these back to WARP
  domains = concat(local.local_domains, [for suffix in local.home_domains : { suffix = suffix, dns_server = [local.recursor] }])
}

# Everything goes through Cloudflare for whoever joins the group, since it can't tell which networks to trust. Cloudflare
# learns who's in it as they sign in
resource "cloudflare_zero_trust_device_custom_profile" "travel" {
  account_id = local.account

  name  = "Travel"
  match = "any(identity.groups.id[*] in {\"${module.groups.object_ids[local.travellers]}\"})"
  # After home's
  precedence = 200

  service_mode_v2     = { mode = "warp" }
  tunnel_protocol     = "masque"
  exclude             = local.nearby
  dns_search_suffixes = local.search
}

resource "cloudflare_zero_trust_device_custom_profile_local_domain_fallback" "travel" {
  account_id = local.account
  policy_id  = cloudflare_zero_trust_device_custom_profile.travel.id

  domains = local.local_domains
}

# Every device's lookups go through Gateway, so only the blocked ones are kept. Its connections are to what's ours, or
# a traveller's own
resource "cloudflare_zero_trust_gateway_logging" "this" {
  account_id = local.account

  redact_pii = false
  settings_by_rule_type = {
    dns  = { log_all = false, log_blocks = true }
    http = { log_all = false, log_blocks = true }
    l4   = { log_all = true, log_blocks = false }
  }
}
