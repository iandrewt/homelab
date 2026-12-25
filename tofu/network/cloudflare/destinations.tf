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

# The netbox provider doesn't read its DNS plugin
data "restful_resource" "records" {
  id = "/api/plugins/netbox-dns/records/"
  query = {
    type   = ["A", "AAAA", "CNAME"]
    status = ["active"]
    fields = ["fqdn,type,value"]
    limit  = ["1000"]
  }

  lifecycle {
    postcondition {
      condition     = self.output.next == null
      error_message = "NetBox has more records than one page holds, so some names would be missed."
    }
  }
}

locals {
  role_slugs   = { for r in data.netbox_ipam_roles.all.ipam_roles : r.id => r.slug }
  tag_slugs    = { for t in data.netbox_tags.all.tags : t.id => t.slug }
  tenant_slugs = { for t in data.netbox_tenants.all.tenants : t.id => t.slug }

  audience_fields = ["audience", "audience_tags", "audience_sites"]

  prefixes = [
    for p in data.netbox_prefixes.all.prefixes : {
      prefix   = p.prefix
      v6       = strcontains(p.prefix, ":")
      length   = tonumber(split("/", p.prefix)[1])
      audience = { for f in local.audience_fields : f => try(jsondecode(p.custom_fields[f]), []) }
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

  offered = flatten([
    for s in data.netbox_services.all.services : [
      for a in [for id in s.ip_address_ids : local.addresses[id] if contains(keys(local.addresses), tostring(id))] : {
        name     = a.name
        ip       = a.ip
        team     = a.team
        protocol = s.protocol
        ports    = s.ports
        own      = { for f in local.audience_fields : f => try(jsondecode(s.custom_fields[f]), []) }
        within   = [for p in local.prefixes : p if p.v6 == a.v6 && try(cidrcontains(p.prefix, a.ip), false)]
      }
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
      ip       = s.ip
      protocol = s.protocol
      ports    = s.ports
      # Anyone's if it's for people everywhere, since someone away is at no site; else its team's to administer
      policy = (
        contains([for id in s.audience.audience : local.role_slugs[id]], "people") && length(s.audience.audience_sites) == 0
        ? "people" : s.team
      )
    }
    if contains([for id in s.audience.audience_tags : local.tag_slugs[id]], "connector")
  ]

  records = [
    for r in data.restful_resource.records.output.results :
    { name = trimsuffix(r.fqdn, "."), alias = r.type == "CNAME", value = trimsuffix(r.value, ".") }
  ]
  names_at = { for r in local.records : r.value => r.name... if !r.alias }
  aliases  = { for r in local.records : r.value => r.name... if r.alias }

  # Cloudflare matches the name that was asked for, so an alias is listed beside what it leads to: an entrypoint's
  # CNAME to an endpoint, and the endpoint's to a machine
  names = {
    for ip in distinct(local.destinations[*].ip) : ip => distinct(flatten([
      for name in lookup(local.names_at, ip, []) : [
        name,
        [for alias in lookup(local.aliases, name, []) : [alias, lookup(local.aliases, alias, [])]],
      ]
    ]))
  }

  applications = {
    for key, ds in { for d in local.destinations : "${d.name}/${d.policy}" => d... } : key => {
      name   = ds[0].name
      policy = ds[0].policy
      serves = distinct(flatten([
        for d in ds : [for name in local.names[d.ip] : [for port in d.ports : { hostname = name, port = port, protocol = d.protocol }]]
      ]))
    }
  }

  # What runs the place is under these, whichever tunnel leads there
  platform_zones = ["infra.titmuss.zone", "sys.titmuss.zone"]
  hub            = sort(local.sites)[0]

  # Each a suffix, so only a name outside them needs one of its own
  routes = merge(
    { for zone in local.platform_zones : zone => local.hub },
    { for site in local.sites : "${site}.infra.titmuss.zone" => site if site != local.hub },
    {
      for name in distinct(flatten([for a in local.applications : a.serves[*].hostname])) : name => local.hub
      if !anytrue([for zone in local.platform_zones : endswith(name, ".${zone}")])
    },
  )
}
