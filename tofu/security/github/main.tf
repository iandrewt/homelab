locals {
  repository = "homelab"

  # GitHub Actions' own app, so a check of the same name from anything else doesn't count
  actions_app = 15368
  # ci.yml's jobs, which run on every pull request
  required_checks = ["tests", "tofu fmt + validate", "kubernetes", "yamllint", "ansible-lint", "homelab.linux on each OS family"]

  # A personal repository's admin: you
  admin = { actor_type = "RepositoryRole", actor_id = 5 }

  release_tags = ["refs/tags/image/**", "refs/tags/extension/**", "refs/tags/fleet/**"]

  # Each limited to main
  environments = [
    "tofu-plan-org", "tofu-apply-org",
    "tofu-plan-network", "tofu-apply-network",
    "tofu-plan-platform", "tofu-apply-platform",
  ]

  # Each taken only by its kind's tags: a release signs once activated, and its promotion waits for you first
  releases = {
    "image-release"     = { tag = "image/*/*", reviewed = false }
    "image-promote"     = { tag = "image/*/*", reviewed = true }
    "extension-release" = { tag = "extension/*/*", reviewed = false }
    "extension-promote" = { tag = "extension/*/*", reviewed = true }
  }
}

module "github" {
  source = "../../modules/github"
}

# What every commit on main is, whoever pushes it, with no one exempt
resource "github_repository_ruleset" "main" {
  name        = "main"
  repository  = local.repository
  target      = "branch"
  enforcement = "active"

  conditions {
    ref_name {
      include = ["~DEFAULT_BRANCH"]
      exclude = []
    }
  }

  rules {
    deletion                = true
    non_fast_forward        = true
    required_linear_history = true
    required_signatures     = true

    # A fast-forward keeps a pull request's commits, so their checks are already there
    required_status_checks {
      dynamic "required_check" {
        for_each = local.required_checks

        content {
          context        = required_check.value
          integration_id = local.actions_app
        }
      }
    }
  }
}

# Who may push to main at all. Its own ruleset, since an exemption covers every rule in one
resource "github_repository_ruleset" "main_writers" {
  name        = "main writers"
  repository  = local.repository
  target      = "branch"
  enforcement = "active"

  conditions {
    ref_name {
      include = ["~DEFAULT_BRANCH"]
      exclude = []
    }
  }

  rules {
    update = true
  }

  bypass_actors {
    actor_type  = local.admin.actor_type
    actor_id    = local.admin.actor_id
    bypass_mode = "always"
  }
}

# A release is its tag: what it names never moves, and nothing removes it
resource "github_repository_ruleset" "release_tags" {
  name        = "release tags"
  repository  = local.repository
  target      = "tag"
  enforcement = "active"

  conditions {
    ref_name {
      include = local.release_tags
      exclude = []
    }
  }

  rules {
    deletion         = true
    non_fast_forward = true
    update           = true
  }
}

resource "github_repository_ruleset" "release_taggers" {
  name        = "release taggers"
  repository  = local.repository
  target      = "tag"
  enforcement = "active"

  conditions {
    ref_name {
      include = local.release_tags
      exclude = []
    }
  }

  rules {
    creation = true
  }

  bypass_actors {
    actor_type  = local.admin.actor_type
    actor_id    = local.admin.actor_id
    bypass_mode = "always"
  }
}

resource "github_actions_repository_permissions" "this" {
  repository           = local.repository
  enabled              = true
  allowed_actions      = "all"
  sha_pinning_required = true
}

# One switch lets GITHUB_TOKEN create and approve pull requests: trains.yml and snapshot.yml open theirs,
# and no ruleset needs an approval, so approving gates nothing
resource "github_workflow_repository_permissions" "this" {
  repository                       = local.repository
  default_workflow_permissions     = "read"
  can_approve_pull_request_reviews = true
}

# An admin's session can't take a deployment past its branch or its reviewers either
resource "github_repository_environment" "tofu" {
  for_each = toset(local.environments)

  repository        = local.repository
  environment       = each.key
  can_admins_bypass = false

  deployment_branch_policy {
    protected_branches     = false
    custom_branch_policies = true
  }
}

resource "github_repository_environment_deployment_policy" "tofu" {
  for_each = github_repository_environment.tofu

  repository     = local.repository
  environment    = each.value.environment
  branch_pattern = "main"
}

# A pull request's plan, at its merge ref: open to any, since what it may become is the trusts', by
# the workflow file at a pull request's ref and who ran it
resource "github_repository_environment" "pull_requests" {
  repository        = local.repository
  environment       = module.github.pull_requests.environment
  can_admins_bypass = false
}

resource "github_repository_environment" "release" {
  for_each = local.releases

  repository        = local.repository
  environment       = each.key
  can_admins_bypass = false

  dynamic "reviewers" {
    for_each = each.value.reviewed ? [module.github.operator] : []
    content {
      users = [tonumber(reviewers.value)]
    }
  }

  deployment_branch_policy {
    protected_branches     = false
    custom_branch_policies = true
  }
}

resource "github_repository_environment_deployment_policy" "release" {
  for_each = github_repository_environment.release

  repository  = local.repository
  environment = each.value.environment
  tag_pattern = local.releases[each.key].tag
}
