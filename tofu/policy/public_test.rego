package main

import rego.v1

bucket_policy(statement) := {"resource_changes": [{
	"address": "aws_s3_bucket_policy.this",
	"type": "aws_s3_bucket_policy",
	"change": {"actions": ["update"], "before": {}, "after": {"policy": json.marshal({"Statement": [statement]})}},
}]}

test_anyone_is_denied if {
	count(deny) == 1 with input as bucket_policy({"Effect": "Allow", "Principal": {"AWS": "*"}, "Action": "s3:GetObject", "Resource": "*"})
}

test_anyone_in_the_organisation_is_allowed if {
	count(deny) == 0 with input as bucket_policy({
		"Effect": "Allow", "Principal": "*", "Action": "s3:GetObject", "Resource": "*",
		"Condition": {"StringEquals": {"aws:PrincipalOrgID": "o-example"}},
	})
}

test_a_condition_on_anything_else_is_denied if {
	count(deny) == 1 with input as bucket_policy({
		"Effect": "Allow", "Principal": "*", "Action": "s3:GetObject", "Resource": "*",
		"Condition": {"Bool": {"aws:SecureTransport": "true"}},
	})
}
