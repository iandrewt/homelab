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
    profile      = "homelab-state-security"
    key          = "security/aws/approvals/terraform.tfstate"
    use_lockfile = true
  }

  encryption {
    key_provider "aws_kms" "state" {
      kms_key_id         = "arn:aws:kms:ap-southeast-2:877127520873:alias/tofu-state"
      key_spec           = "AES_256"
      region             = "ap-southeast-2"
      profile            = "homelab-state-security"
      encryption_context = { state = "security/aws/approvals/terraform.tfstate" }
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

# Approvals, as bootstrap: the Approvals SCP leaves its code, page, distribution and signing to a person
provider "aws" {
  region  = "ap-southeast-2"
  profile = terraform.applying ? "homelab-approvals-apply" : "homelab-approvals-plan"

  default_tags {
    tags = { managed-by = "opentofu", layer = "security/aws/approvals" }
  }
}

# Management, for the accounts and the mailbox
provider "aws" {
  alias   = "management"
  region  = "ap-southeast-2"
  profile = "homelab-management-plan"
}
