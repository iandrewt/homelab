stack {
  name = "identity/aws/identity-center"
  id   = "bb2cc41b-f85a-4691-ad06-c8a24b2e4481"
  # An entitlement is checked against its role's trust when made: state's roles, and baseline's,
  # which state runs after
  after = ["/tofu/security/aws/guardrails", "/tofu/security/aws/state"]
  tags  = ["ci"]
  # The account catalogue it reads, which terramate can't follow through fileset()
  watch = [for f in tm_fileset("../../../platform/aws/accounts", "*.yaml") : "/tofu/platform/aws/accounts/${f}"]
}
