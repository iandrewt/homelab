# Azure's month, seats included. On the billing profile, since Cost Management leaves management groups
# out of a Microsoft Customer Agreement

data "onepassword_vault" "security" {
  name = "Security"
}

data "onepassword_item" "alerts" {
  vault = data.onepassword_vault.security.uuid
  title = "Security Mailbox - Alerts"
}

data "azapi_resource_list" "accounts" {
  type                   = "Microsoft.Billing/billingAccounts@2024-04-01"
  parent_id              = "/"
  response_export_values = { ids = "value[?properties.accountType=='Business' && properties.accountStatus=='Active'].id" }
}

data "azapi_resource_list" "profiles" {
  type                   = "Microsoft.Billing/billingAccounts/billingProfiles@2024-04-01"
  parent_id              = one(data.azapi_resource_list.accounts.output.ids)
  response_export_values = { ids = "value[?properties.status=='Active'].id" }
}

resource "azapi_resource" "budget" {
  type      = "Microsoft.Consumption/budgets@2024-08-01"
  name      = "Organisation"
  parent_id = one(data.azapi_resource_list.profiles.output.ids)

  body = {
    properties = {
      category  = "Cost"
      amount    = 60 # AUD, the profile's currency
      timeGrain = "Monthly"
      timePeriod = {
        startDate = "2026-12-01T00:00:00Z"
        endDate   = "2036-12-01T00:00:00Z"
      }
      notifications = {
        for type in ["Actual", "Forecasted"] : type => {
          enabled       = true
          operator      = "GreaterThan"
          threshold     = 100
          thresholdType = type
          contactEmails = [nonsensitive(data.onepassword_item.alerts.section_map["mailbox"].field_map["address"].value)]
        }
      }
    }
  }
}
