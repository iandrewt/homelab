data "kubernetes_config_map_v1" "ca" {
  metadata {
    name      = "kube-root-ca.crt"
    namespace = "kube-system"
  }

  depends_on = [module.talos]
}

output "kubeconfig" {
  description = "For anyone who may sign in: it holds no secret, and asks Entra who they are, through kubelogin."
  value = yamlencode({
    apiVersion      = "v1"
    kind            = "Config"
    current-context = local.name
    contexts        = [{ name = local.name, context = { cluster = local.name, user = local.name } }]
    clusters = [{
      name = local.name
      cluster = {
        server                     = "https://${local.api.ipv6.dns_name}:6443"
        certificate-authority-data = base64encode(data.kubernetes_config_map_v1.ca.data["ca.crt"])
      }
    }]
    users = [{
      name = local.name
      user = {
        exec = {
          apiVersion      = "client.authentication.k8s.io/v1"
          interactiveMode = "IfAvailable"
          command         = "kubectl"
          args = [
            "oidc-login",
            "get-token",
            "--oidc-issuer-url=https://login.microsoftonline.com/${data.azuread_client_config.this.tenant_id}/v2.0",
            "--oidc-client-id=${data.azuread_application.this.client_id}",
            "--oidc-extra-scope=profile",
          ]
        }
      }
    }]
  })
}
