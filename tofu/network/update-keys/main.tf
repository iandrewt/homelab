ephemeral "random_bytes" "key" {
  for_each = local.zones

  length = 32
}

# PowerDNS names a key as a domain, so each is named after the one zone it writes. The resolvers' play
# installs it on the primary. `-replace` rolls one
resource "onepassword_item" "key" {
  for_each = local.zones

  vault    = data.onepassword_vault.team[each.value].uuid
  title    = "DNS Update Key - ${each.key}"
  category = "password"
  tags     = ["homelab/managed-by-tofu"]

  username            = each.key
  password_wo         = ephemeral.random_bytes.key[each.key].base64
  password_wo_version = 1
}

ephemeral "random_bytes" "transfer" {
  length = 64
}

# Every resolver holds it: the primary signs its notifications with it, and the others their transfers
resource "onepassword_item" "transfer" {
  vault    = data.onepassword_vault.team["network"].uuid
  title    = "DNS Transfer Key - resolvers"
  category = "password"
  tags     = ["homelab/managed-by-tofu"]

  username            = "transfer"
  password_wo         = ephemeral.random_bytes.transfer.base64
  password_wo_version = 1
}
