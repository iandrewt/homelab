package main

import rego.v1

github := {"subject": "repo:owner@1/homelab@2", "workflows": "owner/homelab/.github/workflows/"}

github_provider := "arn:aws:iam::111111111111:oidc-provider/token.actions.githubusercontent.com"

trust(principal, condition) := {"resource_changes": [{
	"address": "aws_iam_role.ci",
	"type": "aws_iam_role",
	"change": {"actions": ["create"], "before": null, "after": {"assume_role_policy": json.marshal({"Statement": [{
		"Effect": "Allow",
		"Principal": {"Federated": principal},
		"Action": "sts:AssumeRoleWithWebIdentity",
		"Condition": condition,
	}]})}},
}]}

pinned_trust := {
	"StringEquals": {
		"token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
		"token.actions.githubusercontent.com:actor_id": "3",
		"token.actions.githubusercontent.com:job_workflow_ref": "owner/homelab/.github/workflows/tofu.yml@refs/heads/main",
		"token.actions.githubusercontent.com:sub": "repo:owner@1/homelab@2:environment:tofu-apply-org",
	},
}

test_a_pinned_trust_is_allowed if {
	count(deny) == 0 with data.github as github with input as trust(github_provider, pinned_trust)
}

test_a_wildcard_environment_is_allowed_where_the_environment_claim_names_each if {
	count(deny) == 0 with data.github as github with input as trust(github_provider, {
		"StringEquals": object.union(object.remove(pinned_trust.StringEquals, ["token.actions.githubusercontent.com:sub"]), {"token.actions.githubusercontent.com:environment": ["tofu-plan-org", "tofu-plan-network"]}),
		"StringLike": {"token.actions.githubusercontent.com:sub": "repo:owner@1/homelab@2:environment:tofu-plan-*"},
	})
}

test_a_pull_request_at_its_merge_ref_is_allowed if {
	count(deny) == 0 with data.github as github with input as trust(github_provider, {
		"StringEquals": {
			"token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
			"token.actions.githubusercontent.com:actor_id": ["3", "4"],
			"token.actions.githubusercontent.com:sub": "repo:owner@1/homelab@2:pull_request",
		},
		"StringLike": {"token.actions.githubusercontent.com:job_workflow_ref": "owner/homelab/.github/workflows/tofu.yml@refs/pull/*/merge"},
	})
}

test_any_repository_is_denied if {
	deny == {
		"aws_iam_role.ci trusts GitHub without pinning actor_id",
		"aws_iam_role.ci trusts GitHub without pinning sub",
		"aws_iam_role.ci trusts GitHub without pinning job_workflow_ref",
	} with data.github as github with input as trust(github_provider, {
		"StringEquals": {"token.actions.githubusercontent.com:aud": "sts.amazonaws.com"},
		"StringLike": {"token.actions.githubusercontent.com:sub": "repo:*"},
	})
}

test_a_provider_among_others_is_still_checked if {
	deny == {"aws_iam_role.ci trusts GitHub without pinning actor_id"} with data.github as github with input as trust(
		["arn:aws:iam::111111111111:oidc-provider/example.com", github_provider],
		{"StringEquals": object.remove(pinned_trust.StringEquals, ["token.actions.githubusercontent.com:actor_id"])},
	)
}

test_any_workflow_or_environment_is_denied if {
	deny == {
		"aws_iam_role.ci trusts GitHub without pinning sub",
		"aws_iam_role.ci trusts GitHub without pinning job_workflow_ref",
	} with data.github as github with input as trust(github_provider, {
		"StringEquals": object.remove(pinned_trust.StringEquals, ["token.actions.githubusercontent.com:sub", "token.actions.githubusercontent.com:job_workflow_ref"]),
		"StringLike": {
			"token.actions.githubusercontent.com:sub": "repo:owner@1/homelab@2:environment:*",
			"token.actions.githubusercontent.com:job_workflow_ref": "owner/homelab/.github/workflows/*",
		},
	})
}

test_a_pull_request_at_main_is_denied if {
	deny == {"aws_iam_role.ci trusts a pull request's subject at owner/homelab/.github/workflows/tofu.yml@refs/heads/main"} with data.github as github with input as trust(github_provider, {"StringEquals": object.union(pinned_trust.StringEquals, {"token.actions.githubusercontent.com:sub": "repo:owner@1/homelab@2:pull_request"})})
}

test_a_trust_known_only_once_applied_is_denied if {
	deny == {"aws_iam_role.ci's trust is known only once applied, so can't be checked"} with data.github as github with input as {"resource_changes": [{
		"address": "aws_iam_role.ci",
		"type": "aws_iam_role",
		"change": {"actions": ["create"], "before": null, "after": {}, "after_unknown": {"assume_role_policy": true}},
	}]}
}
