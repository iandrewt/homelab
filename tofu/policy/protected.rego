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

# What activates a run, the gate it opens, and what a pull request's run reaches: CI changing the
# first two would activate its own, and the rest would outlast the run. Every other /org/ role and
# policy is an activated run's to change
fixed_roles := {"/org/Activate", "/org/TofuPlan"}

run_gate := "activated-run"

deny contains msg if {
	some change in input.resource_changes
	change.type == "aws_iam_role"
	changes(change)
	some side in [change.change.before, change.change.after]
	fixed_role(side)
	msg := sprintf("%s is %s%s, which only a person changes", [change.address, side.path, side.name])
}

deny contains msg if {
	some change in input.resource_changes
	change.type in {"aws_iam_role_policy", "aws_iam_role_policy_attachment"}
	changes(change)
	some side in [change.change.before, change.change.after]
	fixed_roles_policy(side.role)
	msg := sprintf("%s is %s's policy, which only a person changes", [change.address, side.role])
}

# Who may assume OrgTofuApply, what bounds it and what it holds: an activated run changing them would
# outlast itself. Its tags are Activate's, and tofu leaves them
deny contains msg if {
	some change in input.resource_changes
	change.type == "aws_iam_role"
	changes(change)
	some side in [change.change.before, change.change.after]
	org_tofu_apply(side)
	some field in ["assume_role_policy", "permissions_boundary", "path", "name"]
	value(change.change.before, field) != value(change.change.after, field)
	msg := sprintf("%s changes OrgTofuApply's %s, which only a person changes", [change.address, field])
}

deny contains msg if {
	some change in input.resource_changes
	change.type in {"aws_iam_role_policy", "aws_iam_role_policy_attachment", "aws_iam_role_policy_attachments_exclusive"}
	changes(change)
	some side in [change.change.before, change.change.after]
	side.role == "OrgTofuApply"
	msg := sprintf("%s is OrgTofuApply's policy, which only a person changes", [change.address])
}

deny contains msg if {
	some change in input.resource_changes
	change.type == "aws_iam_policy"
	changes(change)
	gate(change.change)
	msg := sprintf("%s is /org/activated-run, which only a person changes", [change.address])
}

deny contains msg if {
	some change in input.resource_changes
	change.type == "aws_iam_role_policy_attachment"
	changes(change)
	gates(change.change)
	msg := sprintf("%s attaches /org/activated-run, which only a person changes", [change.address])
}

changes(change) if not change.change.actions in {["no-op"], ["read"]}

fixed_role(side) if concat("", [side.path, side.name]) in fixed_roles

org_tofu_apply(side) if concat("", [side.path, side.name]) == "/org/OrgTofuApply"

value(side, field) := object.get(side, field, null) if is_object(side)

value(side, _) := null if not is_object(side)

fixed_role(side) if side.path == "/tofu-state/"

fixed_roles_policy(role) if concat("", ["/org/", role]) in fixed_roles

fixed_roles_policy(role) if startswith(role, "tofu-state-")

gate(c) if {
	c.before.path == "/org/"
	c.before.name == run_gate
}

gate(c) if {
	c.after.path == "/org/"
	c.after.name == run_gate
}

gates(c) if endswith(c.before.policy_arn, sprintf(":policy/org/%s", [run_gate]))

gates(c) if endswith(c.after.policy_arn, sprintf(":policy/org/%s", [run_gate]))
