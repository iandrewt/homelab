# The stack, and who may write to it. alerts.tf says what rings, and teams.tf whom

locals {
  clusters = {
    for name, c in {
      for f in fileset("${path.module}/../../platform/kubernetes/clusters", "*.yaml") :
      trimsuffix(f, ".yaml") => yamldecode(file("${path.module}/../../platform/kubernetes/clusters/${f}"))
    } : name => c if can(c.namespaces.telemetry)
  }

  # Raised to replace every cluster's token
  metrics_token = 1
}

data "grafana_cloud_stack" "this" {
  provider = grafana.cloud

  slug = "iandrewt"
}

resource "grafana_cloud_stack_service_account" "tofu" {
  provider = grafana.cloud

  stack_slug = data.grafana_cloud_stack.this.slug
  name       = "OpenTofu"
  role       = "Admin"
}

resource "grafana_cloud_stack_service_account_token" "tofu" {
  provider = grafana.cloud

  stack_slug         = data.grafana_cloud_stack.this.slug
  name               = "OpenTofu"
  service_account_id = grafana_cloud_stack_service_account.tofu.id
}

resource "grafana_cloud_access_policy" "metrics" {
  provider = grafana.cloud
  for_each = local.clusters

  region       = data.grafana_cloud_stack.this.region_slug
  name         = "${each.key}-metrics"
  display_name = "${each.key}'s metrics"
  scopes       = ["metrics:write"]

  realm {
    type       = "stack"
    identifier = data.grafana_cloud_stack.this.id
  }
}

resource "grafana_cloud_access_policy_token" "metrics" {
  provider = grafana.cloud
  for_each = local.clusters

  region           = data.grafana_cloud_stack.this.region_slug
  access_policy_id = grafana_cloud_access_policy.metrics[each.key].policy_id
  name             = "${each.key}-metrics-${local.metrics_token}"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_ssm_parameter" "metrics" {
  for_each = local.clusters

  name        = "/${each.key}/observability/grafana-cloud-metrics"
  description = "Where Grafana Cloud takes metrics, and a token that can only send them"
  type        = "SecureString"
  key_id      = "alias/cluster-secrets"
  value_wo = jsonencode({
    url      = data.grafana_cloud_stack.this.prometheus_remote_write_endpoint
    username = tostring(data.grafana_cloud_stack.this.prometheus_user_id)
    password = grafana_cloud_access_policy_token.metrics[each.key].token
  })
  value_wo_version = local.metrics_token
}

# The name each cluster's file must let its collector reach
output "metrics_host" {
  value = regex("^https://([^/]+)", data.grafana_cloud_stack.this.prometheus_remote_write_endpoint)[0]
}
