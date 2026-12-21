terraform {
  required_version = "~> 1.13"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.16"
    }
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.66"
    }
  }

  backend "s3" {
    bucket       = "tofu-state-877127520873-ap-southeast-2-an"
    region       = "ap-southeast-2"
    profile      = "homelab-state-security"
    key          = "security/azure/entra-logs/terraform.tfstate"
    use_lockfile = true
  }

  encryption {
    key_provider "aws_kms" "state" {
      kms_key_id         = "arn:aws:kms:ap-southeast-2:877127520873:alias/tofu-state"
      key_spec           = "AES_256"
      region             = "ap-southeast-2"
      profile            = "homelab-state-security"
      encryption_context = { state = "security/azure/entra-logs/terraform.tfstate" }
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

# The Management subscription, under an admin's az login: CAF's home for what watches the tenant
provider "azurerm" {
  subscription_id                 = "dd6b17aa-aa4e-4d06-82c5-cba9aca26944"
  resource_provider_registrations = "none"

  features {}
}

# The organisation's mailbox, which the tripwires mail too, read rather than written down
provider "aws" {
  region  = "ap-southeast-2"
  profile = "homelab-management-plan"
}
