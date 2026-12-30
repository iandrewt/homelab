# Backups of the Postgres databases that ask for AWS over the NAS, at `<cluster>/<namespace>/`: a namespace's databases
# reach their own alone, as its `postgres` service account

locals {
  databases = merge([
    for cluster, c in local.clusters : {
      for namespace, n in try(c.namespaces, {}) : "${cluster}-${namespace}" => {
        issuer    = "${module.issuers.kubernetes}/${cluster}"
        namespace = namespace
        path      = "${cluster}/${namespace}"
      } if contains(try(n.backups, []), "aws")
    }
  ]...)

  backups = length(local.databases) > 0 ? 1 : 0
}

resource "aws_s3_bucket" "backups" {
  count = local.backups

  bucket           = "postgres-${data.aws_caller_identity.current.account_id}-${data.aws_region.current.region}-an"
  bucket_namespace = "account-regional"

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_public_access_block" "backups" {
  count = local.backups

  bucket = aws_s3_bucket.backups[0].id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "backups" {
  count = local.backups

  bucket = aws_s3_bucket.backups[0].id

  versioning_configuration {
    status = "Enabled"
  }
}

# How long a database that deletes its own backups, by mistake or not, can have them back
resource "aws_s3_bucket_lifecycle_configuration" "backups" {
  count = local.backups

  bucket = aws_s3_bucket.backups[0].id

  rule {
    id     = "expire-deleted"
    status = "Enabled"

    filter {}

    expiration {
      expired_object_delete_marker = true
    }

    noncurrent_version_expiration {
      noncurrent_days = 30
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }

  depends_on = [aws_s3_bucket_versioning.backups]
}

# A plan's role reads the whole account, a pull request's among them, and a backup is the database
resource "aws_s3_bucket_policy" "backups" {
  count = local.backups

  bucket = aws_s3_bucket.backups[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "OnlyDatabases"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:GetObject", "s3:GetObjectVersion", "s3:PutObject", "s3:DeleteObject"]
        Resource  = "${aws_s3_bucket.backups[0].arn}/*"
        Condition = { ArnNotLike = { "aws:PrincipalArn" = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/postgres-backups-*" } }
      },
      {
        Sid       = "NothingIsErased"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:DeleteObjectVersion"
        Resource  = "${aws_s3_bucket.backups[0].arn}/*"
      },
    ]
  })

  depends_on = [aws_s3_bucket_public_access_block.backups]
}

resource "aws_iam_role" "backups" {
  for_each = local.databases

  name                 = "postgres-backups-${each.key}"
  description          = "Writes and restores the backups in /${each.value.path}/"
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
          "${each.value.issuer}:sub" = "system:serviceaccount:${each.value.namespace}:postgres"
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "backups" {
  for_each = local.databases

  role = aws_iam_role.backups[each.key].id
  name = "backups"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"]
        Resource = "${aws_s3_bucket.backups[0].arn}/${each.value.path}/*"
      },
      # Barman first asks whether the bucket exists, which names no prefix
      {
        Effect    = "Allow"
        Action    = "s3:ListBucket"
        Resource  = aws_s3_bucket.backups[0].arn
        Condition = { StringLikeIfExists = { "s3:prefix" = "${each.value.path}/*" } }
      },
    ]
  })
}
