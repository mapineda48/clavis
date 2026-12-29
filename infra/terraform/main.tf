# ------------------------------------------------------------------------------
# EDGE: everything that exists only while the demo is up.
#
# `Infra destroy` deletes all of it, so nothing here may be worth keeping. What
# has to survive (the database, and the two blob containers) is in ./platform.
#
# That stack's state is not read from here: `terraform_remote_state` copies every
# output it finds into the reader's own state, and two of those are credentials.
# The Infra workflow passes in what this stack needs and nothing else.
# ------------------------------------------------------------------------------

# CLOUDFLARE_API_TOKEN: the limited token the platform stack declares.
provider "cloudflare" {}

provider "digitalocean" {}

# The zone is shared with other sites. It is looked up, never managed, and the
# only records created in it are the three at the bottom of this file.
data "cloudflare_zone" "main" {
  filter = {
    name = var.zone_name
  }
}

locals {
  app_fqdn  = "${var.app_subdomain}.${var.zone_name}"
  api_fqdn  = "${var.api_subdomain}.${var.zone_name}"
  auth_fqdn = "${var.auth_subdomain}.${var.zone_name}"
}

# ------------------------------------------------------------------------------
# Droplet
# ------------------------------------------------------------------------------
resource "digitalocean_ssh_key" "break_glass" {
  name       = "${var.project}-break-glass"
  public_key = var.ssh_public_key
}

locals {
  deploy_env = join("\n", [
    "CLAVIS_STORAGE_ACCOUNT=${var.storage_account_name}",
    "CLAVIS_DEPLOY_CONTAINER=${var.deploy_container}",
    "CLAVIS_DEPLOY_PREFIX=${var.deploy_prefix}",
    "CLAVIS_APP_FQDN=${local.app_fqdn}",
    "CLAVIS_API_FQDN=${local.api_fqdn}",
    "CLAVIS_AUTH_FQDN=${local.auth_fqdn}",
    "",
  ])

  # Files shipped verbatim. Base64 keeps YAML indentation out of the picture
  # entirely, which is where hand-built cloud-init usually breaks.
  host_files = [
    { path = "/etc/clavis/deploy.env", mode = "0644", b64 = base64encode(local.deploy_env) },

    { path = "/opt/clavis/bin/reconcile.sh", mode = "0755", b64 = filebase64("${path.module}/../deploy/scripts/reconcile.sh") },
    { path = "/opt/clavis/bin/acme-restore.sh", mode = "0755", b64 = filebase64("${path.module}/../deploy/scripts/acme-restore.sh") },
    { path = "/opt/clavis/bin/acme-backup.sh", mode = "0755", b64 = filebase64("${path.module}/../deploy/scripts/acme-backup.sh") },
    { path = "/opt/clavis/bin/metadata-guard.sh", mode = "0755", b64 = filebase64("${path.module}/../deploy/scripts/metadata-guard.sh") },

    { path = "/etc/systemd/system/clavis-blobfuse2.service", mode = "0644", b64 = filebase64("${path.module}/../deploy/systemd/clavis-blobfuse2.service") },
    { path = "/etc/systemd/system/clavis-acme-restore.service", mode = "0644", b64 = filebase64("${path.module}/../deploy/systemd/clavis-acme-restore.service") },
    { path = "/etc/systemd/system/clavis-acme-backup.service", mode = "0644", b64 = filebase64("${path.module}/../deploy/systemd/clavis-acme-backup.service") },
    { path = "/etc/systemd/system/clavis-acme-backup.path", mode = "0644", b64 = filebase64("${path.module}/../deploy/systemd/clavis-acme-backup.path") },
    { path = "/etc/systemd/system/clavis-acme-backup.timer", mode = "0644", b64 = filebase64("${path.module}/../deploy/systemd/clavis-acme-backup.timer") },
    { path = "/etc/systemd/system/clavis-deploy.service", mode = "0644", b64 = filebase64("${path.module}/../deploy/systemd/clavis-deploy.service") },
    { path = "/etc/systemd/system/clavis-deploy.timer", mode = "0644", b64 = filebase64("${path.module}/../deploy/systemd/clavis-deploy.timer") },
    { path = "/etc/systemd/system/clavis-metadata-guard.service", mode = "0644", b64 = filebase64("${path.module}/../deploy/systemd/clavis-metadata-guard.service") },
    { path = "/etc/systemd/system/docker.service.d/clavis-deps.conf", mode = "0644", b64 = filebase64("${path.module}/../deploy/systemd/docker-clavis-deps.conf") },

    { path = "/etc/ssh/sshd_config.d/00-clavis-hardening.conf", mode = "0600", b64 = filebase64("${path.module}/../deploy/host/sshd-hardening.conf") },
    { path = "/etc/apt/apt.conf.d/50clavis-lock-timeout", mode = "0644", b64 = filebase64("${path.module}/../deploy/host/apt-lock-timeout.conf") },
    { path = "/etc/apt/apt.conf.d/51clavis-unattended-upgrades", mode = "0644", b64 = filebase64("${path.module}/../deploy/host/unattended-upgrades.conf") },
    { path = "/etc/fail2ban/jail.d/clavis-sshd.local", mode = "0644", b64 = filebase64("${path.module}/../deploy/host/fail2ban-sshd.conf") },
    { path = "/etc/docker/daemon.json", mode = "0644", b64 = filebase64("${path.module}/../deploy/host/docker-daemon.json") },
    { path = "/etc/sysctl.d/60-clavis.conf", mode = "0644", b64 = filebase64("${path.module}/../deploy/host/sysctl.conf") },
  ]

  # The user-data, rendered twice from the same inputs. `live` is what the
  # droplet boots with. `revision` differs in one thing, the SAS, and exists only
  # to be hashed: the workflow mints a new SAS on every run, so a hash that
  # included it would replace a healthy droplet each time somebody applied an
  # unrelated change.
  cloud_init = {
    for variant, sas in {
      live     = var.deploy_container_sas
      revision = "not-part-of-the-revision"
      } : variant => templatefile("${path.module}/templates/cloud-init.yaml.tftpl", {
        files = concat([
          {
            path = "/etc/blobfuse2.yaml"
            mode = "0600"
            b64 = base64encode(templatefile("${path.module}/templates/blobfuse2.yaml.tftpl", {
              account_name = var.storage_account_name
              container    = var.deploy_container
              sas_token    = sas
            }))
          },
        ], local.host_files)
    })
  }
}

