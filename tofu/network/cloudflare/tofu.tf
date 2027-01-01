terraform {
  required_version = "~> 1.13"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    dns = {
      source  = "hashicorp/dns"
      version = "~> 3.4"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.30"
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 3.10"
    }
    onepassword = {
      source  = "1Password/onepassword"
      version = "~> 3.3"
    }
    netbox = {
      source  = "e-breuninger/netbox"
      version = "~> 6.0"
    }
    restful = {
      source  = "magodo/restful"
      version = "~> 0.26"
    }
  }

  backend "s3" {
    bucket       = "tofu-state-877127520873-ap-southeast-2-an"
    region       = "ap-southeast-2"
    profile      = "homelab-state-network"
    key          = "network/cloudflare/terraform.tfstate"
    use_lockfile = true
  }

  encryption {
    key_provider "aws_kms" "state" {
      kms_key_id         = "arn:aws:kms:ap-southeast-2:877127520873:alias/tofu-state"
      key_spec           = "AES_256"
      region             = "ap-southeast-2"
      profile            = "homelab-state-network"
      encryption_context = { state = "network/cloudflare/terraform.tfstate" }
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

provider "aws" {
  region  = "ap-southeast-2"
  profile = "homelab-kubernetes-secrets-writer-network"

  default_tags {
    tags = { managed-by = "opentofu", layer = "network/cloudflare" }
  }
}

provider "azuread" {}

provider "onepassword" {}

data "onepassword_vault" "network" {
  name = module.tenancy.teams["network"].title
}

ephemeral "onepassword_item" "netbox" {
  vault = data.onepassword_vault.network.uuid
  title = "NetBox API Token - Tofu"
}

provider "netbox" {
  server_url = ephemeral.onepassword_item.netbox.hostname
  api_token  = ephemeral.onepassword_item.netbox.credential
}

provider "restful" {
  base_url = ephemeral.onepassword_item.netbox.hostname
  header   = { Authorization = "Bearer ${ephemeral.onepassword_item.netbox.credential}" }
}

ephemeral "onepassword_item" "cloudflare" {
  vault = data.onepassword_vault.network.uuid
  title = "Cloudflare API Token - Tofu"
}

provider "cloudflare" {
  api_token = ephemeral.onepassword_item.cloudflare.credential
}
