# An alert goes to a team, never a person: whoever's in it, by the rules each sets in Grafana's app. `now` takes their
# important rules, and anything else their default ones

resource "grafana_team" "this" {
  for_each = module.tenancy.teams

  name = each.value.title

  # Its group's members, as each signs in
  team_sync {
    groups = [module.groups.object_ids[each.value.title]]
  }
}

resource "grafana_folder" "this" {
  for_each = module.tenancy.teams

  uid   = each.key
  title = each.value.title
}

data "grafana_oncall_team" "this" {
  for_each = module.tenancy.teams

  name = grafana_team.this[each.key].name
}

locals {
  chains = merge([
    for team, t in module.tenancy.teams : {
      for level, important in { now = true, week = false } : "${team}-${level}" => {
        team                        = team, title = "${t.title}, ${level == "now" ? "now" : "this week"}", important = important
      }
    }
  ]...)
}

resource "grafana_oncall_escalation_chain" "this" {
  for_each = local.chains

  name    = each.value.title
  team_id = data.grafana_oncall_team.this[each.value.team].id
}

resource "grafana_oncall_escalation" "notify" {
  for_each = local.chains

  escalation_chain_id    = grafana_oncall_escalation_chain.this[each.key].id
  position               = 0
  type                   = "notify_team_members"
  notify_to_team_members = data.grafana_oncall_team.this[each.value.team].id
  important              = each.value.important
}

# What's urgent rings again until someone takes it
resource "grafana_oncall_escalation" "wait" {
  for_each = { for name, c in local.chains : name => c if c.important }

  escalation_chain_id = grafana_oncall_escalation.notify[each.key].escalation_chain_id
  position            = 1
  type                = "wait"
  duration            = 900
}

resource "grafana_oncall_escalation" "repeat" {
  for_each = { for name, c in local.chains : name => c if c.important }

  escalation_chain_id = grafana_oncall_escalation.wait[each.key].escalation_chain_id
  position            = 2
  type                = "repeat_escalation"
}

resource "grafana_oncall_integration" "this" {
  for_each = module.tenancy.teams

  name    = each.value.title
  type    = "grafana_alerting"
  team_id = data.grafana_oncall_team.this[each.key].id

  default_route {
    escalation_chain_id = grafana_oncall_escalation_chain.this["${each.key}-week"].id
  }
}

resource "grafana_oncall_route" "now" {
  for_each = module.tenancy.teams

  integration_id      = grafana_oncall_integration.this[each.key].id
  escalation_chain_id = grafana_oncall_escalation_chain.this["${each.key}-now"].id
  position            = 0
  routing_type        = "jinja2"
  routing_regex       = "{{ payload.commonLabels.level == 'now' }}"
}

resource "grafana_apps_notifications_receiver_v1beta1" "this" {
  for_each = module.tenancy.teams

  metadata {
    uid = each.key
  }

  spec {
    title = each.value.title

    oncall_v1 {
      uid = "${each.key}-oncall"
      url = grafana_oncall_integration.this[each.key].link
    }
  }
}

# Every stack has one. Reading it needs the token, so a new stack's first apply is -target'd at that
import {
  to = grafana_apps_notifications_routingtree_v1beta1.this
  id = "default"
}

resource "grafana_apps_notifications_routingtree_v1beta1" "this" {
  metadata {
    uid = "default"
  }

  spec {
    defaults {
      receiver        = grafana_apps_notifications_receiver_v1beta1.this["observability"].spec.title
      group_by        = ["alertname", "team", "level"]
      group_wait      = "30s"
      group_interval  = "5m"
      repeat_interval = "24h"
    }

    # Every rule fails at once when Grafana Cloud's metrics do, which is one thing to know and no other team's to fix
    routes {
      receiver = grafana_apps_notifications_receiver_v1beta1.this["observability"].spec.title
      group_by = ["alertname"]
      matchers = [{ type = "=", label = "alertname", value = "DatasourceError" }]
    }

    dynamic "routes" {
      for_each = module.tenancy.teams

      content {
        receiver = grafana_apps_notifications_receiver_v1beta1.this[routes.key].spec.title
        matchers = [{ type = "=", label = "team", value = routes.key }]
      }
    }
  }
}
