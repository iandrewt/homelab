# A new account has no TofuPlan to plan it as until this applies there by hand, as bootstrap: until
# then CI plans none of it, rather than failing the run that makes the account. Every resource is
# keyed by its account first, so the plan says which accounts its activation needs
script "plan" {
  description = "Plans the stack into tfplan, once every account in the catalogue has a plan profile, and lists the accounts it changes"
  job {
    commands = [
      ["bash", "-c", <<-EOT
        set -eo pipefail
        profiles=$(aws configure list-profiles)
        for f in ../accounts/*.yaml; do
          slug=$(basename "$f" .yaml)
          if ! grep -qx "homelab-$slug-plan" <<< "$profiles"; then
            echo "::warning title=${terramate.stack.name}::Waits for its first apply in $slug, by hand"
            exit 0
          fi
        done
        tofu init -input=false -no-color
        tofu plan -input=false -no-color -lock-timeout=5m -out=tfplan
        tofu show -json tfplan | jq -r '.resource_changes[]? | select(.change.actions != ["no-op"])
          | .address | capture("\\[\"(?<account>[^\"/]+)").account' | sort -u > tfplan.accounts
      EOT
      ],
    ]
  }
}

script "apply" {
  description = "Applies the stack's tfplan, if it was planned"
  job {
    commands = [
      ["bash", "-c", <<-EOT
        set -eo pipefail
        if [[ -f tfplan ]]; then
          tofu init -input=false -no-color
          tofu apply -input=false -no-color tfplan
        fi
      EOT
      ],
    ]
  }
}
