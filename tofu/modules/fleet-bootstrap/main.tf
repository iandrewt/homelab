terraform {
  required_providers {
    kubernetes = {
      source = "hashicorp/kubernetes"
    }
  }
}

variable "instance" {
  type        = string
  description = "The FluxInstance."
}

variable "operator" {
  type        = string
  description = "flux-operator's release: an OCIRepository, then its HelmRelease."
}

variable "charts" {
  type = list(object({
    release = string
    adopt   = string
  }))
  description = "Prerequisite charts in install order, each an OCIRepository then its HelmRelease; `adopt` is the DaemonSet Flux takes over."
}

variable "chart_values" {
  type        = map(string)
  default     = {}
  description = "YAML merged over a prerequisite chart's values, by release name: what the HelmRelease takes from a Secret."
}

variable "manifests" {
  type        = list(string)
  description = "Prerequisite manifests."
}

variable "secrets" {
  type = map(object({
    type = optional(string, "Opaque")
    data = map(string)
  }))
  description = "Secrets in flux-system, by name."
}

variable "runtime_info" {
  type        = map(string)
  description = "The data of flux-runtime-info, which Flux substitutes."
}

variable "revision" {
  type        = number
  default     = 1
  description = "Bump to run the bootstrap again."
}

# Flux keeps all of this once it's running, so the Job sees the ring's files again only when it has
# another reason to run: older ones would bring back what the ring has since dropped
resource "terraform_data" "files" {
  # Not secret, but thousands of lines in a plan
  input = sensitive({
    instance  = templatestring(var.instance, var.runtime_info)
    operator  = templatestring(var.operator, var.runtime_info)
    charts    = [for c in var.charts : { release = templatestring(c.release, var.runtime_info), adopt = c.adopt }]
    manifests = [for m in var.manifests : templatestring(m, var.runtime_info)]
  })

  triggers_replace = {
    revision = var.revision
    module   = filesha256("${path.module}/main.tf")
    secrets  = nonsensitive(sha256(jsonencode([var.secrets, var.chart_values])))
  }

  lifecycle {
    ignore_changes = [input]
  }
}

locals {
  files = terraform_data.files.output

  operator = {
    for d in split("\n---\n", local.files.operator) : yamldecode(d).kind => yamldecode(d).spec
  }

  charts = [
    for c in local.files.charts : merge(
      { for d in split("\n---\n", c.release) : yamldecode(d).kind => yamldecode(d) },
      { adopt = c.adopt },
    )
  ]
}

# Its Job runs on the host network, before there is a CNI
resource "kubernetes_namespace_v1" "bootstrap" {
  metadata {
    name   = "flux-operator-bootstrap"
    labels = { "pod-security.kubernetes.io/enforce" = "privileged" }
  }
}

module "flux" {
  source  = "controlplaneio-fluxcd/flux-operator-bootstrap/kubernetes"
  version = "0.11.0"

  bootstrap_namespace        = kubernetes_namespace_v1.bootstrap.metadata[0].name
  create_bootstrap_namespace = false

  revision = var.revision

  gitops_resources = {
    instance_yaml = local.files.instance

    operator_chart = {
      repository  = trimprefix(local.operator.OCIRepository.url, "oci://")
      version     = local.operator.OCIRepository.ref.tag
      values_yaml = yamlencode(try(local.operator.HelmRelease.values, {}))
    }

    prerequisites = {
      yamls = local.files.manifests
      charts = [
        for c in local.charts : {
          name             = c.HelmRelease.spec.releaseName
          repository       = trimprefix(c.OCIRepository.spec.url, "oci://")
          namespace        = try(c.HelmRelease.spec.targetNamespace, c.HelmRelease.metadata.namespace)
          create_namespace = false
          version          = c.OCIRepository.spec.ref.tag
          values_yaml = yamlencode(merge(
            try(c.HelmRelease.spec.values, {}),
            yamldecode(lookup(var.chart_values, c.HelmRelease.spec.releaseName, "{}")),
          ))
          flux_adoption_check = { resource = "daemonset", api_group = "apps", name = c.adopt, namespace = try(c.HelmRelease.spec.targetNamespace, c.HelmRelease.metadata.namespace) }
        }
      ]
    }
  }

  managed_resources = {
    secrets_yaml = join("\n---\n", [
      for name, secret in var.secrets : yamlencode({
        apiVersion = "v1"
        kind       = "Secret"
        metadata   = { name = name }
        type       = secret.type
        stringData = secret.data
      })
    ])
  }

  job = {
    host_network = true
    tolerations  = [{ operator = "Exists" }]
    env = {
      KUBERNETES_SERVICE_HOST = "localhost"
      KUBERNETES_SERVICE_PORT = "7445"
    }
  }
}

# After the Job, which makes the namespace; Flux waits for it
resource "kubernetes_config_map_v1" "runtime_info" {
  metadata {
    name      = "flux-runtime-info"
    namespace = "flux-system"
    labels    = { "reconcile.fluxcd.io/watch" = "Enabled" }
  }

  data = var.runtime_info

  depends_on = [module.flux]
}
