output "rp_id" {
  description = "The relying party your YubiKeys are registered to, and the broker's rules.json rp_id: the distribution's own name"
  value       = aws_cloudfront_distribution.broker.domain_name
}
