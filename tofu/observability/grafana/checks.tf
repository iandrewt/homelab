# What the public sees, asked from outside

resource "grafana_cloud_access_policy" "checks" {
  provider = grafana.cloud

  region       = data.grafana_cloud_stack.this.region_slug
  name         = "synthetic-monitoring"
  display_name = "Synthetic Monitoring's results"
  scopes       = ["metrics:write", "logs:write", "traces:write", "stacks:read"]

  realm {
    type       = "stack"
    identifier = data.grafana_cloud_stack.this.id
  }
}

resource "grafana_cloud_access_policy_token" "checks" {
  provider = grafana.cloud

  region           = data.grafana_cloud_stack.this.region_slug
  access_policy_id = grafana_cloud_access_policy.checks.policy_id
  name             = "synthetic-monitoring"
}

resource "grafana_synthetic_monitoring_installation" "this" {
  provider = grafana.cloud

  stack_id              = data.grafana_cloud_stack.this.id
  metrics_publisher_key = grafana_cloud_access_policy_token.checks.token
}

data "grafana_synthetic_monitoring_probes" "this" {
  provider = grafana.checks

  depends_on = [grafana_synthetic_monitoring_installation.this]
}

locals {
  # The free plan runs 100,000 a month, and each of these is 17,000
  frequency = 300000
  probes    = [for name in ["Sydney", "Singapore"] : data.grafana_synthetic_monitoring_probes.this.probes[name]]
}

# Google's resolver validates, so broken signatures fail it too
resource "grafana_synthetic_monitoring_check" "dns" {
  provider = grafana.checks
  for_each = toset(["titmuss.au", "titmuss.zone"])

  job       = "${each.key}'s DNS"
  target    = each.key
  probes    = local.probes
  frequency = local.frequency

  settings {
    dns {
      server        = "8.8.8.8"
      record_type   = "SOA"
      valid_r_codes = ["NOERROR"]
    }
  }
}

# AWS can't check a cluster's tokens without it
resource "grafana_synthetic_monitoring_check" "issuer" {
  provider = grafana.checks
  for_each = local.clusters

  job       = "${each.key}'s issuer"
  target    = "https://oidc.titmuss.au/kubernetes/${each.key}/.well-known/openid-configuration"
  probes    = local.probes
  frequency = local.frequency

  settings {
    http {
      fail_if_not_ssl = true
    }
  }
}
