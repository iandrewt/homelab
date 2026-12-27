# A SecureString naming no key takes the account's default one, which every plan can decrypt with.
# The key is named by its alias, since one made in the same plan can't be told from none
package main

import rego.v1

deny contains msg if {
	some change in input.resource_changes
	change.type == "aws_ssm_parameter"
	written(change)
	change.change.after.type == "SecureString"
	key := object.get(change.change.after, "key_id", null)
	key in {null, "", "alias/aws/ssm"}
	msg := sprintf("%s names no key of ours", [change.address])
}
