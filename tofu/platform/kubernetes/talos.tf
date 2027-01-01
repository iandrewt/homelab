variable "direct" {
  type        = set(string)
  default     = []
  description = "Nodes yet to join, reached at their own addresses: every one, for a new cluster."
}

locals {
  originated = distinct(flatten([for purpose in concat(local.blocks, keys(local.pools)) : values(local.owned[purpose])]))
}

module "talos" {
  source = "../../modules/talos-cluster"

  name               = local.name
  contract           = local.cluster.talos_contract
  kubernetes_version = local.cluster.kubernetes_version
  gateway_api        = local.cluster.gateway_api

  api = {
    # Every control plane originates it from `lo`, so the router spreads clients across them
    endpoint  = "https://${local.api.ipv6.dns_name}:6443"
    addresses = { for f, a in local.api : f => a.address }
  }

  classes = {
    for name, c in local.cluster.classes : name => {
      machine_type = c.machine_type
      lifecycle    = c.lifecycle
      talos        = c.talos
      extensions   = c.extensions
      kernel_args  = try(c.kernel_args, [])
      labels       = try(c.labels, {})
    }
  }
  nodes  = local.nodes
  direct = var.direct

  network = {
    node = { for f in local.family_order : f => local.subnets[local.node_vlan.vnet][f] }
    pods = { for f in local.family_order : f => local.owned["pods-site"][f] }
  }

  bgp = {
    asn          = local.asn.fabric
    workload_asn = local.asn.workload
    cilium_asn   = local.asn.cilium
    # Talos refuses a prefix inside another, which already covers it
    import = [
      for p in local.originated : p if !anytrue([
        for q in local.originated : q != p && strcontains(q, ":") == strcontains(p, ":") && cidrcontains(q, p)
      ])
    ]
  }

  service_account_issuer = local.issuer

  oidc = {
    issuer    = "https://login.microsoftonline.com/${data.azuread_client_config.this.tenant_id}/v2.0"
    client_id = data.azuread_application.this.client_id
    groups    = { for name, group in data.azuread_group.oidc : group.object_id => local.oidc_grants[name] }
  }

  onepassword_vault = data.onepassword_vault.team.uuid
}
