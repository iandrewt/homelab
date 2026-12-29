# A bucket for each namespace whose databases back up here, and a key that reaches nothing else

locals {
  buckets = merge([
    for cluster, namespaces in local.nas.s3.databases : {
      for namespace in namespaces : "${cluster}-${namespace}" => {
        cluster   = cluster
        namespace = namespace
        team      = one([for team, reads in local.secrets[cluster] : team if contains(reads, namespace)])
      }
    }
  ]...)

  # Raise it to roll every key
  key_version = 1
}

# Its owner is made by hand: only a full administrator may make a user
resource "truenas_s3_bucket" "database" {
  for_each = local.buckets

  name    = each.key
  dataset = "${local.nas.s3.dataset}/${each.key}"
  owner   = each.key
}

resource "random_string" "access_key" {
  for_each = local.buckets

  length  = 20
  lower   = false
  special = false
}

ephemeral "random_password" "secret_key" {
  for_each = local.buckets

  length  = 40
  special = false
}

resource "aws_ssm_parameter" "key" {
  provider = aws.writer[each.value.team]
  for_each = local.buckets

  name        = "/${each.value.cluster}/${each.value.team}/${each.value.namespace}-s3"
  description = "Reads and writes ${each.key} on ${terraform.workspace}'s S3"
  type        = "SecureString"
  key_id      = "alias/cluster-secrets"
  value_wo = jsonencode({
    access-key-id     = random_string.access_key[each.key].result
    secret-access-key = ephemeral.random_password.secret_key[each.key].result
  })
  value_wo_version = local.key_version
}

# Read back, so an apply that fails halfway can't leave the NAS another secret
ephemeral "aws_ssm_parameter" "key" {
  provider = aws.writer[each.value.team]
  for_each = local.buckets

  arn = aws_ssm_parameter.key[each.key].arn
}

resource "truenas_s3_access_key" "database" {
  for_each = local.buckets

  name              = each.key
  username          = truenas_s3_bucket.database[each.key].owner
  access_key        = random_string.access_key[each.key].result
  secret_wo         = jsondecode(ephemeral.aws_ssm_parameter.key[each.key].value)["secret-access-key"]
  secret_wo_version = local.key_version
}
