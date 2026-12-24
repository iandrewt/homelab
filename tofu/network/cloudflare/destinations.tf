data "netbox_sites" "all" {}

data "netbox_locations" "all" {
  limit = 10000
}

data "netbox_prefixes" "all" {
  limit = 10000
}

data "netbox_ip_addresses" "all" {
  limit = 10000
}

data "netbox_services" "all" {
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
  site_slugs     = { for s in data.netbox_sites.all.sites : s.id => s.slug }
  location_sites = { for l in data.netbox_locations.all.locations : l.id => l.site_id }
  role_slugs     = { for r in data.netbox_ipam_roles.all.ipam_roles : r.id => r.slug }
  tag_slugs      = { for t in data.netbox_tags.all.tags : t.id => t.slug }
  tenant_slugs   = { for t in data.netbox_tenants.all.tenants : t.id => t.slug }

  prefixes = [
    for p in data.netbox_prefixes.all.prefixes : {
      prefix    = p.prefix
      container = p.status == "container"
      v6        = strcontains(p.prefix, ":")
      length    = tonumber(split("/", p.prefix)[1])
      site      = try(local.site_slugs[coalesce(p.site_id, try(local.location_sites[p.location_id], null))], null)
      role      = try(local.role_slugs[p.role_id], null)
      audience  = { for f in ["audience", "audience_tags", "audience_sites"] : f => try(jsondecode(p.custom_fields[f]), []) }
    }
    if contains(["active", "container"], p.status)
  ]

  addresses = {
    for a in data.netbox_ip_addresses.all.ip_addresses : a.id => {
      ip   = split("/", a.ip_address)[0]
      v6   = strcontains(a.ip_address, ":")
      name = a.dns_name
      team = try(local.tenant_slugs[a.tenant_id], "platform")
    }
    if contains(["active", "dhcp", "slaac"], a.status) && try(length(a.dns_name), 0) > 0
  }

  # What's granted is a name, so every address it resolves to, though its Service may be on one alone
  offered = flatten([
    for s in data.netbox_services.all.services : [
      for name in distinct([for id in s.ip_address_ids : local.addresses[id].name if contains(keys(local.addresses), tostring(id))]) : [
        for a in values(local.addresses) : {
          name     = name
          team     = a.team
          ip       = a.ip
          v6       = a.v6
          protocol = s.protocol
          ports    = s.ports
          own      = { for f in ["audience", "audience_tags", "audience_sites"] : f => try(jsondecode(s.custom_fields[f]), []) }
          within   = [for p in local.prefixes : p if p.v6 == a.v6 && try(cidrcontains(p.prefix, a.ip), false)]
        }
        if a.name == name
      ]
    ]
  ])

  # A Service's own audience, else that of the most specific prefix stating one, as the firewalls have it
  stated = [
    for o in local.offered : merge(o, {
      audience = length(o.own.audience) + length(o.own.audience_tags) > 0 ? o.own : one([
        for p in o.within : p.audience
        if p.length == max([
          for q in o.within : q.length if length(q.audience.audience) + length(q.audience.audience_tags) > 0
        ]...)
      ])
    })
    if length(o.own.audience) + length(o.own.audience_tags) > 0 || anytrue([
      for p in o.within : length(p.audience.audience) + length(p.audience.audience_tags) > 0
    ])
  ]

  destinations = [
    for s in local.stated : {
      name     = s.name
      team     = s.team
      ip       = s.ip
      protocol = s.protocol
      ports    = s.ports
      # An audience kept to some sites isn't everyone's, since someone away is at none
      shared = contains([for id in s.audience.audience : local.role_slugs[id]], "people") && length(s.audience.audience_sites) == 0
    }
    if contains([for id in s.audience.audience_tags : local.tag_slugs[id]], "connector")
    && anytrue([for r in local.routes : cidrcontains(r.prefix, s.ip) if strcontains(r.prefix, ":") == s.v6])
  ]

  shared = { for d in local.destinations : d.name => d... if d.shared }
  # The rest is a team's to administer
  admin = { for d in local.destinations : d.name => d... if !d.shared }

  # Each site's outermost blocks, and the global ones, which every site serves
  blocks = [for p in local.prefixes : p if p.container && (p.site != null || p.role == "global")]
  # Through a site's own tunnel, else any other's and on over the SD-WAN, which carries only IPv4
  routes = {
    for p in local.blocks : p.prefix => {
      prefix = p.prefix
      name   = coalesce(p.site, "global")
      tunnel = contains(local.sites, coalesce(p.site, "global")) ? p.site : sort(local.sites)[0]
    }
    if !anytrue([for q in local.blocks : q.length < p.length && cidrcontains(q.prefix, p.prefix) if q.v6 == p.v6])
    && (p.site == null || contains(local.sites, coalesce(p.site, "global")) || !p.v6)
  }
}