resource "digitalocean_droplet" "main" {
  name       = var.project
  region     = var.region
  size       = var.droplet_size
  image      = var.droplet_image
  ssh_keys   = [digitalocean_ssh_key.break_glass.id]
  user_data  = local.cloud_init.live
  monitoring = true
  ipv6       = false

  # user_data is baked at creation and is immutable for the droplet's life, so a
  # change to it can only be delivered by a new droplet, and the provider would
  # replace this one on ANY difference, a fresh SAS included.
  #
  # Hence the pair: `ignore_changes` hides the attribute, and the revision hash
  # brings back exactly the changes that matter. On a replacement Terraform plans
  # from the configuration "with no ignored values", so the new droplet does get
  # the new SAS. `-replace` takes the same path, and is how a SAS is renewed.
  lifecycle {
    ignore_changes       = [user_data]
    replace_triggered_by = [terraform_data.cloud_init_revision]

    precondition {
      condition = alltrue([
        nonsensitive(var.storage_account_name != ""),
        var.deploy_container != "",
        nonsensitive(var.deploy_container_sas != ""),
        var.deploy_container_sas_expires_at != "",
      ])
      error_message = "The deploy container or its SAS is missing: the Infra workflow reads one, mints the other and passes both in. Without them the host boots and never mounts anything."
    }
  }
}

# Left sensitive, so a plan reports that it changed without printing it. The
# account name is the only part of that document a reader of this repository does
# not have, and a short name is easily recovered from the hash of everything else.
resource "terraform_data" "cloud_init_revision" {
  input = sha256(local.cloud_init.revision)
}

# When the SAS baked into the RUNNING droplet stops working, which is not when
# the one minted by the latest run does. Recorded once per droplet, so a deploy
# can refuse up front instead of waiting for a host that can no longer read what
# is published to it.
#
# `triggers_replace` and not `replace_triggered_by`: a droplet deleted outside
# Terraform comes back as a plain create, which the latter does not count as a
# change, and the date of the droplet that is gone would stay on record.
resource "terraform_data" "deploy_sas_expiry" {
  input            = var.deploy_container_sas_expires_at
  triggers_replace = digitalocean_droplet.main.id

  lifecycle {
    ignore_changes = [input]
  }
}

resource "digitalocean_firewall" "main" {
  name        = var.project
  droplet_ids = [digitalocean_droplet.main.id]

  inbound_rule {
    protocol         = "tcp"
    port_range       = "80"
    source_addresses = ["0.0.0.0/0", "::/0"]
  }

  inbound_rule {
    protocol         = "tcp"
    port_range       = "443"
    source_addresses = ["0.0.0.0/0", "::/0"]
  }

  # Only rendered when someone asks for SSH. The pipeline never does.
  dynamic "inbound_rule" {
    for_each = length(var.ssh_allowed_cidrs) > 0 ? [1] : []
    content {
      protocol         = "tcp"
      port_range       = "22"
      source_addresses = var.ssh_allowed_cidrs
    }
  }

  outbound_rule {
    protocol              = "tcp"
    port_range            = "1-65535"
    destination_addresses = ["0.0.0.0/0", "::/0"]
  }

  outbound_rule {
    protocol              = "udp"
    port_range            = "1-65535"
    destination_addresses = ["0.0.0.0/0", "::/0"]
  }

  outbound_rule {
    protocol              = "icmp"
    destination_addresses = ["0.0.0.0/0", "::/0"]
  }
}

# ------------------------------------------------------------------------------
# DNS. Every record stays DNS-only.
#
# Cloudflare's free Universal SSL covers the apex and one level of subdomain, so
# it does NOT cover app.clavis.mapineda48.com or its siblings (two levels deep).
# Proxying those hostnames would need Advanced Certificate Manager at $10/month
# per zone; with the proxy off, Traefik terminates TLS at the origin with its
# own Let's Encrypt certificate and it costs nothing.
# ------------------------------------------------------------------------------
resource "cloudflare_dns_record" "app" {
  zone_id = data.cloudflare_zone.main.zone_id
  name    = var.app_subdomain
  type    = "A"
  content = digitalocean_droplet.main.ipv4_address
  ttl     = 60
  proxied = false
  comment = "Managed by Terraform - Clavis SPA"
}

resource "cloudflare_dns_record" "api" {
  zone_id = data.cloudflare_zone.main.zone_id
  name    = var.api_subdomain
  type    = "A"
  content = digitalocean_droplet.main.ipv4_address
  ttl     = 60
  proxied = false
  comment = "Managed by Terraform - Clavis API"
}

resource "cloudflare_dns_record" "auth" {
  zone_id = data.cloudflare_zone.main.zone_id
  name    = var.auth_subdomain
  type    = "A"
  content = digitalocean_droplet.main.ipv4_address
  ttl     = 60
  proxied = false
  comment = "Managed by Terraform - Clavis Keycloak"
}
