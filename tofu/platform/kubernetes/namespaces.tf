# What the namespaces component makes for each team. A null here would crash flux-operator

locals {
  namespaces = [
    for name, n in try(local.cluster.namespaces, {}) : {
      name    = name
      team    = n.team
      cpu     = tostring(try(n.cpu, 2))
      memory  = try(n.memory, "8Gi")
      storage = try(n.storage, "20Gi")
      gateway = try(n.gateway, false)
      egress  = [for host, ports in try(n.egress, {}) : { host = host, ports = ports }]
      ingress = [
        for exposure, ports in try(n.ingress, {}) : {
          exposure = exposure
          ports    = [for p in ports : { port = p.port, protocol = try(p.protocol, "TCP") }]
        }
      ]
      backups = [
        for to in try(n.backups, []) : to == "aws" ? {
          to         = to
          path       = "s3://${local.aws_backups}/${local.name}/${name}"
          endpoint   = "https://s3.ap-southeast-2.amazonaws.com"
          addressing = "virtual"
          region     = "ap-southeast-2"
          role       = "arn:aws:iam::${data.aws_caller_identity.kubernetes.account_id}:role/postgres-backups-${local.name}-${name}"
          hosts      = ["sts.ap-southeast-2.amazonaws.com", "${local.aws_backups}.s3.ap-southeast-2.amazonaws.com"]
          } : {
          to         = to
          path       = "s3://${local.name}-${name}/postgres"
          endpoint   = local.nas[to].endpoint
          addressing = "path"
          region     = local.nas[to].region
          role       = ""
          hosts      = [trimprefix(local.nas[to].endpoint, "https://")]
        }
      ]
    }
  ]

  aws_backups = "postgres-${data.aws_caller_identity.kubernetes.account_id}-ap-southeast-2-an"
  nas         = { for f in fileset("${path.module}/../storage/nas", "*.yaml") : trimsuffix(f, ".yaml") => yamldecode(file("${path.module}/../storage/nas/${f}")).s3 }
}
