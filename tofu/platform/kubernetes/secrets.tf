# What Platform's components read, at `/<cluster>/platform/<name>`: this layer writes each one, so none is in state

provider "aws" {
  alias   = "secrets"
  region  = "ap-southeast-2"
  profile = "homelab-kubernetes-secrets-writer-platform"

  default_tags {
    tags = { managed-by = "opentofu", layer = "platform/kubernetes" }
  }
}

# Holds nothing: components/platform-secrets reads it back, until there's a real one
resource "aws_ssm_parameter" "hello" {
  count    = can(local.cluster.secrets.platform) ? 1 : 0
  provider = aws.secrets

  name             = "/${local.name}/platform/hello"
  description      = "Proves a secret reaches the cluster"
  type             = "SecureString"
  key_id           = "alias/cluster-secrets"
  value_wo         = "hello from ${local.name}"
  value_wo_version = 1
}
