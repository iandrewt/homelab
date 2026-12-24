data "cloudflare_zero_trust_organization" "this" {
  account_id = local.account
}

data "netbox_ip_addresses" "recursor" {
  filters = [{ name = "dns_name", value = "dns.titmuss.zone" }]
}

locals {
  recursor = sort([for a in data.netbox_ip_addresses.recursor.ip_addresses : split("/", a.ip_address)[0]])

  # Resolved by whatever network the device is on, as WARP has them by default
  local_suffixes = [
    "corp", "domain", "home", "home.arpa", "host", "internal", "intranet", "invalid", "lan", "local", "localdomain",
    "localhost", "private", "test",
  ]
}

# Every device's, wherever it is, until a site's beacon says it's on one of our networks
resource "cloudflare_zero_trust_device_default_profile" "away" {
  account_id = local.account

  service_mode_v2 = { mode = "warp" }
  include = concat(
    [for prefix, d in local.destinations : { address = prefix, description = d.name }],
    [{ host = data.cloudflare_zero_trust_organization.this.auth_domain, description = "Signing in" }],
  )
}

resource "cloudflare_zero_trust_device_default_profile_local_domain_fallback" "away" {
  account_id = local.account

  domains = concat(
    [
      for suffix in ["titmuss.zone", "titmuss.house", "in-addr.arpa", "ip6.arpa"] :
      { suffix = suffix, dns_server = local.recursor }
    ],
    [for suffix in local.local_suffixes : { suffix = suffix }],
  )
}
