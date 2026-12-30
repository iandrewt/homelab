# Each cluster's secrets, in Parameter Store at `/<cluster>/<team>/<name>`: a team's reader is its namespaces' alone, by
# their own tokens, and its writer is for its own layers. The keys to a namespace's backups are at
# `/<cluster>/backups/<namespace>/<nas>`, Platform's to write and that namespace's to read

locals {
  clusters_dir = "${path.module}/../../kubernetes/clusters"
  clusters     = { for f in fileset(local.clusters_dir, "*.yaml") : trimsuffix(f, ".yaml") => yamldecode(file("${local.clusters_dir}/${f}")) }

  # By cluster and team, the namespaces that read its secrets
  reads = {
    for cluster, c in local.clusters : cluster => merge(
      { platform = try(c.secrets, []) },
      { for team, namespaces in { for name, n in try(c.namespaces, {}) : n.team => name... } : team => namespaces },
    )
  }

  readers = merge(flatten([
    for cluster, c in local.clusters : [
      {
        for team, namespaces in local.reads[cluster] : "${cluster}-${team}" => {
          issuer   = "${module.issuers.kubernetes}/${cluster}"
          accounts = [for n in namespaces : "${n}:secrets-reader"]
          path     = "${cluster}/${team}"
          writer   = team
        } if length(namespaces) > 0
      },
      {
        for name, n in try(c.namespaces, {}) : "${cluster}-backups-${name}" => {
          issuer   = "${module.issuers.kubernetes}/${cluster}"
          accounts = ["${name}:backups-reader"]
          path     = "${cluster}/backups/${name}"
          writer   = "platform"
        } if length(setsubtract(try(n.backups, []), ["aws"])) > 0
      },
    ]
  ])...)
  writers = { for r in values(local.readers) : r.writer => r.path... }

  parameters = "arn:aws:ssm:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:parameter"
}

module "issuers" {
  source = "../../../modules/issuers"
}

# Apart from the default key, whose policy lets everyone in the account decrypt, a pull request's plan among them
resource "aws_kms_key" "secrets" {
  description             = "Clusters' secrets in Parameter Store"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_kms_alias" "secrets" {
  name          = "alias/cluster-secrets"
  target_key_id = aws_kms_key.secrets.id
}

resource "aws_iam_role" "secrets_reader" {
  for_each = local.readers

  name                 = "secrets-reader-${each.key}"
  description          = "Reads /${each.value.path}/ from the cluster"
  permissions_boundary = data.aws_iam_policy.tenant_boundary.arn

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/${each.value.issuer}" }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${each.value.issuer}:aud" = "sts.amazonaws.com"
          "${each.value.issuer}:sub" = [for a in each.value.accounts : "system:serviceaccount:${a}"]
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "secrets_reader" {
  for_each = local.readers

  role = aws_iam_role.secrets_reader[each.key].id
  name = "parameters"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ssm:GetParameter"
        Resource = "${local.parameters}/${each.value.path}/*"
      },
      {
        Effect    = "Allow"
        Action    = "kms:Decrypt"
        Resource  = aws_kms_key.secrets.arn
        Condition = { StringLike = { "kms:EncryptionContext:PARAMETER_ARN" = "${local.parameters}/${each.value.path}/*" } }
      },
    ]
  })
}

# Entitled by the team's own file
resource "aws_iam_role" "secrets_writer" {
  for_each = local.writers

  name                 = "secrets-writer-${each.key}"
  description          = "Writes the ${each.key} team's secrets for every cluster that reads them"
  assume_role_policy   = jsonencode({ Version = "2012-10-17", Statement = [module.account_access.statement] })
  permissions_boundary = data.aws_iam_policy.tenant_boundary.arn
}

resource "aws_iam_role_policy" "secrets_writer" {
  for_each = local.writers

  role = aws_iam_role.secrets_writer[each.key].id
  name = "parameters"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "ssm:AddTagsToResource",
          "ssm:DeleteParameter",
          "ssm:GetParameter",
          "ssm:ListTagsForResource",
          "ssm:PutParameter",
          "ssm:RemoveTagsFromResource",
        ]
        # Each cluster by name: a wildcard crosses slashes, into another team's
        Resource = [for path in each.value : "${local.parameters}/${path}/*"]
      },
      # Decrypting too, since the AWS provider reads back what it wrote
      {
        Effect    = "Allow"
        Action    = ["kms:Decrypt", "kms:Encrypt"]
        Resource  = aws_kms_key.secrets.arn
        Condition = { StringLike = { "kms:EncryptionContext:PARAMETER_ARN" = [for path in each.value : "${local.parameters}/${path}/*"] } }
      },
      # A parameter that names no key would take the default one
      {
        Effect      = "Deny"
        Action      = ["kms:Encrypt", "kms:GenerateDataKey*"]
        NotResource = aws_kms_key.secrets.arn
      },
      # What the AWS provider reads, which take no narrower resource: every parameter's name, and the tag policy
      {
        Effect   = "Allow"
        Action   = ["ssm:DescribeParameters", "tag:ListRequiredTags"]
        Resource = "*"
      },
    ]
  })
}
