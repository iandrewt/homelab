# NetBox is the record of each
module "authorities" {
  source = "../../modules/netbox-vms"

  site_slug = local.site
  role      = "certificate-authority"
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
  for_each = toset([for r in module.authorities.vms : r.proxmox])
  provider = proxmox.cluster[each.key]

  pool_id = "${local.team}/pki"
  comment = "The private CA."
}

module "authority" {
  source   = "../../modules/linux-vm"
  for_each = module.authorities.vms
  providers = {
    proxmox = proxmox.cluster[each.value.proxmox]
  }

  node_name   = each.value.host
  pool_id     = proxmox_virtual_environment_pool.this[each.value.proxmox].pool_id
  hostname    = each.key
  description = "Private CA."

  image_file_id = local.images["ymir-amd64-vm"]
  # ymir enrolls its own Secure Boot keys
  pre_enrolled_keys = false

  disk_datastore_id = local.grants[each.value.proxmox]["disk storage"]

  cpu_cores    = each.value.cores
  memory_mb    = each.value.memory_mb
  disk_size_gb = each.value.disk_gb

  # Its key is in its vTPM: a backup would be another copy of it, and losing it takes a ceremony
  enable_backup = false
  protection    = true

  vnet = each.value.vnet

  ssh_public_keys = [data.onepassword_item.ssh_key.public_key]
}

output "authorities" {
  value = { for name, r in module.authority : name => { vm_id = r.vm_id, mac = r.mac_address } }
}
