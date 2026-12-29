variable "project" {
  description = "Name of the Neon project, and prefix of the blob containers and the DNS token"
  type        = string
  default     = "clavis"
}

variable "zone_name" {
  description = "Cloudflare zone the pipeline's DNS token is confined to"
  type        = string
  default     = "mapineda48.com"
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

variable "tfstate_storage_account" {
  description = <<-EOT
    Storage account the shared core's state is read from: the same name the
    backend is given at init, which Terraform does not expose to the
    configuration. No default, because this repository is public.
  EOT
  type        = string
  sensitive   = true
}
