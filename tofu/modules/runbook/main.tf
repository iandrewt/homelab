# Security's decision, which guardrails let an Identity Center set do outside Sandbox and Identity's Runbook set grants
output "aws_actions" {
  description = "What a team changes in its own accounts without elevating: power, and snapshots of its own making."
  value = [
    "ec2:CreateSnapshot",
    "ec2:CreateSnapshots",
    "ec2:CreateTags",
    "ec2:DeleteSnapshot",
    "ec2:RebootInstances",
    "ec2:StartInstances",
    "ec2:StopInstances",
  ]
}
