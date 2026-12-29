# What Platform's components read, at `/<cluster>/platform/<name>`: this layer writes each one, so none is in state

provider "aws" {
  alias   = "secrets"
  region  = "ap-southeast-2"
  profile = "homelab-kubernetes-secrets-writer-platform"

  default_tags {
    tags = { managed-by = "opentofu", layer = "platform/kubernetes" }
  }
}

locals {
  # Beside its API's own name, under the cluster's
  apps_zone = replace(local.api.ipv6.dns_name, "/^[^.]+/", "apps")

  # Raised as network/update-keys rolls it. external-dns's Secret is named by it, so it starts again
  # with the new one
  dns_update_key_version = 1
}

# network/update-keys's, which the resolvers play reads from here too
ephemeral "onepassword_item" "dns_update_key" {
  vault = data.onepassword_vault.team.uuid
  title = "DNS Update Key - ${local.apps_zone}"
}

resource "aws_ssm_parameter" "dns_update_key" {
  provider = aws.secrets

  name             = "/${local.name}/platform/dns-update-key"
  description      = "Writes ${local.apps_zone}"
  type             = "SecureString"
  key_id           = "alias/cluster-secrets"
  value_wo         = ephemeral.onepassword_item.dns_update_key.password
  value_wo_version = local.dns_update_key_version
}

# admin/access's, a token per cell
ephemeral "onepassword_item" "proxmox_csi" {
  for_each = local.volume_cells

  vault = data.onepassword_vault.team.uuid
  title = "Proxmox API Token - ${each.key} tenant-${local.team}-${local.name}-csi"
}

locals {
  volume_cells = { for pve, cell in local.proxmox : pve => cell if can(local.cluster.proxmox_integrations.csi) }

  # Raised as admin/access rolls a token, or what's below changes. The component's Secret is named
  # by it, so the driver starts again with the new one
  proxmox_csi_version = 1
}

resource "aws_ssm_parameter" "proxmox_csi" {
  provider = aws.secrets
  count    = length(local.volume_cells) > 0 ? 1 : 0

  name        = "/${local.name}/platform/proxmox-csi"
  description = "Makes and attaches the cluster's volumes"
  type        = "SecureString"
  key_id      = "alias/cluster-secrets"
  value_wo = yamlencode({
    # The VM that owns the volumes, never made, so rebuilding a node leaves them. The driver's
    # documentation spells this controllerVMID, which it ignores
    features = { controllerVmID = 9000 + local.cluster.number }
    clusters = [
      for pve, cell in local.volume_cells : {
        url          = "${trimsuffix(cell.endpoint, "/")}/api2/json"
        ca_file      = "/etc/private-ca/roots.pem"
        token_id     = split("=", ephemeral.onepassword_item.proxmox_csi[pve].password)[0]
        token_secret = split("=", ephemeral.onepassword_item.proxmox_csi[pve].password)[1]
        region       = pve
      }
    ]
  })
  value_wo_version = local.proxmox_csi_version
}
