# Sandbox stops at its budget: Budgets attaches Spent to the OU once its month's actual spend passes
# it, until you reverse the action. What's running keeps billing, so clean up once you've reversed it.
# A role that attaches an SCP, and the role it's passed as, are the seed's

data "aws_organizations_organizational_units" "top" {
  parent_id = data.aws_organizations_organization.this.roots[0].id
}

locals {
  sandbox = one([for ou in data.aws_organizations_organizational_units.top.children : ou if ou.name == "Sandbox"])
}

resource "aws_organizations_policy" "spent" {
  name        = "Spent"
  description = "Sandbox past its budget"
  type        = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Sid = "Nothing", Effect = "Deny", Action = "*", Resource = "*" }]
  })
}

resource "aws_iam_role" "budget_actions" {
  name        = "BudgetActions"
  path        = "/org/"
  description = "Stops Sandbox at its budget"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "budgets.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = { "aws:SourceAccount" = local.management_id }
        # As AWS documents it, which Budgets checks when an action is made: only management makes a budget
        ArnLike = { "aws:SourceArn" = "arn:aws:budgets::${local.management_id}:budget/*" }
      }
    }]
  })
}

resource "aws_iam_role_policy" "budget_actions" {
  role = aws_iam_role.budget_actions.name
  name = "spent"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "Spent"
      Effect   = "Allow"
      Action   = ["organizations:AttachPolicy", "organizations:DetachPolicy"]
      Resource = [aws_organizations_policy.spent.arn, local.sandbox.arn]
    }]
  })
}

resource "aws_budgets_budget_action" "sandbox" {
  budget_name        = "Sandbox"
  action_type        = "APPLY_SCP_POLICY"
  approval_model     = "AUTOMATIC"
  notification_type  = "ACTUAL"
  execution_role_arn = aws_iam_role.budget_actions.arn

  action_threshold {
    action_threshold_type  = "PERCENTAGE"
    action_threshold_value = 100
  }

  definition {
    scp_action_definition {
      policy_id  = aws_organizations_policy.spent.id
      target_ids = [local.sandbox.id]
    }
  }

  subscriber {
    address           = data.aws_organizations_organization.this.master_account_email
    subscription_type = "EMAIL"
  }
}
