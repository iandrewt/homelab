# People sign in with Entra, and the stack's owner with grafana.com too, which still works with Entra down

data "azuread_client_config" "this" {}

# identity/entra/apps'
data "azuread_application" "grafana" {
  display_name = "Grafana"
}

module "groups" {
  source = "../../modules/entra-groups"

  names = values(module.tenancy.teams)[*].title
}

resource "grafana_sso_settings" "entra" {
  provider_name = "azuread"

  oauth2_settings {
    name                  = "Entra ID"
    client_id             = data.azuread_application.grafana.client_id
    auth_url              = "https://login.microsoftonline.com/${data.azuread_client_config.this.tenant_id}/oauth2/v2.0/authorize"
    token_url             = "https://login.microsoftonline.com/${data.azuread_client_config.this.tenant_id}/oauth2/v2.0/token"
    scopes                = "openid email profile"
    allowed_organizations = data.azuread_client_config.this.tenant_id
    allow_sign_up         = true
    role_attribute_strict = true

    # It has no secret: PKCE proves it's who asked
    use_pkce   = true
    auth_style = "InParams"
    custom     = { client_authentication = "none" }
  }
}
