package main

import rego.v1

github := {"subject": "repo:owner@1/homelab@2", "workflows": "owner/homelab/.github/workflows/"}

trust(condition) := {"resource_changes": [{
	"address": "aws_iam_role.ci",
	"type": "aws_iam_role",
	"change": {"actions": ["create"], "before": null, "after": {"assume_role_policy": json.marshal({"Statement": [{
		"Effect": "Allow",
		"Principal": {"Federated": "arn:aws:iam::111111111111:oidc-provider/token.actions.githubusercontent.com"},
		"Action": "sts:AssumeRoleWithWebIdentity",
		"Condition": condition,
	}]})}},
}]}

test_a_pinned_trust_is_allowed if {
	count(deny) == 0 with data.github as github with input as trust({
		"StringEquals": {
			"token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
			"token.actions.githubusercontent.com:job_workflow_ref": "owner/homelab/.github/workflows/tofu.yml@refs/heads/main",
		},
		"StringLike": {"token.actions.githubusercontent.com:sub": "repo:owner@1/homelab@2:environment:tofu-plan-*"},
	})
}

test_any_repository_is_denied if {
	deny == {"aws_iam_role.ci trusts GitHub without pinning sub", "aws_iam_role.ci trusts GitHub without pinning job_workflow_ref"} with data.github as github with input as trust({
		"StringEquals": {"token.actions.githubusercontent.com:aud": "sts.amazonaws.com"},
		"StringLike": {"token.actions.githubusercontent.com:sub": "repo:*"},
	})
}

test_a_pull_request_at_its_merge_ref_is_allowed if {
	count(deny) == 0 with data.github as github with input as trust({
		"StringEquals": {
			"token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
			"token.actions.githubusercontent.com:sub": "repo:owner@1/homelab@2:pull_request",
		},
		"StringLike": {"token.actions.githubusercontent.com:job_workflow_ref": "owner/homelab/.github/workflows/tofu.yml@refs/pull/*/merge"},
	})
}

test_a_pull_request_at_main_is_denied if {
	deny == {"aws_iam_role.ci trusts a pull request's subject at owner/homelab/.github/workflows/tofu.yml@refs/heads/main"} with data.github as github with input as trust({"StringEquals": {
		"token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
		"token.actions.githubusercontent.com:sub": "repo:owner@1/homelab@2:pull_request",
		"token.actions.githubusercontent.com:job_workflow_ref": "owner/homelab/.github/workflows/tofu.yml@refs/heads/main",
	}})
}
