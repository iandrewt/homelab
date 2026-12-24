data "cloudflare_accounts" "this" {}

locals {
  account = one(data.cloudflare_accounts.this.result).id

  # Where connectors run
  sites = toset([for f in fileset("${path.module}/../connectors/sites", "*.yaml") : trimsuffix(f, ".yaml")])
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "site" {
  for_each = local.sites

  account_id = local.account
  name       = each.key
  config_src = "cloudflare"
}

data "cloudflare_zero_trust_tunnel_cloudflared_token" "site" {
  for_each = local.sites

  account_id = local.account
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.site[each.key].id
}

resource "onepassword_item" "token" {
  for_each = local.sites

  vault    = data.onepassword_vault.network.uuid
  title    = "Cloudflare Tunnel Token - ${each.key}"
  category = "password"
  tags     = ["homelab/managed-by-tofu"]

  password = data.cloudflare_zero_trust_tunnel_cloudflared_token.site[each.key].token
}

resource "cloudflare_zero_trust_tunnel_cloudflared_route" "this" {
  for_each = local.destinations

  account_id = local.account
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.site[each.value.tunnel].id
  network    = each.key
  comment    = each.value.name

  # Gateway allows what no policy matches, so a route before them is open to every device
  depends_on = [
    cloudflare_zero_trust_gateway_policy.this,
    cloudflare_zero_trust_access_application.admin,
    cloudflare_zero_trust_device_settings.this,
  ]
}

# Without the proxy, Gateway's network policies filter nothing
resource "cloudflare_zero_trust_device_settings" "this" {
  account_id = local.account

  gateway_proxy_enabled     = true
  gateway_udp_proxy_enabled = true
  use_zt_virtual_ip         = true
}

resource "cloudflare_zero_trust_connectivity_settings" "this" {
  account_id = local.account

  icmp_proxy_enabled = true
  # One enrolled device never reaches another
  offramp_warp_enabled = false
}
