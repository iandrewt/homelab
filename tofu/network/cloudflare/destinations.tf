data "netbox_site" "connector" {
  for_each = local.sites

  slug = each.key
}

data "netbox_prefixes" "all" {
  limit = 10000
}

data "netbox_locations" "all" {
  limit = 10000
}

data "netbox_vlans" "all" {
  limit = 10000
}

data "netbox_ipam_roles" "all" {
  limit = 10000
}

data "netbox_tenants" "all" {
  limit = 10000
}

data "netbox_tags" "all" {}

locals {
  site_slugs     = { for slug, s in data.netbox_site.connector : s.id => slug }
  location_sites = { for l in data.netbox_locations.all.locations : l.id => l.site_id }
  vlan_names     = { for v in data.netbox_vlans.all.vlans : v.id => v.name }
  role_names     = { for r in data.netbox_ipam_roles.all.ipam_roles : r.id => r.name }
  role_slugs     = { for r in data.netbox_ipam_roles.all.ipam_roles : r.id => r.slug }
  tag_slugs      = { for t in data.netbox_tags.all.tags : t.id => t.slug }
  tenant_slugs   = { for t in data.netbox_tenants.all.tenants : t.id => t.slug }

  # Every prefix whose audience names the connector, at any site or none (0)
  admitting = [
    for p in data.netbox_prefixes.all.prefixes : {
      prefix = p.prefix
      name   = try(local.vlan_names[p.vlan_id], local.role_names[p.role_id])
      team   = try(local.tenant_slugs[p.tenant_id], "platform")
      zones  = [for id in try(jsondecode(p.custom_fields.audience), []) : local.role_slugs[id]]
      sites  = try(jsondecode(p.custom_fields.audience_sites), [])
      site   = coalesce(p.site_id, try(local.location_sites[p.location_id], null), 0)
    }
    if contains(["active", "container"], p.status)
    && contains([for id in try(jsondecode(p.custom_fields.audience_tags), []) : local.tag_slugs[id]], "connector")
  ]

  # Through its own site's tunnel, else any other's and on over the SD-WAN, which carries only IPv4
  destinations = {
    for p in local.admitting : p.prefix => merge(p, {
      tunnel = lookup(local.site_slugs, p.site, sort(local.sites)[0])
    })
    if p.site == 0 || contains(keys(local.site_slugs), tostring(p.site)) || !strcontains(p.prefix, ":")
  }

  # What any person may reach. An audience kept to some sites isn't, since someone away is at none
  shared = {
    for prefix, d in local.destinations : prefix => d if contains(d.zones, "people") && length(d.sites) == 0
  }
  # The rest is a team's to administer
  admin = {
    for prefix, d in local.destinations : d.name => d... if !contains(keys(local.shared), prefix)
  }
}
