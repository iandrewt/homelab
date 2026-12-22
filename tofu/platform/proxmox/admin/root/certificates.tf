locals {
  acme_directory = try(local.cluster.acme_directory, null)
}

resource "proxmox_acme_account" "this" {
  count = local.acme_directory == null ? 0 : 1

  name      = "default"
  contact   = local.cluster.mailto
  directory = local.acme_directory
}

# Its order alone: each node renews its own daily, once a third of the certificate's life is left
resource "proxmox_acme_certificate" "node" {
  for_each = local.acme_directory == null ? {} : local.cluster.nodes

  node_name = each.key
  account   = proxmox_acme_account.this[0].name

  # The cell's name is a record per node. Only the one ordering listens on port 80, and the CA tries each address
  domains = [
    { domain = regex("^https://([^:/]+)", local.cluster.endpoint)[0] },
    { domain = "${each.key}.${local.cluster.site}.infra.titmuss.zone" },
  ]
}
