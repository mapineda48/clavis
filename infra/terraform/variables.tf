# --- naming -------------------------------------------------------------------

variable "project" {
  description = "Prefix for every resource this state owns"
  type        = string
  default     = "clavis"
}

# --- hostnames ----------------------------------------------------------------

variable "zone_name" {
  description = "Cloudflare zone that owns the records"
  type        = string
  default     = "mapineda48.com"
}

variable "app_subdomain" {
  description = "Record for the SPA, relative to the zone"
  type        = string
  default     = "app.clavis"
}

variable "api_subdomain" {
  description = "Record for the API, relative to the zone"
  type        = string
  default     = "api.clavis"
}

variable "auth_subdomain" {
  description = "Record for Keycloak, relative to the zone"
  type        = string
  default     = "auth.clavis"
}

# --- droplet ------------------------------------------------------------------

variable "region" {
  description = <<-EOT
    DigitalOcean region. Defaults to nyc3 because the Neon project lives in
    aws-us-east-1: every Keycloak boot and every token exchange pays this round
    trip, so putting the droplet in Europe would add ~90 ms to each of them.
  EOT
  type        = string
  default     = "nyc3"
}

variable "droplet_size" {
  description = "Droplet size slug. Billed by the hour: the stack is brought up on demand."
  type        = string
  default     = "s-2vcpu-4gb"
}

variable "droplet_image" {
  description = "Base image slug"
  type        = string
  default     = "ubuntu-24-04-x64"
}

variable "ssh_public_key" {
  description = "Public key registered on the droplet for break-glass access"
  type        = string
}

# --- access control -----------------------------------------------------------

variable "ssh_allowed_cidrs" {
  description = <<-EOT
    Sources allowed to reach port 22. EMPTY BY DEFAULT, and that is deliberate:
    the pipeline deploys by pull and never needs SSH, so the port only opens
    when a human asks for it. DigitalOcean's browser console remains available
    regardless.
  EOT
  type        = list(string)
  default     = []
}

# --- storage ------------------------------------------------------------------
# Handed over by the Infra workflow, the first two from the platform stack's
# outputs. Empty is accepted so that `destroy` can run without them; the
# droplet's precondition refuses to create a host that way.

variable "storage_account_name" {
  description = "Storage account holding the deploy container. Sensitive only because logs here are public."
  type        = string
  sensitive   = true
  default     = ""
}

variable "deploy_container" {
  description = "Private container the deploy bundle and the ACME stores live in"
  type        = string
  default     = ""
}

variable "deploy_prefix" {
  description = "Prefix inside the deploy container that this stack owns"
  type        = string
  default     = "clavis"
}

variable "deploy_container_sas" {
  description = <<-EOT
    User delegation SAS for the deploy container, without the leading `?`. The
    account has shared keys disabled, so this is the only kind there is, and
    Azure caps it at seven days.

    Minted by the workflow rather than by a data source because the azurerm
    provider can only sign with an account key.
  EOT
  type        = string
  sensitive   = true
  default     = ""
}

variable "deploy_container_sas_expires_at" {
  description = "When that SAS expires, as an ISO 8601 UTC timestamp"
  type        = string
  default     = ""
}
