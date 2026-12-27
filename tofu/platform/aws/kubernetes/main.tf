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
    Statement = [{
      Sid       = "NetworksCloudFrontReads"
      Effect    = "Allow"
      Principal = { Service = "cloudfront.amazonaws.com" }
      Action    = "s3:GetObject"
      Resource  = "${aws_s3_bucket.documents.arn}/kubernetes/*"
      Condition = { ArnLike = { "AWS:SourceArn" = "arn:aws:cloudfront::${module.accounts.ids["network"]}:distribution/*" } }
    }]
  })

  depends_on = [aws_s3_bucket_public_access_block.documents]
}
