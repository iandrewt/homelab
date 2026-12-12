terraform {
  required_version = "~> 1.13"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.66"
    }
  }

  backend "s3" {
    bucket       = "tofu-state-877127520873-ap-southeast-2-an"
    region       = "ap-southeast-2"
    profile      = "homelab-state-platform"
    key          = "platform/aws/signing/terraform.tfstate"
    use_lockfile = true
  }

  encryption {
    key_provider "aws_kms" "state" {
      kms_key_id         = "arn:aws:kms:ap-southeast-2:877127520873:alias/tofu-state"
      key_spec           = "AES_256"
      region             = "ap-southeast-2"
      profile            = "homelab-state-platform"
      encryption_context = { state = "platform/aws/signing/terraform.tfstate" }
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

provider "aws" {
  alias   = "management"
  region  = "ap-southeast-2"
  profile = terraform.applying ? "homelab-management-apply" : "homelab-management-plan"
}

data "aws_organizations_organization" "this" {
  provider = aws.management
}

data "aws_ssoadmin_instances" "this" {
  provider = aws.management
}

provider "aws" {
  region  = "ap-southeast-2"
  profile = terraform.applying ? "homelab-artifact-signing-apply" : "homelab-artifact-signing-plan"

  default_tags {
    tags = { managed-by = "opentofu", layer = "platform/aws/signing" }
  }

  # A release's activation, which a person writes on images-release
  ignore_tags {
    keys = ["activation-run", "activation-attempt"]
  }
}
