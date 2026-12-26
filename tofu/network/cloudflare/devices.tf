data "cloudflare_zero_trust_organization" "this" {
  account_id = local.account
}

# Every device's, wherever it is, until a site's beacon says it's on one of our networks
resource "cloudflare_zero_trust_device_default_profile" "away" {
  account_id = local.account

  service_mode_v2 = { mode = "warp" }
  tunnel_protocol = "masque"
  # The client adds the addresses Cloudflare answers our names with
  include = [{ host = data.cloudflare_zero_trust_organization.this.auth_domain, description = "Signing in" }]
}

# Resolved by whatever network the device is on, as WARP has them by default. None of ours: a name is matched only if
# Cloudflare answers for it
resource "cloudflare_zero_trust_device_default_profile_local_domain_fallback" "away" {
  account_id = local.account

  domains = [
    for suffix in [
      "corp", "domain", "home", "home.arpa", "host", "internal", "intranet", "invalid", "lan", "local", "localdomain",
      "localhost", "private", "test",
    ] : { suffix = suffix }
  ]

  # The provider fails a profile whose fallback domains change while it's updating it
  depends_on = [cloudflare_zero_trust_device_default_profile.away]
}
