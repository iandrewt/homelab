# A site's VMs of one role, as NetBox records them: where each runs, its size and its VNet
terraform {
  required_providers {
    netbox = {
      source  = "e-breuninger/netbox"
      version = "~> 6.0"
    }
  }
}

variable "site_slug" {
  type = string
}

variable "role" {
  description = "Device role, by its slug."
  type        = string
}

module "netbox" {
  source = "../netbox-site"

  site_slug = var.site_slug
}

data "netbox_virtual_machines" "this" {
  filters = [
    { name = "site", value = var.site_slug },
    { name = "role", value = var.role },
  ]
}

data "netbox_clusters" "all" {}

data "netbox_devices" "site" {
  filters = [{ name = "site", value = var.site_slug }]
}

data "netbox_virtual_machine_interfaces" "vm" {
  for_each = { for vm in data.netbox_virtual_machines.this.virtual_machines : vm.name => vm.id }

  filters = [{ name = "virtual_machine_id", value = tostring(each.value) }]
}

locals {
  clusters = { for c in data.netbox_clusters.all.clusters : c.id => c.name }
  hosts    = { for d in data.netbox_devices.site.devices : d.id => d.name }
  vnets    = { for v in module.netbox.vlans : v.id => v.vnet }
}

output "vms" {
  description = "By name: its Proxmox cell (`proxmox`) and host, cores, memory, disk, and its one interface on a VLAN's VNet."
  value = {
    for vm in data.netbox_virtual_machines.this.virtual_machines : vm.name => {
      proxmox   = local.clusters[vm.cluster_id]
      host      = local.hosts[vm.device_id]
      cores     = vm.vcpus
      memory_mb = vm.memory_mb
      disk_gb   = ceil(vm.disk_size_mb / 1024)
      vnet      = local.vnets[one(compact(data.netbox_virtual_machine_interfaces.vm[vm.name].virtual_machine_interfaces[*].untagged_vlan_id))]
    }
  }
}
