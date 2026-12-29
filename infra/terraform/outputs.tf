output "droplet_ipv4" {
  description = "Public address of the droplet"
  value       = digitalocean_droplet.main.ipv4_address
}

output "app_url" {
  description = "Public URL of the SPA"
  value       = "https://${local.app_fqdn}"
}

output "api_url" {
  description = "Public URL of the API; its routes hang off /api on this origin"
  value       = "https://${local.api_fqdn}"
}

output "auth_url" {
  description = "Public URL of Keycloak"
  value       = "https://${local.auth_fqdn}"
}

output "issuer" {
  description = "Expected OIDC issuer. The smoke test asserts the discovery document reports exactly this."
  value       = "https://${local.auth_fqdn}/realms/clavis"
}

# Where the running droplet looks for its desired state. The deploy workflow
# publishes to what these say, so that a change in the platform stack since the
# last apply cannot send a bundle where no host reads.
output "storage_account_name" {
  description = "Storage account the droplet reads the deploy bundle from"
  sensitive   = true
  value       = var.storage_account_name
}

output "deploy_container" {
  description = "Blob container the deploy bundle is published to"
  value       = var.deploy_container
}

output "deploy_prefix" {
  description = "Prefix inside the deploy container owned by this stack"
  value       = var.deploy_prefix
}

output "deploy_sas_expires_at" {
  description = "When the running droplet loses access to the deploy container. Renewing means replacing it."
  value       = terraform_data.deploy_sas_expiry.output
}
