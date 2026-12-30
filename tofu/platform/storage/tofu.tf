terraform {
  required_version = "~> 1.13"

  required_providers {
    truenas = {
      source  = "truenas/truenas"
      version = "~> 1.12"
    }
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.66"
    }
    onepassword = {
      source  = "1Password/onepassword"
      version = "~> 3.3"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }

  # A workspace per NAS
  backend "s3" {
    bucket               = "tofu-state-877127520873-ap-southeast-2-an"
    region               = "ap-southeast-2"
    profile              = "homelab-state-platform"
    workspace_key_prefix = "platform/storage"
    key                  = "terraform.tfstate"
    use_lockfile         = true
  }

  encryption {
    key_provider "aws_kms" "state" {
      kms_key_id         = "arn:aws:kms:ap-southeast-2:877127520873:alias/tofu-state"
      key_spec           = "AES_256"
      region             = "ap-southeast-2"
      profile            = "homelab-state-platform"
      encryption_context = { state = "platform/storage/${terraform.workspace}/terraform.tfstate" }
    }

    method "aes_gcm" "state" {
      keys = key_provider.aws_kms.state
    }

    state {
      method   = method.aes_gcm.state
      enforced = true
    }

    plan {
      method   = method.aes_gcm.state
      enforced = true
    }
  }
}

locals {
  team = "platform"
  nas  = yamldecode(file("${path.module}/nas/${terraform.workspace}.yaml"))

  # By cluster, its namespaces
  namespaces = {
    for cluster in keys(local.nas.s3.databases) :
    cluster => yamldecode(file("${path.module}/../kubernetes/clusters/${cluster}.yaml")).namespaces
  }
}

module "tenancy" {
  source = "../../modules/tenancy"
}

provider "onepassword" {}

data "onepassword_vault" "team" {
  name = module.tenancy.teams[local.team].title
}

ephemeral "onepassword_item" "truenas" {
  vault = data.onepassword_vault.team.uuid
  title = "TrueNAS API Token - ${terraform.workspace}"
}

provider "truenas" {
  endpoint = local.nas.endpoint
  username = ephemeral.onepassword_item.truenas.username
  api_key  = ephemeral.onepassword_item.truenas.credential
}

# A key is vended to the team whose database it's for, by the role that writes only that team's
provider "aws" {
  alias    = "writer"
  for_each = toset(flatten([for namespaces in values(local.namespaces) : [for n in values(namespaces) : n.team]]))

  region  = "ap-southeast-2"
  profile = "homelab-kubernetes-secrets-writer-${each.key}"

  default_tags {
    tags = { managed-by = "opentofu", layer = "platform/storage" }
  }
}
