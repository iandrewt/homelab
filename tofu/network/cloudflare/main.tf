data "cloudflare_accounts" "this" {}

locals {
  account = one(data.cloudflare_accounts.this.result).id

  # Where connectors run
  sites = toset([for f in fileset("${path.module}/../connectors/sites", "*.yaml") : trimsuffix(f, ".yaml")])

  # A cluster's own, kubernetes/teams/network/connectors, in front of the apps on its Gateways
  clusters_dir = "${path.module}/../../platform/kubernetes/clusters"
  clusters = toset([
    for f in fileset(local.clusters_dir, "*.yaml") : trimsuffix(f, ".yaml")
    if can(yamldecode(file("${local.clusters_dir}/${f}")).namespaces.connectors)
  ])

  tunnels = merge(
    { for site, t in cloudflare_zero_trust_tunnel_cloudflared.site : site => t.id },
    { for cluster, t in cloudflare_zero_trust_tunnel_cloudflared.cluster : cluster => t.id },
  )
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "site" {
  for_each = local.sites

  account_id = local.account
  name       = title(each.key)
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

resource "cloudflare_zero_trust_tunnel_cloudflared" "cluster" {
  for_each = local.clusters

  account_id = local.account
  name       = each.key
  config_src = "cloudflare"
}

data "cloudflare_zero_trust_tunnel_cloudflared_token" "cluster" {
  for_each = local.clusters

  account_id = local.account
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.cluster[each.key].id
}

resource "aws_ssm_parameter" "token" {
  for_each = local.clusters

  name             = "/${each.key}/network/cloudflare-tunnel"
  description      = "Which tunnel the cluster's connectors serve"
  type             = "SecureString"
  key_id           = "alias/cluster-secrets"
  value_wo         = data.cloudflare_zero_trust_tunnel_cloudflared_token.cluster[each.key].token
  value_wo_version = parseint(substr(nonsensitive(sha256(data.cloudflare_zero_trust_tunnel_cloudflared_token.cluster[each.key].token)), 0, 12), 16)
}

resource "cloudflare_zero_trust_network_hostname_route" "this" {
  for_each = local.routes

  account_id = local.account
  tunnel_id  = local.tunnels[each.value]
  hostname   = each.key

  # Gateway allows what no policy matches, so a route before them is open to every device
  depends_on = [
    cloudflare_zero_trust_gateway_policy.this,
    cloudflare_zero_trust_access_application.this,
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
