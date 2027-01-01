terraform {
  required_providers {
    azuread = {
      source = "hashicorp/azuread"
    }
  }
}

variable "display_name" {
  type        = string
  description = "`<Platform> <instance>`: what consumers find it by."
}

variable "logo" {
  type        = string
  description = "A PNG, 215x215, under 100 KB."
}

variable "redirect_uris" {
  type        = list(string)
  description = "Public-client redirect URIs: it signs in with PKCE, so has no secret."
}

variable "groups" {
  type        = map(string)
  description = "Object IDs, by display name, of the groups whose direct members may sign in."
}

variable "role" {
  type        = string
  default     = null
  description = "What signing in makes of someone, where the app asks Entra: the value of its `roles` claim."
}

locals {
  # Entra's own, for an app without roles
  role_id = var.role == null ? "00000000-0000-0000-0000-000000000000" : uuidv5("dns", lower("${var.role}.${var.display_name}"))
}

resource "azuread_application" "this" {
  display_name            = var.display_name
  logo_image              = filebase64(var.logo)
  sign_in_audience        = "AzureADMyOrg"
  prevent_duplicate_names = true

  # Object IDs, which no rename changes
  group_membership_claims = ["SecurityGroup"]

  optional_claims {
    id_token {
      name = "groups"
    }
  }

  dynamic "app_role" {
    for_each = var.role[*]

    content {
      id                   = local.role_id
      value                = app_role.value
      display_name         = app_role.value
      description          = "${app_role.value} in ${var.display_name}"
      allowed_member_types = ["User"]
    }
  }

  public_client {
    redirect_uris = var.redirect_uris
  }
}

resource "azuread_service_principal" "this" {
  client_id                    = azuread_application.this.client_id
  app_role_assignment_required = true
}

data "azuread_service_principal" "graph" {
  client_id = "00000003-0000-0000-c000-000000000000"
}

# For everyone, so no user is ever asked to consent, and the tenant can let none
resource "azuread_service_principal_delegated_permission_grant" "this" {
  service_principal_object_id          = azuread_service_principal.this.object_id
  resource_service_principal_object_id = data.azuread_service_principal.graph.object_id
  claim_values                         = ["openid", "profile", "email", "offline_access"]
}

# Gates sign-in as a group's membership changes, with no apply; the groups claim grants
resource "azuread_app_role_assignment" "this" {
  for_each = var.groups

  app_role_id         = local.role_id
  principal_object_id = each.value
  resource_object_id  = azuread_service_principal.this.object_id
}

output "client_id" {
  value = azuread_application.this.client_id
}
