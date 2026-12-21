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
    onepassword = {
      source  = "1Password/onepassword"
      version = "~> 3.3"
    }
  }

  backend "s3" {
    bucket       = "tofu-state-877127520873-ap-southeast-2-an"
    region       = "ap-southeast-2"
    profile      = "homelab-state-security"
    key          = "security/aws/tripwires/terraform.tfstate"
    use_lockfile = true
  }

  encryption {
    key_provider "aws_kms" "state" {
      kms_key_id         = "arn:aws:kms:ap-southeast-2:877127520873:alias/tofu-state"
      key_spec           = "AES_256"
      region             = "ap-southeast-2"
      profile            = "homelab-state-security"
      encryption_context = { state = "security/aws/tripwires/terraform.tfstate" }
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

# Security Tooling, as bootstrap, where the trail lands: an activated run there holds it too, so
# the tripwires are the Tripwires SCP's, which leaves them to a person
provider "aws" {
  region  = "ap-southeast-2"
  profile = "homelab-security-tooling-apply"

  default_tags {
    tags = { managed-by = "opentofu", layer = "security/aws/tripwires" }
  }
}

# Management, as its own administrator, for the SCP and who's who
provider "aws" {
  alias   = "management"
  region  = "ap-southeast-2"
  profile = "homelab-management"

  default_tags {
    tags = { managed-by = "opentofu", layer = "security/aws/tripwires" }
  }
}

provider "onepassword" {}
