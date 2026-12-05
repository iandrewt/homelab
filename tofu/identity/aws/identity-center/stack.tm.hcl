stack {
  name = "identity/aws/identity-center"
  id   = "bb2cc41b-f85a-4691-ad06-c8a24b2e4481"
  # An entitlement is checked against its role's trust when made: state's roles, and baseline's,
  # which state runs after
  after = ["/tofu/security/aws/guardrails", "/tofu/security/aws/state"]
  tags  = ["ci"]
  # The account catalogue and team files it reads, which terramate can't follow through fileset()
  watch = tm_concat(
    [for f in tm_fileset("../../../platform/aws/accounts", "*.yaml") : "/tofu/platform/aws/accounts/${f}"],
    [for f in tm_fileset("../../tenancy/teams", "*.yaml") : "/tofu/identity/tenancy/teams/${f}"],
  )
}
