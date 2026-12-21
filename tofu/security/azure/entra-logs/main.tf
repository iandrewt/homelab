# Entra's own logs, kept where its operator can't alter them, and mail on what changes the tenant's
# bounds. Entra keeps them 30 days itself, and nothing else holds them

data "onepassword_vault" "security" {
  name = "Security"
}

data "onepassword_item" "alerts" {
  vault = data.onepassword_vault.security.uuid
  title = "Security Mailbox - Alerts"
}

locals {
  location = "australiaeast"
  tags     = { managed-by = "opentofu", layer = "security/azure/entra-logs" }

  categories = [
    "AuditLogs",
    "ManagedIdentitySignInLogs",
    "NonInteractiveUserSignInLogs",
    "ProvisioningLogs",
    "ServicePrincipalSignInLogs",
    "SignInLogs",
  ]
}

resource "azurerm_resource_group" "this" {
  name     = "rg-entra-logs"
  location = local.location
  tags     = local.tags
}

# What the alerts query, for 90 days; the daily cap keeps a flood from billing
resource "azurerm_log_analytics_workspace" "this" {
  name                = "log-entra"
  resource_group_name = azurerm_resource_group.this.name
  location            = local.location
  sku                 = "PerGB2018"
  retention_in_days   = 90
  daily_quota_gb      = 1
  tags                = local.tags
}

# The record no one can alter: a workspace's data can be purged, a locked blob's can't
resource "azurerm_storage_account" "this" {
  name                             = "stentralogstitmuss"
  resource_group_name              = azurerm_resource_group.this.name
  location                         = local.location
  account_tier                     = "Standard"
  account_replication_type         = "LRS"
  min_tls_version                  = "TLS1_2"
  allow_nested_items_to_be_public  = false
  cross_tenant_replication_enabled = false
  tags                             = local.tags

  blob_properties {
    versioning_enabled = true
  }

  # Entra appends to each hour's blob
  immutability_policy {
    state                         = "Locked"
    period_since_creation_in_days = 90
    allow_protected_append_writes = true
  }
}

resource "azurerm_storage_management_policy" "this" {
  storage_account_id = azurerm_storage_account.this.id

  rule {
    name    = "delete-after-year"
    enabled = true

    filters {
      blob_types = ["appendBlob", "blockBlob"]
    }

    actions {
      base_blob {
        delete_after_days_since_creation_greater_than = 365
      }
      version {
        delete_after_days_since_creation = 1
      }
    }
  }
}

resource "azurerm_monitor_aad_diagnostic_setting" "this" {
  name                       = "entra-logs"
  log_analytics_workspace_id = azurerm_log_analytics_workspace.this.id
  storage_account_id         = azurerm_storage_account.this.id

  dynamic "enabled_log" {
    for_each = local.categories
    content {
      category = enabled_log.value
    }
  }
}

resource "azurerm_monitor_action_group" "this" {
  name                = "ag-entra-logs"
  resource_group_name = azurerm_resource_group.this.name
  short_name          = "entra"
  tags                = local.tags

  email_receiver {
    name                    = "alerts"
    email_address           = nonsensitive(data.onepassword_item.alerts.section_map["mailbox"].field_map["address"].value)
    use_common_alert_schema = false
  }
}

locals {
  # Each rule reads what arrived since it last ran, over a window wide enough for Entra's lag
  alerts = {
    # Every person is in some Conditional Access policy's scope but the emergency accounts, so a sign-in
    # none applied to is one of them, or a gap in the policies: either way, someone should know at once
    uncovered-sign-in = {
      severity = 0
      subject  = "Entra: ALERT a sign-in no Conditional Access policy applied to"
      query    = <<-EOT
        SigninLogs
        | where ingestion_time() > ago(15m)
        | where ResultType == "0" and ConditionalAccessStatus == "notApplied"
        | project TimeGenerated, UserPrincipalName, AppDisplayName, IPAddress, Location
      EOT
    }
    # The tenant's bounds: its policies, PIM's settings and who's eligible, a role held outside PIM, a
    # group's owner, and an app's credentials
    bounds-changed = {
      severity = 2
      subject  = "Entra: the tenant's bounds changed"
      query    = <<-EOT
        AuditLogs
        | where ingestion_time() > ago(15m)
        | where Category == "Policy"
            or (LoggedByService == "PIM" and OperationName has_any ("setting", "eligible"))
            or (LoggedByService == "Core Directory" and OperationName in ("Add member to role", "Add owner to group"))
            or OperationName has "Certificates and secrets management"
        | project TimeGenerated, OperationName, LoggedByService, Initiator = coalesce(tostring(InitiatedBy.user.userPrincipalName), tostring(InitiatedBy.app.displayName)), Result
      EOT
    }
  }
}

resource "azurerm_monitor_scheduled_query_rules_alert_v2" "this" {
  for_each = local.alerts

  name                 = each.key
  resource_group_name  = azurerm_resource_group.this.name
  location             = local.location
  scopes               = [azurerm_log_analytics_workspace.this.id]
  severity             = each.value.severity
  evaluation_frequency = "PT15M"
  window_duration      = "PT2H"
  tags                 = local.tags

  criteria {
    query                   = each.value.query
    time_aggregation_method = "Count"
    operator                = "GreaterThan"
    threshold               = 0
  }

  action {
    action_groups = [azurerm_monitor_action_group.this.id]
    email_subject = each.value.subject
  }

  # A new workspace has no such tables until Entra's first logs land
  skip_query_validation = true

  depends_on = [azurerm_monitor_aad_diagnostic_setting.this]
}
