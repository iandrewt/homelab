# Each cluster's OIDC discovery document and public keys, which its own layer puts here and network/aws/oidc serves as
# oidc.titmuss.au. Nothing here is secret, but whoever can write it can be any of the clusters' service accounts in AWS

data "aws_caller_identity" "current" {}

data "aws_region" "current" {}

module "accounts" {
  source = "../../../modules/accounts"

  providers = { aws = aws.management }
}

resource "aws_s3_bucket" "documents" {
  bucket           = "oidc-${data.aws_caller_identity.current.account_id}-${data.aws_region.current.region}-an"
  bucket_namespace = "account-regional"
}

resource "aws_s3_bucket_public_access_block" "documents" {
  bucket = aws_s3_bucket.documents.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "documents" {
  bucket = aws_s3_bucket.documents.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "documents" {
  bucket = aws_s3_bucket.documents.id

  rule {
    id     = "expire-replaced"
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

  depends_on = [aws_s3_bucket_versioning.documents]
}

resource "aws_s3_bucket_policy" "documents" {
  bucket = aws_s3_bucket.documents.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "NetworksCloudFrontReads"
        Effect    = "Allow"
        Principal = { Service = "cloudfront.amazonaws.com" }
        Action    = "s3:GetObject"
        Resource  = "${aws_s3_bucket.documents.arn}/kubernetes/*"
        Condition = { ArnLike = { "AWS:SourceArn" = "arn:aws:cloudfront::${module.accounts.ids["network"]}:distribution/*" } }
      },
      {
        Sid       = "OnlyClusterKeysWrites"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion"]
        Resource  = "${aws_s3_bucket.documents.arn}/*"
        Condition = { ArnNotEquals = { "aws:PrincipalArn" = aws_iam_role.cluster_keys.arn } }
      },
    ]
  })

  depends_on = [aws_s3_bucket_public_access_block.documents]
}

data "aws_iam_policy" "tenant_boundary" {
  name        = "tenant-boundary"
  path_prefix = "/org/"
}

module "account_access" {
  source = "../../../modules/account-access/trust"
}

# What platform/kubernetes writes a cluster's documents as, entitled by Platform's team file
resource "aws_iam_role" "cluster_keys" {
  name                 = "cluster-keys"
  description          = "Publishes a cluster's OIDC documents"
  assume_role_policy   = jsonencode({ Version = "2012-10-17", Statement = [module.account_access.statement] })
  permissions_boundary = data.aws_iam_policy.tenant_boundary.arn
}

resource "aws_iam_role_policy" "cluster_keys" {
  role = aws_iam_role.cluster_keys.id
  name = "documents"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:GetObjectTagging", "s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion"]
        Resource = "${aws_s3_bucket.documents.arn}/kubernetes/*"
      },
      # So a missing one is a 404, not a 403, and a destroy finds every version
      {
        Effect   = "Allow"
        Action   = ["s3:ListBucket", "s3:ListBucketVersions"]
        Resource = aws_s3_bucket.documents.arn
      },
    ]
  })
}
