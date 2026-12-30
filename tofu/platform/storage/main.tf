# The buckets on this NAS's S3, each with an owner and a key that reach nothing else

locals {
  clusters_dir = "${path.module}/../kubernetes/clusters"
  clusters     = { for f in fileset(local.clusters_dir, "*.yaml") : trimsuffix(f, ".yaml") => yamldecode(file("${local.clusters_dir}/${f}")) }

  # One for each namespace whose databases back up here
  database_buckets = merge([
    for cluster, c in local.clusters : {
      for namespace, n in try(c.namespaces, {}) :
      "${cluster}-${namespace}" => { parameter = "/${cluster}/backups/${namespace}/${terraform.workspace}" }
      if contains(try(n.backups, []), terraform.workspace)
    }
  ]...)

  # Every bucket by its name, and the parameter its key goes in
  buckets = local.database_buckets

  # Raise it to roll every key
  key_version = 1
}

# Its owner is made by hand: only a full administrator may make a user
resource "truenas_s3_bucket" "this" {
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
  provider = aws.writer
  for_each = local.buckets

  name        = each.value.parameter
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
  provider = aws.writer
  for_each = local.buckets

  arn = aws_ssm_parameter.key[each.key].arn
}

resource "truenas_s3_access_key" "this" {
  for_each = local.buckets

  name              = each.key
  username          = truenas_s3_bucket.this[each.key].owner
  access_key        = random_string.access_key[each.key].result
  secret_wo         = jsondecode(ephemeral.aws_ssm_parameter.key[each.key].value)["secret-access-key"]
  secret_wo_version = local.key_version
}
