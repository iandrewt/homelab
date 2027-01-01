# What must ring with the NAS, the stores and the tunnel all down, so all of it asks only Grafana Cloud's own metrics.
# Each query gives 1 for what's wrong and 0 for what isn't

locals {
  # An object's team is its namespace's, and Platform's where nobody's named
  of_its_team = join(" ", [
    "* on (cluster, namespace) group_left (team)",
    "label_replace(label_replace(kube_namespace_labels, \"team\", \"platform\", \"\", \"\"), \"team\", \"$1\", \"label_homelab_io_team\", \"(.+)\")",
  ])

  alerts = merge(
    {
      for cluster in keys(local.clusters) : "heartbeat-${cluster}" => {
        title   = "${cluster} has gone quiet"
        team    = "observability"
        level   = "now"
        for     = "5m"
        query   = "absent_over_time(alloy_build_info{cluster=\"${cluster}\"}[5m])"
        summary = "No metrics for ten minutes. The power, the internet, the host, the cluster or `alloy-metrics` is down, and no other alert about it can ring."
      }
    },
    {
      source-down = {
        title   = "A source of metrics can't be read"
        team    = "observability"
        level   = "week"
        for     = "15m"
        query   = "up == bool 0"
        summary = "{{ $labels.job }} at {{ $labels.instance }} doesn't answer `alloy-metrics`, so what's asked of it can't ring."
      }
      nothing-measured = {
        title   = "An alert has nothing to look at"
        team    = "observability"
        level   = "week"
        for     = "1h"
        query   = join(" or ", [for m in distinct(flatten([for a in local.alerts_on_objects : a.needs])) : "label_replace(absent(${m}), \"metric\", \"${replace(m, "\"", "'")}\", \"\", \"\")"])
        summary = "Nothing sends {{ $labels.metric }} any more, so what asks for it can't ring."
      }
    },
    local.alerts_on_objects,
  )

  alerts_on_objects = {
    lookups = {
      title   = "The cluster can't look names up"
      team    = "network"
      level   = "now"
      for     = "5m"
      needs   = ["probe_success{job=\"dns\"}"]
      query   = "probe_success{job=\"dns\"} == bool 0"
      summary = "{{ $labels.instance }} doesn't answer {{ $labels.cluster }}. `recursor` is what every client asks, and the others are the servers behind it."
    }
    public-names = {
      title   = "A public name fails from outside"
      team    = "network"
      level   = "now"
      for     = "10m"
      needs   = ["probe_success{probe!=\"\"}"]
      query   = "max by (job) (probe_success{probe!=\"\"}) == bool 0"
      summary = "{{ $labels.job }} fails from every place that asks."
    }
    backup-failing = {
      title   = "A database's backup fails"
      team    = null
      level   = "week"
      for     = "1h"
      needs   = ["kube_cluster_condition"]
      query   = "(kube_cluster_condition{type=~\"ContinuousArchiving|LastBackupSucceeded\"} == bool 0) ${local.of_its_team}"
      summary = "{{ $labels.namespace }}/{{ $labels.name }} says {{ $labels.type }} is false: docs/databases.md."
    }
    backup-old = {
      title   = "A database's last backup is old"
      team    = null
      level   = "week"
      for     = "15m"
      needs   = ["kube_objectstore_last_successful_backup_time"]
      query   = "(time() - kube_objectstore_last_successful_backup_time > bool 26 * 3600) ${local.of_its_team}"
      summary = "{{ $labels.namespace }}/{{ $labels.name }} last finished a backup over 26 hours ago: docs/databases.md."
    }
    job-failing = {
      title   = "A scheduled job hasn't finished"
      team    = null
      level   = "week"
      for     = "2h"
      needs   = ["kube_cronjob_status_last_schedule_time"]
      query   = "(kube_cronjob_status_last_schedule_time > bool (kube_cronjob_status_last_successful_time or kube_cronjob_created)) ${local.of_its_team}"
      summary = "{{ $labels.namespace }}/{{ $labels.cronjob }} hasn't succeeded since it was last due."
    }
    certificate = {
      title   = "A certificate isn't renewed"
      team    = null
      level   = "week"
      for     = "1h"
      needs   = ["kube_certificate_renewal_time"]
      query   = "(time() - kube_certificate_renewal_time > bool 6 * 3600) ${local.of_its_team}"
      summary = "{{ $labels.namespace }}/{{ $labels.name }} was due for renewal: `kubectl -n {{ $labels.namespace }} describe certificate {{ $labels.name }}`."
    }
    not-applied = {
      title   = "Something isn't applied"
      team    = null
      level   = "week"
      for     = "30m"
      needs   = [for kind in ["externalsecret", "fluxinstance", "helmrelease", "kustomization", "ocirepository", "resourceset"] : "kube_${kind}_condition"]
      query   = "({__name__=~\"kube_(externalsecret|fluxinstance|helmrelease|kustomization|ocirepository|resourceset)_condition\", type=\"Ready\"} == bool 0) ${local.of_its_team}"
      summary = "{{ $labels.kind }} {{ $labels.namespace }}/{{ $labels.name }} isn't ready: `kubectl -n {{ $labels.namespace }} describe {{ $labels.kind }} {{ $labels.name }}`."
    }
    gateway = {
      title   = "A Gateway isn't served"
      team    = "platform"
      level   = "now"
      for     = "10m"
      needs   = ["kube_gateway_condition"]
      query   = "kube_gateway_condition{type=~\"Accepted|Programmed\"} == bool 0"
      summary = "{{ $labels.namespace }}/{{ $labels.name }} isn't {{ $labels.type }}. If it says it's waiting for a controller, restart `cilium-operator`, which starts without Gateways when it can't reach the API."
    }
    node = {
      title   = "A node isn't ready"
      team    = "platform"
      level   = "now"
      for     = "10m"
      needs   = ["kube_node_status_condition"]
      query   = "kube_node_status_condition{condition=\"Ready\", status=\"true\"} == bool 0"
      summary = "{{ $labels.node }} hasn't been ready for ten minutes."
    }
    volume = {
      title   = "A volume is nearly full"
      team    = "platform"
      level   = "now"
      for     = "10m"
      needs   = ["kubelet_volume_stats_available_bytes"]
      query   = "kubelet_volume_stats_available_bytes / kubelet_volume_stats_capacity_bytes < bool 0.1"
      summary = "{{ $labels.namespace }}/{{ $labels.persistentvolumeclaim }} has under a tenth of its space left."
    }
  }
}

resource "grafana_apps_rules_alertrule_v1beta1" "this" {
  for_each = local.alerts

  metadata {
    uid        = each.key
    folder_uid = grafana_folder.this[coalesce(each.value.team, "observability")].uid
  }

  spec {
    title = each.value.title
    for   = each.value.for

    trigger {
      interval = "1m"
    }

    expressions = {
      metrics = {
        datasource_uid      = "grafanacloud-prom"
        relative_time_range = { from = "600s", to = "0s" }
        model               = jsonencode({ refId = "metrics", expr = each.value.query, instant = true, range = false })
      }
      wrong = {
        datasource_uid = "__expr__"
        source         = true
        model = jsonencode({
          refId      = "wrong"
          type       = "threshold"
          expression = "metrics"
          conditions = [{ type = "query", evaluator = { type = "gt", params = [0] } }]
        })
      }
    }

    labels      = merge({ level = each.value.level }, each.value.team == null ? {} : { team = each.value.team })
    annotations = { summary = each.value.summary }

    # Silence is heartbeat's and nothing-measured's to notice
    no_data_state  = "Ok"
    exec_err_state = "Error"
  }

  depends_on = [grafana_apps_notifications_routingtree_v1beta1.this]
}
