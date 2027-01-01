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
    grafana = {
      source  = "grafana/grafana"
      version = "~> 5.3"
    }
    onepassword = {
      source  = "1Password/onepassword"
      version = "~> 3.3"
    }
  }

  backend "s3" {
    bucket       = "tofu-state-877127520873-ap-southeast-2-an"
    region       = "ap-southeast-2"
    profile      = "homelab-state-observability"
    key          = "observability/grafana/terraform.tfstate"
    use_lockfile = true
  }

  encryption {
    key_provider "aws_kms" "state" {
      kms_key_id         = "arn:aws:kms:ap-southeast-2:877127520873:alias/tofu-state"
      key_spec           = "AES_256"
      region             = "ap-southeast-2"
      profile            = "homelab-state-observability"
      encryption_context = { state = "observability/grafana/terraform.tfstate" }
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

data "onepassword_vault" "team" {
  name = module.tenancy.teams["observability"].title
}

ephemeral "onepassword_item" "grafana" {
  vault = data.onepassword_vault.team.uuid
  title = "Grafana Cloud API Token - Tofu"
}

provider "grafana" {
  alias                     = "cloud"
  cloud_access_policy_token = ephemeral.onepassword_item.grafana.credential
}

provider "grafana" {
  url      = data.grafana_cloud_stack.this.url
  auth     = grafana_cloud_stack_service_account_token.tofu.key
  stack_id = data.grafana_cloud_stack.this.id
}

provider "grafana" {
  alias           = "checks"
  sm_url          = grafana_synthetic_monitoring_installation.this.stack_sm_api_url
  sm_access_token = grafana_synthetic_monitoring_installation.this.sm_access_token
}

provider "aws" {
  region  = "ap-southeast-2"
  profile = "homelab-kubernetes-secrets-writer-observability"

  default_tags {
    tags = { managed-by = "opentofu", layer = "observability/grafana" }
  }
}
