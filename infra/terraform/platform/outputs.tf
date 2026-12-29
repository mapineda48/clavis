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
