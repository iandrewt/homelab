# What a role trusting GitHub must pin: the audience, who ran it, a subject in one of this
# repository's environments or its pull requests', and one workflow file of its own at main, a tag
# or a pull request's merge ref, the last only for a pull request's subject, which
# pull_request_target's runs share at the base branch. data.github is the repository's subject
# claim and its workflows' path
package main

import rego.v1

deny contains msg if {
	some change in input.resource_changes
	change.type == "aws_iam_role"
	written(change)
	some statement in statements(change)
	trusts_github(statement)
	some claim in ["aud", "actor_id", "sub", "job_workflow_ref"]
	not pinned(statement, claim)
	msg := sprintf("%s trusts GitHub without pinning %s", [change.address, claim])
}

deny contains msg if {
	some change in input.resource_changes
	change.type == "aws_iam_role"
	written(change)
	some statement in statements(change)
	trusts_github(statement)
	pull_request in claimed(statement, "sub")
	some workflow in claimed(statement, "job_workflow_ref")
	not contains(workflow, "@refs/pull/")
	msg := sprintf("%s trusts a pull request's subject at %s", [change.address, workflow])
}

deny contains msg if {
	some change in input.resource_changes
	change.type == "aws_iam_role"
	written(change)
	change.change.after_unknown.assume_role_policy
	msg := sprintf("%s's trust is known only once applied, so can't be checked", [change.address])
}

pull_request := sprintf("%s:pull_request", [data.github.subject])

environment := sprintf("%s:environment:", [data.github.subject])

# A name, a number or a ref: StringLike's wildcards match more than one
exact := `^[A-Za-z0-9_.-]+$`

statements(change) := as_list(json.unmarshal(change.change.after.assume_role_policy).Statement) if {
	is_string(change.change.after.assume_role_policy)
}

trusts_github(statement) if {
	statement.Effect == "Allow"
	some federated in as_list(statement.Principal.Federated)
	endswith(federated, "oidc-provider/token.actions.githubusercontent.com")
}

pinned(statement, "aud") if {
	audiences := as_list(statement.Condition.StringEquals["token.actions.githubusercontent.com:aud"])
	count(audiences) > 0
	every audience in audiences {
		audience == "sts.amazonaws.com"
	}
}

pinned(statement, "actor_id") if {
	actors := claimed(statement, "actor_id")
	count(actors) > 0
	every actor in actors {
		regex.match(`^[0-9]+$`, actor)
	}
}

pinned(statement, "sub") if {
	subjects := claimed(statement, "sub")
	count(subjects) > 0
	every subject in subjects {
		subject_allowed(statement, subject)
	}
}

pinned(statement, "job_workflow_ref") if {
	workflows := claimed(statement, "job_workflow_ref")
	count(workflows) > 0
	every workflow in workflows {
		startswith(workflow, data.github.workflows)
		regex.match(`^[A-Za-z0-9_.-]+\.ya?ml@(refs/heads/main|refs/tags/\*|refs/pull/\*/merge)$`, substring(workflow, count(data.github.workflows), -1))
	}
}

subject_allowed(_, subject) if subject == pull_request

subject_allowed(_, subject) if {
	startswith(subject, environment)
	regex.match(exact, substring(subject, count(environment), -1))
}

# A wildcard environment, where the environment claim names each exactly
subject_allowed(statement, subject) if {
	startswith(subject, environment)
	environments := as_list(object.get(statement.Condition, ["StringEquals", "token.actions.githubusercontent.com:environment"], []))
	count(environments) > 0
	every name in environments {
		regex.match(exact, name)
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
