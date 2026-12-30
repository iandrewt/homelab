output "kubernetes" {
  description = "An admin client, minted per run."
  value       = ephemeral.talos_cluster_kubeconfig.admin.kubernetes_client_configuration
  ephemeral   = true
}

output "ready" {
  description = "Unknown until the cluster first answers, and true from then on. A read that hangs on this waits for a new cluster, but not for a change to one, as `depends_on` would."
  value       = talos_cluster.this.id != ""

  depends_on = [data.http.ready]
}

output "workload" {
  description = "The node-internal end of Talos's `workload` instance, which Cilium peers with."
  value       = { veth = local.workload.host_veth, address = local.workload.vrf_address }
}
