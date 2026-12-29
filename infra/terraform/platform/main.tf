# ------------------------------------------------------------------------------
# PLATFORM: what has to survive the droplet.
#
# The edge stack next door is created for a demo and destroyed after it. The
# database, the attachments and the issued certificates are not, so they live in
# a state of their own that `Infra destroy` never opens.
#
# Applied BY HAND, never from GitHub Actions: see docs/deployment.md. A Neon key
# able to create this project can also delete any other project in the account,
# and one of those holds personal data. The pipeline only READS this state.
#
# That is the general rule for credentials here. Administrative ones exist on the
# operator's machine alone; what GitHub and the droplet get is limited, and
# declared below by name and scope, so that what each one can do is readable in
# this file. Their values end up in the state, never in the repository.
# ------------------------------------------------------------------------------

# The shared core, owned by another repository: one storage account that serves
# every demo and holds their states. Read-only from here, and it holds no
# secrets. Our two containers below are all this repository owns inside it.
data "terraform_remote_state" "core" {
  backend = "azurerm"

  config = {
    resource_group_name  = "rg-mapineda48-shared"
    storage_account_name = var.tfstate_storage_account
    container_name       = "tfstate"
    key                  = "core/shared.tfstate"
    use_azuread_auth     = true
  }
}

locals {
  storage_account_id = data.terraform_remote_state.core.outputs.storage_account_id
}

# Authenticates with the operator's `az login`.
provider "azurerm" {
  features {}

  # Taken from the account's own id (/subscriptions/<id>/resourceGroups/...)
  # instead of the environment, so that whichever subscription the CLI happens to
  # have selected cannot matter.
  subscription_id = split("/", local.storage_account_id)[2]

  # The default registers dozens of resource providers on the subscription, which
  # is neither ours to change nor needed for a container.
  resource_provider_registrations = "none"
}

# ------------------------------------------------------------------------------
# Blob containers
#
# `storage_account_id` rather than the deprecated account name: it creates them
# through Resource Manager instead of the data plane. The provider still reads
# the ACCOUNT on every refresh to work out the container's URL, which takes
# storageAccounts/read. The operator has it and the pipeline's identity does not:
# one more reason these are here and not in the edge stack.
# ------------------------------------------------------------------------------

# Deploy bundles, the desired state and Traefik's ACME stores. Losing the last of
# those costs real downtime: Let's Encrypt issues five certificates a week for
# the same names.
resource "azurerm_storage_container" "deploy" {
  name                  = "${var.project}-deploy"
  storage_account_id    = local.storage_account_id
  container_access_type = "private"

  lifecycle {
    prevent_destroy = true
  }
}

# A container of its own because a SAS here is scoped to a container: the API's
# must not open the bundles, which carry every production secret.
resource "azurerm_storage_container" "attachments" {
  name                  = "${var.project}-attachments"
  storage_account_id    = local.storage_account_id
  container_access_type = "private"

  lifecycle {
    prevent_destroy = true
  }
}

# ------------------------------------------------------------------------------
# DNS token for the pipeline
# ------------------------------------------------------------------------------

# Reads CLOUDFLARE_API_TOKEN: here the operator's administrative token, in the
# Infra workflow the limited one declared below.
provider "cloudflare" {}

data "cloudflare_zone" "main" {
  filter = {
    name = var.zone_name
  }
}

# Listed whole and matched by name in `locals`. The data source can filter by
# name, but wants it URL-encoded by the caller, and a near miss there would come
# back as an empty list instead of an error.
data "cloudflare_account_api_token_permission_groups_list" "zone" {
  account_id = data.cloudflare_zone.main.account.id
  scope      = "com.cloudflare.api.account.zone"
}

locals {
  # `one` refuses an ambiguous name, and a missing one yields null, which the
  # token's required `id` refuses.
  dns_token_permission_groups = [
    for wanted in ["DNS Write", "Zone Read"] : one([
      for group in data.cloudflare_account_api_token_permission_groups_list.zone.result :
      group.id if group.name == wanted
    ])
  ]
}

# What the edge stack manages its three records with. Cloudflare cannot narrow a
# token further than a zone, so it could still edit the other sites' records in
# this one; it cannot reach another zone or anything that is not DNS.
#
# To rotate it: apply with -replace=cloudflare_account_token.dns_ci. Nothing has
# to be copied anywhere, because the workflow reads the value from this state.
resource "cloudflare_account_token" "dns_ci" {
  account_id = data.cloudflare_zone.main.account.id
  name       = "${var.project}-dns-ci"

  policies = [{
    effect            = "allow"
    permission_groups = [for id in local.dns_token_permission_groups : { id = id }]
    resources = jsonencode({
      "com.cloudflare.api.account.zone.${data.cloudflare_zone.main.zone_id}" = "*"
    })
  }]
}

# ------------------------------------------------------------------------------
# Database
# ------------------------------------------------------------------------------

# Read from NEON_API_KEY, which should be a key created for the apply and
# revoked right after it.
provider "neon" {}

# A project of its own, and that is a security boundary rather than tidiness.
# Roles created through Neon's console or API are members of `neon_superuser`,
# which carries pg_read_all_data and pg_write_all_data: the role reads and
# writes every database next to it. Sharing a project with another application
# would hand that application's data to this one's password, which travels to a
# disposable, public-facing host. A separate project is what separates them.
resource "neon_project" "clavis" {
  name       = var.project
  org_id     = var.neon_org_id
  region_id  = "aws-us-east-1"
  pg_version = 17

  # Six hours, the most the Free plan allows. The provider's own default is a
  # day, which that plan rejects.
  history_retention_seconds = 21600

  # The project is born with the application's role and database, so there is no
  # leftover `neondb_owner` / `neondb` pair with a live password nobody uses.
  #
  # Every field here is ForceNew, and on refresh the provider reports the OLDEST
  # database of the branch as this one. Dropping `clavis` by hand would therefore
  # make it plan a replacement of the whole project, which is one more thing
  # `prevent_destroy` is here to stop.
  branch {
    name          = "main"
    role_name     = "clavis"
    database_name = "clavis"
  }

  lifecycle {
    prevent_destroy = true
  }
}

# Keycloak's schema is Liquibase's business and shares nothing with the
# application's, so it gets its own database. Same owner: since PostgreSQL 15
# only a database's owner may create in `public`, and both services connect with
# the one role.
resource "neon_database" "keycloak" {
  project_id = neon_project.clavis.id
  branch_id  = neon_project.clavis.default_branch_id
  name       = "keycloak"
  owner_name = neon_project.clavis.database_user

  lifecycle {
    prevent_destroy = true
  }
}
