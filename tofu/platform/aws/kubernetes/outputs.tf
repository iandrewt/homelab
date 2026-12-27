output "bucket" {
  description = "Where a cluster's layer puts its documents, under kubernetes/<cluster>/."
  value       = aws_s3_bucket.documents.id
}
