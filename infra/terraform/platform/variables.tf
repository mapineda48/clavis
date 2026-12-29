variable "project" {
  description = "Name of the Neon project"
  type        = string
  default     = "clavis"
}

variable "neon_org_id" {
  description = <<-EOT
    Neon organisation that owns the project. No default: without it the provider
    would create the project under whatever the API key resolves to.
  EOT
  type        = string

  validation {
    condition     = startswith(var.neon_org_id, "org-")
    error_message = "A Neon organisation id starts with \"org-\"."
  }
}
