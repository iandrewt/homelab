# Applied by hand alone, so never tagged ci: what approves is a person's to change, as the Approvals SCP has it
stack {
  name  = "security/aws/approvals"
  id    = "f2aefd00-62a3-4bf2-a9ac-3efde152b6de"
  after = ["/tofu/platform/aws/baseline"]
}
