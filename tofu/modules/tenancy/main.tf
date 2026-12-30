locals {
  dir   = "${path.module}/../../identity/tenancy/teams"
  teams = { for f in fileset(local.dir, "*.yaml") : trimsuffix(f, ".yaml") => yamldecode(file("${local.dir}/${f}")) }

  accounts_dir = "${path.module}/../../platform/aws/accounts"
  accounts     = [for f in fileset(local.accounts_dir, "*.yaml") : yamldecode(file("${local.accounts_dir}/${f}"))]
  cells_dir    = "${path.module}/../../platform/proxmox/clusters"
  cells        = [for f in fileset(local.cells_dir, "*.yaml") : yamldecode(file("${local.cells_dir}/${f}"))]
  clusters_dir = "${path.module}/../../platform/kubernetes/clusters"
  clusters     = [for f in fileset(local.clusters_dir, "*.yaml") : yamldecode(file("${local.clusters_dir}/${f}"))]

  # A team elevates only where it has something to elevate to: Operator in an account of its own in the
  # team tier or the lab, a cell it's a tenant of, or owns, and a cluster it has a namespace in, or runs
  elevates = {
    aws     = toset([for a in local.accounts : a.owner if a.tier == "team" || a.organizational_unit == "Sandbox"])
    proxmox = toset(concat(flatten([for c in local.cells : keys(c.tenants)]), length(local.cells) > 0 ? ["platform"] : []))
    kubernetes = toset(concat(
      flatten([for c in local.clusters : [for n in values(try(c.namespaces, {})) : n.team]]),
      length(local.clusters) > 0 ? ["platform"] : [],
    ))
  }
  platforms = { aws = "AWS", kubernetes = "Kubernetes", proxmox = "Proxmox" }
  operators = {
    for platform, teams in local.elevates : platform => {
      for team in teams : team => "${local.teams[team].title} ${local.platforms[platform]} Operators"
    }
  }
}

output "teams" {
  description = "Every team in the catalog, by name."
  value       = local.teams

  # Copied out of the repo, it would find no teams, and plan every team's resources away
  precondition {
    condition     = length(local.teams) > 0
    error_message = "No teams found in ${local.dir}."
  }
}

output "operators" {
  description = "Each platform's elevation groups, by team: whom PIM makes its members for an hour, there alone."
  value       = local.operators
}

output "aws_groups" {
  description = "The groups Identity Center knows, by display name: Administrators, every team's, and its AWS operators."
  value       = concat(["Administrators"], [for team in local.teams : team.title], values(local.operators.aws))
}

output "groups" {
  description = "Every Entra group, by display name: Administrators, each team's own, its operators on each platform it elevates on, and Cloudflare Travel."
  value = merge(
    {
      Administrators      = "Administers everything."
      "Cloudflare Travel" = "Sends everything through Cloudflare while away from home."
    },
    { for team in local.teams : team.title => team.comment },
    merge([
      for platform, groups in local.operators : {
        for team, name in groups : name => "The ${local.teams[team].title} team's ${local.platforms[platform]} operators, while elevated."
      }
    ]...),
  )

  # A team of that name would be merged into it, with every grant Administrators has
  precondition {
    condition     = !contains([for team in local.teams : team.title], "Administrators")
    error_message = "No team may be titled Administrators."
  }
}
