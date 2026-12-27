package main

import rego.v1

parameter(after) := {"resource_changes": [{
	"address": "aws_ssm_parameter.this",
	"type": "aws_ssm_parameter",
	"change": {"actions": ["create"], "before": null, "after": after},
}]}

test_a_secret_under_the_default_key_is_denied if {
	count(deny) == 1 with input as parameter({"type": "SecureString"})
	count(deny) == 1 with input as parameter({"type": "SecureString", "key_id": "alias/aws/ssm"})
}

test_a_secret_under_our_key_is_allowed if {
	count(deny) == 0 with input as parameter({"type": "SecureString", "key_id": "alias/cluster-secrets"})
}

test_an_ordinary_parameter_needs_no_key if {
	count(deny) == 0 with input as parameter({"type": "String"})
}
