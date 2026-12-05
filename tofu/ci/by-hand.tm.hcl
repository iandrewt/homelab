# For a layer only a person applies, whose plan may be public: CI prints it and keeps no plan, so the
# apply job never sees it. A subtree imports it

script "plan" {
  description = "Plans the stack and prints it, keeping no plan"
  job {
    commands = [
      ["tofu", "init", "-input=false", "-no-color"],
      ["bash", "-c", <<-EOT
        set -eo pipefail
        tofu plan -input=false -no-color -lock-timeout=5m -out=tfplan
        if tofu show -json tfplan | jq -e '[.resource_changes[]? | select(.change.actions != ["no-op"])] | length > 0' >/dev/null; then
          { echo "### ${terramate.stack.name}: applied by hand"; echo '```'; tofu show -no-color tfplan; echo '```'; } >> "$${GITHUB_STEP_SUMMARY:-/dev/stdout}"
        fi
        rm tfplan
      EOT
      ],
    ]
  }
}

script "apply" {
  description = "Applied by hand"
  job {
    commands = [["echo", "${terramate.stack.name} is applied by hand, as a person's bootstrap"]]
  }
}
