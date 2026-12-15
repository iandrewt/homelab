# The approvals broker: what you approve with a YubiKey reaches its executor alone. A team trusts it for an
# elevation of its own by a role naming the executor's role, which only its function uses, so what runs here is a person's
locals {
  approvals = { for slug in ["approvals"] : slug => module.accounts.ids[slug] if contains(keys(module.accounts.ids), slug) }
}

resource "aws_organizations_policy" "approvals" {
  name        = "Approvals"
  description = "What approves is changed by a person alone"
  type        = "SERVICE_CONTROL_POLICY"

  content = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # Its code, its page and their distribution, and code signing: Release holds IAM, KMS and EventBridge
        Sid       = "BrokerIsPeoples"
        Effect    = "Deny"
        Action    = ["cloudfront:*", "lambda:*", "s3:*", "scheduler:*", "signer:*", "wafv2:*"]
        Resource  = "*"
        Condition = merge(local.not_a_person, { ArnNotLike = { "aws:PrincipalArn" = "arn:aws:iam::*:role/org/TofuPlan" } })
      },
    ]
  })
}

resource "aws_organizations_policy_attachment" "approvals" {
  for_each = local.approvals

  policy_id = aws_organizations_policy.approvals.id
  target_id = each.value
}
