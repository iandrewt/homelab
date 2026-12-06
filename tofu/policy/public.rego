# A resource policy allowing anyone narrows it by a condition on whose or where from: nothing
# public. Access Analyzer finds the same once it exists; this refuses it first
package main

import rego.v1

deny contains msg if {
	some change in input.resource_changes
	written(change)
	some attribute in ["policy", "assume_role_policy"]
	document := change.change.after[attribute]
	is_string(document)
	json.is_valid(document)
	some statement in as_list(json.unmarshal(document).Statement)
	statement.Effect == "Allow"
	anyone(statement)
	not narrowed(statement)
	msg := sprintf("%s allows anyone", [change.address])
}

deny contains msg if {
	some change in input.resource_changes
	change.type == "aws_lambda_permission"
	written(change)
	change.change.after.principal == "*"
	every key in ["source_account", "source_arn", "principal_org_id"] {
		object.get(change.change.after, key, null) == null
	}
	msg := sprintf("%s lets anyone invoke it", [change.address])
}

anyone(statement) if statement.Principal == "*"

anyone(statement) if "*" in as_list(statement.Principal.AWS)

anyone(statement) if statement.NotPrincipal

narrowing := {
	"aws:principalaccount", "aws:principalarn", "aws:principalorgid", "aws:principalorgpaths",
	"aws:sourceaccount", "aws:sourcearn", "aws:sourceorgid", "aws:sourceorgpaths",
	"aws:sourceip", "aws:sourcevpc", "aws:sourcevpce", "kms:calleraccount",
}

narrowed(statement) if {
	some operator, conditions in statement.Condition
	operator in {"StringEquals", "StringEqualsIgnoreCase", "StringLike", "ArnEquals", "ArnLike", "IpAddress"}
	some key, value in conditions
	lower(key) in narrowing
	every v in as_list(value) {
		v != "*"
	}
}
