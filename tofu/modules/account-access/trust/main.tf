terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
  }
}

# Any member can read its management account, and only management holds account access manager's
# applications, so a team's own provider is enough
data "aws_organizations_organization" "this" {}

output "statement" {
  description = "The trust statement that lets account access manager hand a role to whoever Identity entitles."
  value = {
    Sid       = "AccountAccess"
    Effect    = "Allow"
    Principal = { Service = "account-access.amazonaws.com" }
    Action    = ["sts:AssumeRole", "sts:SetContext", "sts:TagSession"]
    Condition = {
      StringEquals = { "aws:SourceAccount" = data.aws_organizations_organization.this.master_account_id }
      ArnLike      = { "aws:SourceArn" = "arn:aws:account-access:*:${data.aws_organizations_organization.this.master_account_id}:application/*" }
    }
  }
}
