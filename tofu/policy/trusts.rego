# What a role trusting GitHub must pin: the audience, a subject in one of this repository's
# environments or its pull requests', and a workflow file of its own, at a pull request's merge ref
# for a pull request's subject, which pull_request_target's runs share at the base branch. data.github
# is the repository's subject claim and its workflows' path
package main

import rego.v1

deny contains msg if {
	some change in input.resource_changes
	change.type == "aws_iam_role"
	written(change)
	is_string(change.change.after.assume_role_policy)
	some statement in as_list(json.unmarshal(change.change.after.assume_role_policy).Statement)
	trusts_github(statement)
	some claim in ["aud", "sub", "job_workflow_ref"]
	not pinned(statement, claim)
	msg := sprintf("%s trusts GitHub without pinning %s", [change.address, claim])
}

deny contains msg if {
	some change in input.resource_changes
	change.type == "aws_iam_role"
	written(change)
	is_string(change.change.after.assume_role_policy)
	some statement in as_list(json.unmarshal(change.change.after.assume_role_policy).Statement)
	trusts_github(statement)
	pull_request in claimed(statement, "sub")
	some workflow in claimed(statement, "job_workflow_ref")
	not contains(workflow, "@refs/pull/")
	msg := sprintf("%s trusts a pull request's subject at %s", [change.address, workflow])
}

pull_request := sprintf("%s:pull_request", [data.github.subject])

trusts_github(statement) if {
	statement.Effect == "Allow"
	endswith(statement.Principal.Federated, "oidc-provider/token.actions.githubusercontent.com")
}

pinned(statement, "sub") if {
	subjects := claimed(statement, "sub")
	count(subjects) > 0
	every subject in subjects {
		subject_allowed(subject)
	}
}

pinned(statement, "job_workflow_ref") if {
	workflows := claimed(statement, "job_workflow_ref")
	count(workflows) > 0
	every workflow in workflows {
		startswith(workflow, data.github.workflows)
	}
}

subject_allowed(subject) if startswith(subject, sprintf("%s:environment:", [data.github.subject]))

subject_allowed(subject) if subject == pull_request

pinned(statement, "aud") if {
	audiences := as_list(statement.Condition.StringEquals["token.actions.githubusercontent.com:aud"])
	count(audiences) > 0
	every audience in audiences {
		audience == "sts.amazonaws.com"
	}
}

claimed(statement, claim) := [value |
	some operator in ["StringEquals", "StringLike"]
	some value in as_list(object.get(statement.Condition, [operator, sprintf("token.actions.githubusercontent.com:%s", [claim])], []))
]

written(change) if {
	some action in change.change.actions
	action in {"create", "update"}
}

as_list(x) := x if is_array(x)

as_list(x) := [x] if not is_array(x)
