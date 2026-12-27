# Private buckets served at a name of ours, on CloudFront's Free plan: an account may have three. A bucket may be another
# account's, whose policy lets the distribution read it; one encrypted with a KMS key needs the key's to as well

terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
  }
}

# The zone's own allows only Let's Encrypt
resource "aws_route53_record" "caa" {
  zone_id = var.zone_id
  name    = var.domain
  type    = "CAA"
  ttl     = 3600
  records = ["0 issue \"amazon.com\""]
}

resource "aws_acm_certificate" "this" {
  # CloudFront's, wherever the rest is
  region = "us-east-1"

  domain_name       = var.domain
  validation_method = "DNS"
  key_algorithm     = "EC_secp384r1"

  lifecycle {
    create_before_destroy = true
  }

  depends_on = [aws_route53_record.caa]
}

resource "aws_route53_record" "validation" {
  for_each = { for o in aws_acm_certificate.this.domain_validation_options : o.domain_name => o }

  zone_id = var.zone_id
  name    = each.value.resource_record_name
  type    = each.value.resource_record_type
  ttl     = 300
  records = [each.value.resource_record_value]
}

resource "aws_acm_certificate_validation" "this" {
  region = "us-east-1"

  certificate_arn         = aws_acm_certificate.this.arn
  validation_record_fqdns = [for r in aws_route53_record.validation : r.fqdn]
}

resource "aws_route53_record" "alias" {
  for_each = toset(["A", "AAAA", "HTTPS"])

  zone_id = var.zone_id
  name    = var.domain
  type    = each.key

  alias {
    name                   = aws_cloudfront_distribution.this.domain_name
    zone_id                = aws_cloudfront_distribution.this.hosted_zone_id
    evaluate_target_health = false
  }
}

resource "aws_cloudfront_origin_access_control" "this" {
  name                              = var.name
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

data "aws_cloudfront_cache_policy" "optimized" {
  name = "Managed-CachingOptimized"
}

data "aws_cloudfront_cache_policy" "disabled" {
  name = "Managed-CachingDisabled"
}

resource "aws_cloudfront_distribution" "this" {
  enabled         = true
  comment         = var.description
  aliases         = [var.domain]
  is_ipv6_enabled = true
  http_version    = "http2and3"
  web_acl_id      = aws_wafv2_web_acl.this.arn

  dynamic "origin" {
    for_each = toset([for b in concat([var.bucket_domain_name], var.paths[*].bucket_domain_name) : b if b != null])
    content {
      origin_id                = origin.value
      domain_name              = origin.value
      origin_access_control_id = aws_cloudfront_origin_access_control.this.id
    }
  }

  default_cache_behavior {
    target_origin_id       = var.bucket_domain_name
    viewer_protocol_policy = "https-only"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]
    cache_policy_id        = data.aws_cloudfront_cache_policy.optimized.id
  }

  dynamic "ordered_cache_behavior" {
    for_each = var.paths
    content {
      path_pattern           = ordered_cache_behavior.value.pattern
      target_origin_id       = coalesce(ordered_cache_behavior.value.bucket_domain_name, var.bucket_domain_name)
      viewer_protocol_policy = "https-only"
      allowed_methods        = ["GET", "HEAD"]
      cached_methods         = ["GET", "HEAD"]
      cache_policy_id        = ordered_cache_behavior.value.cached ? data.aws_cloudfront_cache_policy.optimized.id : data.aws_cloudfront_cache_policy.disabled.id
    }
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    acm_certificate_arn      = aws_acm_certificate_validation.this.certificate_arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = var.tls_policy
  }

  # What the console lists it by
  tags = { Name = var.name }
}

# The plan requires one
resource "aws_wafv2_web_acl" "this" {
  region = "us-east-1"

  name  = var.name
  scope = "CLOUDFRONT"

  default_action {
    dynamic "allow" {
      for_each = var.ip_sets == null ? [1] : []
      content {}
    }

    dynamic "block" {
      for_each = var.ip_sets == null ? [] : [1]
      content {}
    }
  }

  dynamic "rule" {
    for_each = var.ip_sets == null ? {} : var.ip_sets
    content {
      name     = rule.key
      priority = index(keys(var.ip_sets), rule.key)

      action {
        allow {}
      }

      statement {
        ip_set_reference_statement {
          arn = rule.value
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = rule.key
        sampled_requests_enabled   = true
      }
    }
  }

  dynamic "rule" {
    for_each = var.ip_sets == null ? [1] : []
    content {
      name     = "rate"
      priority = 0

      action {
        block {}
      }

      statement {
        rate_based_statement {
          limit                 = 1000
          evaluation_window_sec = 300
          aggregate_key_type    = "IP"
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${var.name}-rate"
        sampled_requests_enabled   = true
      }
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = var.name
    sampled_requests_enabled   = true
  }
}

resource "aws_pricingplanmanager_subscription" "this" {
  plan_family   = "CloudFront"
  plan_tier     = "FREE"
  resource_arns = [aws_cloudfront_distribution.this.arn, aws_wafv2_web_acl.this.arn]
}
