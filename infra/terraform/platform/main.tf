# ------------------------------------------------------------------------------
# PLATFORM: what has to survive the droplet.
#
# The edge stack next door is created for a demo and destroyed after it. The
# database is not, so it lives in a state of its own that `Infra destroy` never
# opens.
#
# Applied BY HAND, never from GitHub Actions: see docs/deployment.md. A Neon key
# able to create this project can also delete any other project in the account,
# and one of those holds personal data. The pipeline only READS this state, for
# the connection string.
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
