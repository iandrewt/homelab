# Applied by hand, like the services they administer. Identity Center's and account access manager's
# administrators can assign roles in any member, so neither is Security Tooling. IAM has none, so AssumeRoot runs only from management, where its
# tripwire sees it
resource "aws_organizations_delegated_administrator" "this" {
  for_each = {
    "access-analyzer.amazonaws.com" = "security-tooling"
    "account-access.amazonaws.com"  = "identity"
    "sso.amazonaws.com"             = "identity"
  }

  account_id        = local.account_ids[each.value]
  service_principal = each.key

  depends_on = [aws_organizations_organization.this]
}

resource "aws_cloudtrail_organization_delegated_admin_account" "security" {
  account_id = local.account_ids["security-tooling"]

  depends_on = [aws_organizations_organization.this]
}

resource "aws_guardduty_organization_admin_account" "security" {
  for_each = toset(local.regions)

  region           = each.key
  admin_account_id = local.account_ids["security-tooling"]

  depends_on = [aws_organizations_organization.this, aws_account_region.this]
}

resource "aws_iam_organizations_features" "this" {
  enabled_features = ["RootCredentialsManagement", "RootSessions"]

  depends_on = [aws_organizations_organization.this]
}

data "aws_ssoadmin_instances" "this" {}

# Deleting it deletes every assignment, and can't be undone
resource "aws_accountaccess_application" "this" {
  identity_source {
    identity_center {
      instance_arn = one(data.aws_ssoadmin_instances.this.arns)
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}
