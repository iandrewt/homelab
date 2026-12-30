locals {
  # What the namespaces component makes for each team. A null here would crash flux-operator
  namespaces = [
    for name, n in try(local.cluster.namespaces, {}) : {
      name    = name
      team    = n.team
      cpu     = tostring(try(n.cpu, 2))
      memory  = try(n.memory, "4Gi")
      storage = try(n.storage, "20Gi")
      egress  = [for host, ports in try(n.egress, {}) : { host = host, ports = ports }]
      ingress = [
        for exposure, ports in try(n.ingress, {}) : {
          exposure = exposure
          ports    = [for p in ports : { port = p.port, protocol = try(p.protocol, "TCP") }]
        }
      ]
    }
  ]
}
