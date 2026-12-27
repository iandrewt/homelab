# Where hosts and cells take Platform's images from, at a name every image carries: from our own networks alone.
# Whoever serves them can withhold one but never forge it, since each host checks the release key's signature

data "aws_region" "current" {}

data "aws_route53_zone" "titmuss_au" {
  name = "titmuss.au"
}

module "accounts" {
  source = "../../../modules/accounts"

  providers = { aws = aws.management }
}

data "netbox_rirs" "all" {}

data "netbox_aggregates" "all" {}

data "netbox_sites" "all" {}

data "netbox_prefixes" "site" {
  for_each = { for s in data.netbox_sites.all.sites : s.slug => s.id }
  filters  = [{ name = "site_id", value = tostring(each.value) }]
}

locals {
  public_rirs = [for r in data.netbox_rirs.all.rirs : r.id if !r.is_private]
  # Every site's public addresses: the aggregates of a public RIR holding a prefix scoped to it
  sources = [
    for a in data.netbox_aggregates.all.aggregates : a
    if contains(local.public_rirs, a.rir_id) && anytrue(flatten([
      for d in values(data.netbox_prefixes.site) : [for p in d.prefixes : p.family == a.family && cidrcontains(a.prefix, p.prefix)]
    ]))
  ]
}

resource "aws_wafv2_ip_set" "sites" {
  for_each = { IPV4 = 4, IPV6 = 6 }
  # CloudFront's, wherever the rest is
  region = "us-east-1"

  name               = "images-sites-${lower(each.key)}"
  scope              = "CLOUDFRONT"
  ip_address_version = each.key
  addresses          = sort([for a in local.sources : a.prefix if a.family == each.value])
}

module "site" {
  source = "../../../modules/cloudfront-site"

  name        = "images"
  description = "Platform's images"
  domain      = "images.titmuss.au"
  zone_id     = data.aws_route53_zone.titmuss_au.zone_id
  # platform/aws/images's
  bucket_domain_name = "images-${module.accounts.ids["artifact-distribution"]}-${data.aws_region.current.region}-an.s3.${data.aws_region.current.region}.amazonaws.com"
  ip_sets            = { for family, set in aws_wafv2_ip_set.sites : "sites-${lower(family)}" => set.arn }
  # A version's files never change, but a channel's sums do, at every release and promotion
  uncached_paths = ["*/SHA256SUMS*"]
}
