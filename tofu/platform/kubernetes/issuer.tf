# Its service account tokens' issuer: what AWS checks them against, published once the API answers and gone with the cluster

module "issuers" {
  source = "../../modules/issuers"
}

locals {
  issuer = "https://${module.issuers.kubernetes}/${local.name}"
}

# The kubernetes provider reads no raw path
provider "restful" {
  base_url = module.talos.kubernetes.host
  client = {
    root_ca_certificates = [base64decode(module.talos.kubernetes.ca_certificate)]
    certificates = [{
      certificate = base64decode(module.talos.kubernetes.client_certificate)
      key         = base64decode(module.talos.kubernetes.client_key)
    }]
  }
}

data "restful_resource" "jwks" {
  id = "/openid/v1/jwks"

  depends_on = [module.talos]
}

# platform/aws/kubernetes's role
provider "aws" {
  region  = "ap-southeast-2"
  profile = "homelab-kubernetes-cluster-keys"

  # Its role reads no tag policy, and what it writes has no tags
  tag_policy_compliance = "disabled"
}

data "aws_caller_identity" "kubernetes" {}

resource "aws_s3_object" "issuer" {
  for_each = {
    "openid/v1/jwks" = data.restful_resource.jwks.output
    ".well-known/openid-configuration" = {
      issuer                                = local.issuer
      jwks_uri                              = "${local.issuer}/openid/v1/jwks"
      response_types_supported              = ["id_token"]
      subject_types_supported               = ["public"]
      id_token_signing_alg_values_supported = ["RS256"]
    }
  }

  bucket        = "oidc-${data.aws_caller_identity.kubernetes.account_id}-ap-southeast-2-an"
  key           = "kubernetes/${local.name}/${each.key}"
  content       = jsonencode(each.value)
  content_type  = "application/json"
  cache_control = "public, max-age=300"
}
