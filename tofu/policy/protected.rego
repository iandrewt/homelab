# What CI never applies, whatever a plan says: run against `tofu show -json` of every plan
package main

import rego.v1

# Each is a key that signs or encrypts, data under Object Lock, an account, a URL machines are built
# with, or what every account access assignment belongs to
lasting := {
	"aws_kms_key", "aws_s3_bucket", "aws_organizations_account", "aws_cloudfront_distribution",
	"aws_accountaccess_application",
}

deny contains msg if {
	some change in input.resource_changes
	change.type in lasting
	"delete" in change.change.actions
	msg := sprintf("%s would be destroyed, which only a person does", [change.address])
}

# What activates a run: CI changing it would activate its own. Every other /org/ role is an
# activated run's to change
activation_role := "Activate"

deny contains msg if {
	some change in input.resource_changes
	change.type == "aws_iam_role"
	changes(change)
	activation(change.change)
	msg := sprintf("%s is /org/Activate, which only a person changes", [change.address])
}

deny contains msg if {
	some change in input.resource_changes
	change.type in {"aws_iam_role_policy", "aws_iam_role_policy_attachment"}
	changes(change)
	activations_policy(change.change)
	msg := sprintf("%s is /org/Activate's policy, which only a person changes", [change.address])
}

changes(change) if not change.change.actions in {["no-op"], ["read"]}

activation(c) if {
	c.before.path == "/org/"
	c.before.name == activation_role
}

activation(c) if {
	c.after.path == "/org/"
	c.after.name == activation_role
}

activations_policy(c) if c.before.role == activation_role

activations_policy(c) if c.after.role == activation_role
