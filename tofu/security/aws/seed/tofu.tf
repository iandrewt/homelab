terraform {
  required_version = "~> 1.13"

  required_providers {
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.7"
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
    key          = "security/aws/seed/terraform.tfstate"
    use_lockfile = true
  }

  encryption {
    key_provider "aws_kms" "state" {
      kms_key_id         = "arn:aws:kms:ap-southeast-2:877127520873:alias/tofu-state"
      key_spec           = "AES_256"
      region             = "ap-southeast-2"
      profile            = "homelab-state-security"
      encryption_context = { state = "security/aws/seed/terraform.tfstate" }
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

# The management account itself, as its own administrator: nothing CI holds may change what's here
provider "aws" {
  region  = "ap-southeast-2"
  profile = "homelab-management"

  default_tags {
    tags = { managed-by = "opentofu", layer = "security/aws/seed" }
  }

  # Activate's, on OrgTofuApply, which only it may change
  ignore_tags {
    keys = ["activation-run", "activation-attempt"]
  }
}

data "aws_organizations_organization" "this" {}
