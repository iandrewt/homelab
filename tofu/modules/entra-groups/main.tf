terraform {
  required_providers {
    azuread = {
      source = "hashicorp/azuread"
    }
  }
}

variable "names" {
  type        = set(string)
  description = "Groups to find, by display name. One that doesn't exist yet is left out."
}

# By name: read through directory's resources, it would wait for apply whenever one changes
data "azuread_groups" "this" {
  display_names    = var.names
  security_enabled = true
  ignore_missing   = true
}

output "object_ids" {
  description = "Each group that exists, by display name."
  value       = { for g in data.azuread_groups.this.groups : g.display_name => g.object_id }
}
