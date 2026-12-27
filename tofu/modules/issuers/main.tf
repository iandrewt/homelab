# Network serves them (network/aws/oidc), each kind from its own team's bucket
output "kubernetes" {
  description = "The host and path every cluster's issuer is under, as IAM names a provider: then `/<cluster>`."
  value       = "oidc.titmuss.au/kubernetes"
}
