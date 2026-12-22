# NetBox is the record of each. Hardware is `bootstrap pi`'s
module "resolvers" {
  source = "../../modules/netbox-vms"

  site_slug = local.site
  role      = "dns-resolver"
}

data "onepassword_item" "library" {
  vault = data.onepassword_vault.team.uuid
  title = "Proxmox Image Library - ${local.site}"
}

locals {
  images = {
    for label, field in data.onepassword_item.library.section_map["images"].field_map : label => nonsensitive(field.value)
  }
}

data "onepassword_item" "ssh_key" {
  vault = data.onepassword_vault.team.uuid
  title = "SSH Key - ${module.tenancy.teams[local.team].title}"
}

resource "proxmox_virtual_environment_pool" "this" {
  for_each = toset([for r in module.resolvers.vms : r.proxmox])
  provider = proxmox.cluster[each.key]

  pool_id = "${local.team}/dns"
  comment = "The resolvers."
}

module "resolver" {
  source   = "../../modules/linux-vm"
  for_each = module.resolvers.vms
  providers = {
    proxmox = proxmox.cluster[each.value.proxmox]
  }

  node_name   = each.value.host
  pool_id     = proxmox_virtual_environment_pool.this[each.value.proxmox].pool_id
  hostname    = each.key
  description = "DNS resolver."

  image_file_id = local.images["ymir-amd64-vm"]
  # ymir enrolls its own Secure Boot keys
  pre_enrolled_keys = false

  disk_datastore_id = local.grants[each.value.proxmox]["disk storage"]

  cpu_cores    = each.value.cores
  memory_mb    = each.value.memory_mb
  disk_size_gb = each.value.disk_gb

  vnet = each.value.vnet

  ssh_public_keys = [data.onepassword_item.ssh_key.public_key]
}

output "resolvers" {
  value = { for name, r in module.resolver : name => { vm_id = r.vm_id, mac = r.mac_address } }
}
