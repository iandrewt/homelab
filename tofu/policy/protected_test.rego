package main

import rego.v1

# A policy that matched nothing would pass every plan in silence
test_destroying_a_key_is_denied if {
	count(deny) == 1 with input as {"resource_changes": [{
		"address": "aws_kms_key.state",
		"type": "aws_kms_key",
		"change": {"actions": ["delete", "create"], "before": {}, "after": {}},
	}]}
}

test_updating_a_key_is_allowed if {
	count(deny) == 0 with input as {"resource_changes": [{
		"address": "aws_kms_key.state",
		"type": "aws_kms_key",
		"change": {"actions": ["update"], "before": {}, "after": {}},
	}]}
}

test_changing_activate_is_denied if {
	count(deny) == 1 with input as {"resource_changes": [{
		"address": "aws_iam_role.activate[\"network\"]",
		"type": "aws_iam_role",
		"change": {"actions": ["update"], "before": {"path": "/org/", "name": "Activate"}, "after": {"path": "/org/", "name": "Activate"}},
	}]}
}

test_activates_policy_is_denied if {
	count(deny) == 1 with input as {"resource_changes": [{
		"address": "aws_iam_role_policy.activate[\"network\"]",
		"type": "aws_iam_role_policy",
		"change": {"actions": ["create"], "before": null, "after": {"role": "Activate"}},
	}]}
}

test_changing_the_gate_is_denied if {
	count(deny) == 1 with input as {"resource_changes": [{
		"address": "module.org_tofu_apply[\"network\"].aws_iam_policy.activated_run",
		"type": "aws_iam_policy",
		"change": {"actions": ["update"], "before": {"path": "/org/", "name": "activated-run"}, "after": {"path": "/org/", "name": "activated-run"}},
	}]}
}

test_detaching_the_gate_is_denied if {
	count(deny) == 1 with input as {"resource_changes": [{
		"address": "aws_iam_role_policy_attachment.gated",
		"type": "aws_iam_role_policy_attachment",
		"change": {"actions": ["delete"], "before": {"role": "TofuApply", "policy_arn": "arn:aws:iam::111111111111:policy/org/activated-run"}, "after": null},
	}]}
}

test_changing_who_may_assume_org_tofu_apply_is_denied if {
	deny == {"module.org_tofu_apply[\"network\"].aws_iam_role.this changes OrgTofuApply's assume_role_policy, which only a person changes"} with input as {"resource_changes": [{
		"address": "module.org_tofu_apply[\"network\"].aws_iam_role.this",
		"type": "aws_iam_role",
		"change": {
			"actions": ["update"],
			"before": {"path": "/org/", "name": "OrgTofuApply", "assume_role_policy": "{}", "tags": {}},
			"after": {"path": "/org/", "name": "OrgTofuApply", "assume_role_policy": "{\"Statement\":[]}", "tags": {"a": "b"}},
		},
	}]}
}

test_retagging_org_tofu_apply_is_allowed if {
	count(deny) == 0 with input as {"resource_changes": [{
		"address": "module.org_tofu_apply[\"network\"].aws_iam_role.this",
		"type": "aws_iam_role",
		"change": {
			"actions": ["update"],
			"before": {"path": "/org/", "name": "OrgTofuApply", "assume_role_policy": "{}", "tags": {}},
			"after": {"path": "/org/", "name": "OrgTofuApply", "assume_role_policy": "{}", "tags": {"a": "b"}},
		},
	}]}
}

test_another_org_policy_is_an_activated_runs if {
	count(deny) == 0 with input as {"resource_changes": [{
		"address": "aws_iam_policy.tenant_boundary[\"network\"]",
		"type": "aws_iam_policy",
		"change": {"actions": ["update"], "before": {"path": "/org/", "name": "tenant-boundary"}, "after": {"path": "/org/", "name": "tenant-boundary"}},
	}]}
}

test_another_org_role_is_an_activated_runs if {
	count(deny) == 0 with input as {"resource_changes": [{
		"address": "aws_iam_role.tofu_apply[\"network\"]",
		"type": "aws_iam_role",
		"change": {"actions": ["update"], "before": {"path": "/org/", "name": "TofuApply"}, "after": {"path": "/org/", "name": "TofuApply"}},
	}]}
}

test_creating_tofu_plan_is_denied if {
	count(deny) == 1 with input as {"resource_changes": [{
		"address": "module.tofu_plan[\"network\"].aws_iam_role.this",
		"type": "aws_iam_role",
		"change": {"actions": ["create"], "before": null, "after": {"path": "/org/", "name": "TofuPlan"}},
	}]}
}

test_a_state_roles_policy_is_denied if {
	count(deny) == 1 with input as {"resource_changes": [{
		"address": "aws_iam_role_policy.state[\"platform\"]",
		"type": "aws_iam_role_policy",
		"change": {"actions": ["update"], "before": {"role": "tofu-state-platform"}, "after": {"role": "tofu-state-platform"}},
	}]}
}

test_a_teams_role_is_allowed if {
	count(deny) == 0 with input as {"resource_changes": [{
		"address": "aws_iam_role.octodns",
		"type": "aws_iam_role",
		"change": {"actions": ["update"], "before": {"path": "/"}, "after": {"path": "/"}},
	}]}
}
