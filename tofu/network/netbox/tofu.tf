terraform {
  required_version = "~> 1.13"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 3.10"
    }
    dns = {
      source  = "hashicorp/dns"
      version = "~> 3.4"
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

  backend "s3" {
    bucket       = "tofu-state-877127520873-ap-southeast-2-an"
    region       = "ap-southeast-2"
    profile      = "homelab-state-network"
    key          = "network/netbox/terraform.tfstate"
    use_lockfile = true
  }

  encryption {
    key_provider "aws_kms" "state" {
      kms_key_id         = "arn:aws:kms:ap-southeast-2:877127520873:alias/tofu-state"
      key_spec           = "AES_256"
      region             = "ap-southeast-2"
      profile            = "homelab-state-network"
      encryption_context = { state = "network/netbox/terraform.tfstate" }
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

module "tenancy" {
  source = "../../modules/tenancy"
}

provider "azuread" {}

provider "onepassword" {}

data "onepassword_vault" "network" {
  name = module.tenancy.teams["network"].title
}

provider "aws" {
  region  = "ap-southeast-2"
  profile = "homelab-kubernetes-secrets-writer-network"

  default_tags {
    tags = { managed-by = "opentofu", layer = "network/netbox" }
  }
}

# network/update-keys's, for the team's own zone
ephemeral "onepassword_item" "dns_update_key" {
  vault = data.onepassword_vault.network.uuid
  title = "DNS Update Key - network.int.titmuss.zone"
}

provider "dns" {
  update {
    server        = local.cluster.dns_primary
    transport     = "tcp"
    key_name      = "network.int.titmuss.zone."
    key_algorithm = "hmac-sha256"
    key_secret    = ephemeral.onepassword_item.dns_update_key.password
  }
}
