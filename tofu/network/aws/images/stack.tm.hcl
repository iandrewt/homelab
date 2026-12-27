stack {
  name  = "network/aws/images"
  id    = "fb57e296-d54f-460d-be99-a00887f1a23b"
  after = ["/tofu/network/aws/dns", "/tofu/platform/aws/images"]
}
