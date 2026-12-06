# What a team's layers may write: run against the plans of a stack that applies to a team-tier
# account, with the management account's ID as data.organization.management
package tenant

import rego.v1

deny contains msg if {
	some change in writes("aws_iam_role")
	not bounded(change.change.after)
	msg := sprintf("%s doesn't carry /org/tenant-boundary", [change.address])
}

deny contains msg if {
	some change in writes("aws_iam_role_policy_attachment")
	change.change.after.policy_arn == "arn:aws:iam::aws:policy/AdministratorAccess"
	msg := sprintf("%s attaches AdministratorAccess", [change.address])
}

# A document known only once applied goes unchecked
deny contains msg if {
	some change in writes_any({"aws_iam_role_policy", "aws_iam_policy", "aws_iam_role"})
	some document in documents(change)
	some statement in statements(document)
	allows_everything(statement)
	msg := sprintf("%s allows everything, or everything but something", [change.address])
}

deny contains msg if {
	some change in writes("aws_iam_role")
	some statement in statements(change.change.after.assume_role_policy)
	statement.Effect == "Allow"
	some principal in values(object.get(statement, ["Principal", "AWS"], []))
	contains(principal, data.organization.management)
	msg := sprintf("%s trusts the management account", [change.address])
}

writes(type) := {change |
	some change in input.resource_changes
	change.type == type
	some action in change.change.actions
	action in {"create", "update"}
}

writes_any(types) := {change |
	some type in types
	some change in writes(type)
}

bounded(after) if endswith(after.permissions_boundary, ":policy/org/tenant-boundary")

documents(change) := [change.change.after.policy] if change.type != "aws_iam_role"

documents(change) := [p.policy | some p in object.get(change.change.after, "inline_policy", [])] if {
	change.type == "aws_iam_role"
}

statements(document) := values(json.unmarshal(document).Statement)

allows_everything(statement) if {
	statement.Effect == "Allow"
	statement.NotAction
}

allows_everything(statement) if {
	statement.Effect == "Allow"
	some action in values(statement.Action)
	action in {"*", "*:*"}
	some resource in values(statement.Resource)
	resource == "*"
}

values(x) := x if is_array(x)

values(x) := [x] if not is_array(x)
