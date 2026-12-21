# The gallery app. Its SAML certificate, SCIM credentials and provisioning scope, assigned users and
# groups only, are set by hand.
data "azuread_service_principal" "aws" {
  client_id = "63ae04d6-e810-4d36-90d1-45d95b2b8e77"

  # A missing group would be unassigned, and provisioning would delete it from Identity Center
  lifecycle {
    postcondition {
      condition     = length(setsubtract(module.tenancy.aws_groups, keys(module.groups.object_ids))) == 0
      error_message = "Groups directory hasn't made: ${join(", ", setsubtract(module.tenancy.aws_groups, keys(module.groups.object_ids)))}. Apply directory first."
    }
  }
}

module "groups" {
  source = "../../../modules/entra-groups"

  names = module.tenancy.aws_groups
}

locals {
  aws_sp = data.azuread_service_principal.aws.object_id
}

# Provisioning follows a group's assignment, and so does PIM's prompt push of an activation
resource "azuread_app_role_assignment" "aws_group" {
  for_each = module.groups.object_ids

  app_role_id         = one([for r in data.azuread_service_principal.aws.app_roles : r.id if r.display_name == "User"])
  principal_object_id = each.value
  resource_object_id  = local.aws_sp
}

# A group out of provisioning's scope is deleted from Identity Center, entitlements and all
moved {
  from = azuread_app_role_assignment.aws_group["Network Operators"]
  to   = azuread_app_role_assignment.aws_group["Network AWS Operators"]
}

moved {
  from = azuread_app_role_assignment.aws_group["Platform Operators"]
  to   = azuread_app_role_assignment.aws_group["Platform AWS Operators"]
}

data "msgraph_resource" "aws_jobs" {
  url = "servicePrincipals/${local.aws_sp}/synchronization/jobs"
  response_export_values = {
    ids    = "value[].id"
    codes  = "value[].status.code"
    states = "value[].status.lastExecution.state"
  }
}

# The SCIM token's expiry is visible nowhere, so this is how it shows
check "aws_provisioning" {
  assert {
    condition = alltrue([
      for i, code in data.msgraph_resource.aws_jobs.output.codes :
      code == "Active" && data.msgraph_resource.aws_jobs.output.states[i] == "Succeeded"
    ])
    error_message = "AWS IAM Identity Center's provisioning is ${join(", ", data.msgraph_resource.aws_jobs.output.codes)}: if its token has expired, make a new one in Identity Center and save it in Entra."
  }
}

check "aws_signing_certificate" {
  data "msgraph_resource" "aws_signing" {
    url                    = "servicePrincipals/${local.aws_sp}"
    query_parameters       = { "$select" = ["keyCredentials"] }
    response_export_values = { ends = "keyCredentials[?usage == 'Verify'].endDateTime" }
  }

  assert {
    condition     = alltrue([for end in data.msgraph_resource.aws_signing.output.ends : timecmp(end, timeadd(plantimestamp(), "1440h")) > 0])
    error_message = "AWS IAM Identity Center's SAML certificate expires within 60 days: make a new one in Entra and upload it to Identity Center."
  }
}

data "msgraph_resource" "aws_schema" {
  url                    = "servicePrincipals/${local.aws_sp}/synchronization/jobs/${one(data.msgraph_resource.aws_jobs.output.ids)}/schema"
  response_export_values = { all = "@" }
}

locals {
  # PUT whole: what was read, with the scope and the mappings replaced
  aws_schema = data.msgraph_resource.aws_schema.output.all

  aws_scope = {
    # Members, not guests, whatever group they're in: userType can't be a scoping attribute
    User = [{
      name    = "Members"
      clauses = [{ operatorName = "NOT REGEX MATCH", sourceOperandName = "userPrincipalName", targetOperand = { values = ["#EXT#"] } }]
    }]
    Group = []
  }

  # Nothing in AWS reads the rest, and it would be personal data copied out
  aws_user_attributes = ["userName", "active", "displayName", "name.givenName", "name.familyName", "emails[type eq \"work\"].value", "externalId"]
}

# A new scope starts a full sync, which disables whoever falls outside it
resource "msgraph_update_resource" "aws_schema" {
  url           = data.msgraph_resource.aws_schema.url
  update_method = "PUT"
  depends_on    = [azuread_app_role_assignment.aws_group]
  body = {
    directories = [
      for d in local.aws_schema.directories : merge(d, {
        objects = [
          # No directory extension: nothing scopes or maps by one
          for o in d.objects : merge(o, { attributes = [for a in o.attributes : a if !startswith(a.name, "extension_")] })
        ]
      })
    ]
    synchronizationRules = [
      for r in local.aws_schema.synchronizationRules : merge(r, {
        objectMappings = [
          for m in r.objectMappings : merge(m, {
            scope = merge(m.scope, { groups = try(local.aws_scope[m.sourceObjectName], m.scope.groups) })
            attributeMappings = [
              for a in m.attributeMappings : a
              if m.sourceObjectName != "User" || contains(local.aws_user_attributes, a.targetAttributeName)
            ]
          })
        ]
      })
    ]
  }
}

locals {
  # As the gallery app ships them
  aws_user_claims = { givenname = "givenname", surname = "surname", emailaddress = "mail", name = "userprincipalname" }
}

# The gallery app's claims, PUT whole since the policy is one object
resource "msgraph_update_resource" "aws_claims" {
  url           = "servicePrincipals/${local.aws_sp}/claimsPolicy"
  api_version   = "beta"
  update_method = "PUT"
  body = {
    includeBasicClaimSet         = true
    includeApplicationIdInIssuer = false
    claims = concat(
      [{
        "@odata.type" = "#microsoft.graph.samlNameIdClaim"
        nameIdFormat  = "emailAddress"
        configurations = [{
          attribute       = { "@odata.type" = "#microsoft.graph.sourcedAttribute", id = "userprincipalname", isExtensionAttribute = false, source = "user" }
          condition       = null
          transformations = []
        }]
      }],
      [
        for claim, source in local.aws_user_claims : {
          "@odata.type" = "#microsoft.graph.customClaim"
          name          = claim
          namespace     = "http://schemas.xmlsoap.org/ws/2005/05/identity/claims"
          tokenFormat   = ["saml"]
          configurations = [{
            attribute       = { "@odata.type" = "#microsoft.graph.sourcedAttribute", id = source, isExtensionAttribute = false, source = "user" }
            condition       = null
            transformations = []
          }]
        }
      ],
    )
  }
}
