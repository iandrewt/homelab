# What a role trusting GitHub's issuer names: by GitHub's immutable IDs, never names

output "repository" {
  description = "The repository, as its immutable subject claim names it, the owner and repository by ID too."
  value       = "iandrewt@12795256/homelab@1394808425"
}

output "repository_id" {
  description = "The repository's immutable ID, as GitHub's repository_id claim gives it."
  value       = "1394808425"
}

output "workflows" {
  description = "Where the repository's workflows are, as a job_workflow_ref names them."
  value       = "iandrewt/homelab/.github/workflows"
}

output "workflow" {
  description = "The one workflow file that may plan or apply, on main."
  value       = "iandrewt/homelab/.github/workflows/tofu.yml@refs/heads/main"
}

output "pull_requests" {
  description = "The same file at any pull request's merge ref, and the subject a pull_request run carries: the pull request's copy, so only who ran it is pinned."
  value       = { workflow = "iandrewt/homelab/.github/workflows/tofu.yml@refs/pull/*/merge", subject = "repo:iandrewt@12795256/homelab@1394808425:pull_request" }
}

output "release_workflow" {
  description = "The one workflow file that may sign, at a tag: the release environments say which."
  value       = "iandrewt/homelab/.github/workflows/images.yml@refs/tags/*"
}

output "operator" {
  description = "The one person whose runs may apply: the repository's owner."
  value       = "12795256"
}

output "planners" {
  description = "Whose runs may plan: the operator, and Dependabot's, so a provider bump is planned."
  value       = ["12795256", "49699333"]
}
