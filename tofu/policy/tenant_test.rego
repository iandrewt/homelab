package tenant

import rego.v1

# A policy that matched nothing would pass every plan in silence

management := "111111111111"

boundary := "arn:aws:iam::222222222222:policy/org/tenant-boundary"

role(after) := {"resource_changes": [{
	"address": "aws_iam_role.this",
	"type": "aws_iam_role",
	"change": {"actions": ["create"], "before": null, "after": object.union({"permissions_boundary": boundary}, after)},
}]}

role_policy(document) := {"resource_changes": [{
	"address": "aws_iam_role_policy.this",
	"type": "aws_iam_role_policy",
	"change": {"actions": ["update"], "before": {}, "after": {"policy": json.marshal(document)}},
}]}

trust(principal) := json.marshal({"Version": "2012-10-17", "Statement": [{
	"Effect": "Allow", "Principal": principal, "Action": "sts:AssumeRole",
}]})

test_a_role_without_the_boundary_is_denied if {
	count(deny) == 1 with input as role({"permissions_boundary": null})
		with data.organization.management as management
}

test_a_bounded_role_is_allowed if {
	count(deny) == 0 with input as role({"assume_role_policy": trust({"Service": "account-access.amazonaws.com"})})
		with data.organization.management as management
}

test_trusting_management_is_denied if {
	count(deny) == 1 with input as role({"assume_role_policy": trust({"AWS": sprintf("arn:aws:iam::%s:root", [management])})})
		with data.organization.management as management
}

test_everything_on_everything_is_denied if {
	count(deny) == 1 with input as role_policy({"Statement": {"Effect": "Allow", "Action": "*", "Resource": ["*"]}})
		with data.organization.management as management
}

test_not_action_is_denied if {
	count(deny) == 1 with input as role_policy({"Statement": [{"Effect": "Allow", "NotAction": "iam:*", "Resource": "arn:aws:s3:::x"}]})
		with data.organization.management as management
}

test_a_narrow_policy_is_allowed if {
	count(deny) == 0 with input as role_policy({"Statement": [{"Effect": "Allow", "Action": "s3:*", "Resource": "*"}]})
		with data.organization.management as management
}

test_administrator_access_is_denied if {
	count(deny) == 1 with input as {"resource_changes": [{
		"address": "aws_iam_role_policy_attachment.this",
		"type": "aws_iam_role_policy_attachment",
		"change": {"actions": ["create"], "before": null, "after": {"policy_arn": "arn:aws:iam::aws:policy/AdministratorAccess"}},
	}]}
		with data.organization.management as management
}
