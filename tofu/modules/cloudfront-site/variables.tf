variable "name" {
  description = "What its web ACL and origin access control are named."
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
  description = "The bucket's regional domain name."
  type        = string
}

variable "ip_sets" {
  description = "The WAF IP sets that may read it, by the name of each one's rule. Null for anyone, at a limited rate."
  type        = map(string)
  default     = null
}

variable "uncached_paths" {
  description = "Paths that change in place, which CloudFront asks the bucket for every time: at most four on the Free plan."
  type        = list(string)
  default     = []
}
