variable "name" {
  description = "What the distribution, its web ACL and its origin access control are named."
  type        = string
}

variable "description" {
  description = "What it serves, as the console shows it."
  type        = string
}

variable "domain" {
  description = "The name it answers to."
  type        = string
}

variable "zone_id" {
  description = "The Route53 zone the name is in, in the same account."
  type        = string
}

variable "bucket_domain_name" {
  description = "The regional domain name of the bucket behind every path that names no other."
  type        = string
}

variable "ip_sets" {
  description = "The WAF IP sets that may read it, by the name of each one's rule. Null for anyone, at a limited rate."
  type        = map(string)
  default     = null
}

variable "paths" {
  description = "Paths served another way, the first match winning: from a bucket of their own, or asked for every time since they change in place. At most four on the Free plan."
  type = list(object({
    pattern            = string
    bucket_domain_name = optional(string)
    cached             = optional(bool, true)
  }))
  default = []
}

variable "tls_policy" {
  description = "CloudFront's security policy: the oldest TLS a client may speak, and its ciphers."
  type        = string
  default     = "TLSv1.3_2025"
}
