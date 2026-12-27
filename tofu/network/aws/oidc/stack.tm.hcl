stack {
  name  = "network/aws/oidc"
  id    = "fa7a84be-a583-49d5-9e28-edc317b66b81"
  after = ["/tofu/network/aws/dns", "/tofu/platform/aws/kubernetes"]
}
