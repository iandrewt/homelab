# Where AWS checks the tokens of an issuer of ours, each kind under a path of its own: `kubernetes/<cluster>`. Nothing
# here is secret, but whoever can change it can be any of its issuers' identities. Whoever holds titmuss.au already could

data "aws_region" "current" {}

data "aws_route53_zone" "titmuss_au" {
  name = "titmuss.au"
}

module "accounts" {
  source = "../../../modules/accounts"

  providers = { aws = aws.management }
}

module "site" {
  source = "../../../modules/cloudfront-site"

  name        = "oidc"
  description = "OIDC issuers"
  domain      = "oidc.titmuss.au"
  zone_id     = data.aws_route53_zone.titmuss_au.zone_id
  # platform/aws/kubernetes's
  bucket_domain_name = "oidc-${module.accounts.ids["kubernetes"]}-${data.aws_region.current.region}-an.s3.${data.aws_region.current.region}.amazonaws.com"
  # AWS trusts an issuer by its certificate's thumbprint, not its CA, if TLS 1.3 is all it speaks
  tls_policy = "TLSv1.2_2025"
}
