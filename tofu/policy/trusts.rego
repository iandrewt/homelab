# What a role trusting GitHub must pin: the audience, a subject in one of this repository's
# environments, and a workflow file of its own. data.github is the repository's subject claim and
# its workflows' path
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

trusts_github(statement) if {
	statement.Effect == "Allow"
	endswith(statement.Principal.Federated, "oidc-provider/token.actions.githubusercontent.com")
}

pinned(statement, "sub") if claim_starts(statement, "sub", sprintf("%s:environment:", [data.github.subject]))

pinned(statement, "job_workflow_ref") if claim_starts(statement, "job_workflow_ref", data.github.workflows)

pinned(statement, "aud") if {
	audiences := as_list(statement.Condition.StringEquals["token.actions.githubusercontent.com:aud"])
	count(audiences) > 0
	every audience in audiences {
		audience == "sts.amazonaws.com"
	}
}

claim_starts(statement, claim, prefix) if {
	some operator in ["StringEquals", "StringLike"]
	claimed := as_list(statement.Condition[operator][sprintf("token.actions.githubusercontent.com:%s", [claim])])
	count(claimed) > 0
	every value in claimed {
		startswith(value, prefix)
	}
}

written(change) if {
	some action in change.change.actions
	action in {"create", "update"}
}

as_list(x) := x if is_array(x)

as_list(x) := [x] if not is_array(x)
