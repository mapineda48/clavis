output "neon_project_id" {
  description = "Neon project holding both databases"
  value       = neon_project.clavis.id
}

output "database_url" {
  description = <<-EOT
    Connection string of the application database. Read by the deploy workflow,
    which derives Keycloak's from it: same host and role, database `keycloak`.

    The DIRECT endpoint, not the pooler. The API keeps its own pool and sets
    session state on every connection, and the migrator holds a session-level
    advisory lock; a transaction-mode pooler honours neither.
  EOT
  sensitive   = true
  value = format(
    "postgresql://%s:%s@%s/%s?sslmode=require",
    urlencode(neon_project.clavis.database_user),
    urlencode(neon_project.clavis.database_password),
    neon_project.clavis.database_host,
    neon_project.clavis.database_name,
  )
}

# Sensitive only because the workflows that read it have public logs.
output "storage_account_name" {
  description = "Shared storage account both containers live in"
  sensitive   = true
  value       = data.terraform_remote_state.core.outputs.storage_account_name
}

output "deploy_container" {
  description = "Container for the deploy bundles and the ACME stores"
  value       = azurerm_storage_container.deploy.name
}

output "attachments_container" {
  description = "Container for the API's attachments"
  value       = azurerm_storage_container.attachments.name
}

output "cloudflare_dns_token" {
  description = "Token the Infra workflow manages the edge stack's DNS records with"
  sensitive   = true
  value       = cloudflare_account_token.dns_ci.value
}
