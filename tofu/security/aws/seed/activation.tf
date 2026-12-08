variable "activate" {
  description = "The tiers to open, each for one attempt of a GitHub Actions run, by its run ID and attempt: release (images-release), whose images.yml run signs once activated. Apply without it to close them."
  type        = map(object({ run = string, attempt = string }))
  default     = {}

  validation {
    condition     = alltrue([for tier, run in var.activate : tier == "release" && can(regex("^[0-9]+$", run.run)) && can(regex("^[1-9][0-9]*$", run.attempt))])
    error_message = "activate takes release, a run's numeric ID and attempt; the org tier's activation is OrgTofuApply's tags."
  }
}

# Where images-release is, as the bootstrap role: it lives in signing's layer, but what it may do is
# the seed's, so no CI role ever changes it
provider "aws" {
  alias   = "artifact_signing"
  region  = "ap-southeast-2"
  profile = "homelab-artifact-signing-apply"

  default_tags {
    tags = { managed-by = "opentofu", layer = "security/aws/seed" }
  }
}

data "aws_kms_alias" "release" {
  provider = aws.artifact_signing

  name = "alias/images"
}

# For one attempt of one run, by trusted identity propagation, so a re-run needs its own; and only
# sessions issued in the next 15 minutes
locals {
  activation = { for tier, run in var.activate : tier => {
    StringEquals = {
      "aws:TransactionContext/IdentityProvider/run_id"      = run.run
      "aws:TransactionContext/IdentityProvider/run_attempt" = run.attempt
    }
    DateLessThan = { "aws:TokenIssueTime" = timeadd(plantimestamp(), "15m") }
  } }
}

resource "aws_iam_role_policy" "activate_release" {
  count    = contains(keys(var.activate), "release") ? 1 : 0
  provider = aws.artifact_signing

  role = "images-release"
  name = "activation"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "kms:Sign"
      Resource  = data.aws_kms_alias.release.target_key_arn
      Condition = local.activation["release"]
    }]
  })
}
