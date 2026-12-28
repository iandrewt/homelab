# What Platform's components read, at `/<cluster>/platform/<name>`: this layer writes each one, so none is in state

provider "aws" {
  alias   = "secrets"
  region  = "ap-southeast-2"
  profile = "homelab-kubernetes-secrets-writer-platform"

  default_tags {
    tags = { managed-by = "opentofu", layer = "platform/kubernetes" }
  }
}

locals {
  # Beside its API's own name, under the cluster's
  apps_zone = replace(local.api.ipv6.dns_name, "/^[^.]+/", "apps")
}

# network/update-keys's, which the resolvers play reads from here too
ephemeral "onepassword_item" "dns_update_key" {
  vault = data.onepassword_vault.team.uuid
  title = "DNS Update Key - ${local.apps_zone}"
}

resource "aws_ssm_parameter" "dns_update_key" {
  provider = aws.secrets

  name        = "/${local.name}/platform/dns-update-key"
  description = "Writes ${local.apps_zone}"
  type        = "SecureString"
  key_id      = "alias/cluster-secrets"
  value_wo    = ephemeral.onepassword_item.dns_update_key.password
  # Raised as network/update-keys rolls it
  value_wo_version = 1
}
