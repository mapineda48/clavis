# Deployment

The lab runs on demand at <https://app.clavis.mapineda48.com>, with the API at
<https://api.clavis.mapineda48.com> and Keycloak at
<https://auth.clavis.mapineda48.com>. It is brought up when it is needed
and destroyed afterwards; only the certificates, the attachments and the database
survive in between.

---

## 1. Shape

```
GitHub Actions
├── ci.yml       typecheck, build, both verification suites        on PR / push
├── images.yml   buildx matrix -> ghcr.io, deployed by digest      on push to main
├── deploy.yml   render bundle -> Azure Blob -> smoke test         after images.yml
└── infra.yml    terraform plan / apply / destroy, EDGE only       workflow_dispatch
                        |
    Azure OIDC ---------+  (federated, no client secret stored anywhere)
                        v
   Azure Blob  container clavis-deploy  (private)
     clavis/current.json              desired state: release + bundle name
     clavis/bundles/<release>.tar.gz  compose + traefik conf + rendered realm + .env
     clavis/traefik/*.json            persisted ACME stores, one per resolver
                        |
        blobfuse2, container-scoped SAS (7 days)
                        v
   DigitalOcean droplet   ubuntu-24-04-x64 - s-2vcpu-4gb - nyc3
     systemd: clavis-blobfuse2 -> clavis-acme-restore -> docker -> clavis-deploy.timer (60 s)
     docker compose:
       traefik    :80 :443        the only published ports
       app        nginx SPA       app.clavis.mapineda48.com
       api        express         api.clavis.mapineda48.com (routes under /api)
       keycloak   26.4.0          auth.clavis.mapineda48.com
       valkey     cache, no persistence
                        |
        +---------------+----------------+
        v                v               v
   Neon Postgres    Azure Blob        Resend
   clavis + keycloak   clavis-attachments   HTTP API (app) - SMTP relay (Keycloak)
```

**The pipeline never connects to the droplet.** It writes a bundle and a pointer
to a private container, and a timer on the host converges within a minute. No
port is open for deploying, no private key is stored in GitHub, and a rollback
is deploying an older commit again. That is not only a preference: a DigitalOcean
firewall rule takes at most 1000 source CIDRs and GitHub's runner ranges are
about 7300, so allow-listing runners for SSH is arithmetically impossible.

`deploy.yml` runs after every successful `images.yml`, but the infrastructure is
down most of the time: a preflight job reads the Terraform state first, and with
no droplet in it the run skips without publishing anything. After a failed
publish, use **Re-run all jobs** rather than *Re-run failed jobs*: the latter
reuses the preflight's recorded result instead of asking the state again.

---

## 2. Two stacks

| | EDGE — `infra/terraform` | PLATFORM — `infra/terraform/platform` |
|---|---|---|
| Owns | Droplet, firewall, SSH key, three DNS records | Neon project and its two databases, the two blob containers, the pipeline's DNS token |
| Lifetime | Hours. `destroy` is routine | Permanent, `prevent_destroy` on everything that holds data |
| Applied by | The **Infra** workflow | An operator, by hand |
| State | `clavis/edge.tfstate` | `clavis/platform.tfstate` |

Both states live in the `tfstate` container of a storage account that another
repository owns and every demo shares. That repository's own state,
`core/shared.tfstate`, is where PLATFORM gets the account's id from. Its outputs
are not secret, and it is strictly read-only from here. The account's **name** is
confidential, so it is a partial backend setting: it is supplied at `init` and
appears nowhere in this repository.

EDGE does not read PLATFORM's state from Terraform. `terraform_remote_state`
copies every output into the reader's own state, and some of these are
credentials, so the workflow hands over only the values EDGE needs.

### Applying PLATFORM

By hand and never from GitHub, because it takes administrative credentials: a
Neon key that can create this project can delete every other project in the
account too. What the operator needs:

- an Azure login with **Storage Blob Data Contributor** on the shared account
  (being its Owner does not grant access to blobs, and the state is a blob), plus
  permission to read the account and to create containers in it;
- a Neon API key created for the occasion;
- a Cloudflare token with *Account API Tokens Write* and *Zone Read*.

```bash
az login

# `read -rs` keeps the values out of the screen and of the shell history.
read -rs NEON_API_KEY && export NEON_API_KEY
read -rs CLOUDFLARE_API_TOKEN && export CLOUDFLARE_API_TOKEN
read -rs TF_VAR_tfstate_storage_account && export TF_VAR_tfstate_storage_account
export TF_VAR_neon_org_id=org-...

cd infra/terraform/platform
terraform init -backend-config="storage_account_name=$TF_VAR_tfstate_storage_account"
terraform plan -out=tfplan
terraform apply tfplan

rm tfplan    # it holds the same secrets as the state
unset NEON_API_KEY CLOUDFLARE_API_TOKEN
```

Then **revoke the Neon key**. Nothing uses it until the next apply.

The same directory rotates what it declares:

- The DNS token: `terraform apply -replace=cloudflare_account_token.dns_ci`.
  Nothing has to be copied anywhere, because the workflow reads the value from
  the state on every run.
- The database password: reset it in Neon, apply here so that the state learns
  the new one, and run **Deploy**.

---

## 3. Running it

Everything is manual, from the Actions tab, and only from `main`: the
`production` environment admits no other branch, and **Deploy** refuses a
`commit` that is not on it.

| Workflow | Input | What happens |
|---|---|---|
| **Infra** | `apply` | Creates the droplet, the firewall and the three DNS records. ~2 min, plus ~3 min of cloud-init. |
| **Deploy** | — | Publishes a bundle and waits for the host to serve it, then runs the smoke test. Runs automatically after **Images**; with no droplet in the Terraform state a preflight job skips the run cleanly instead of failing. |
| **Infra** | `apply` + `replace_droplet` | Rebuilds the droplet with a fresh storage SAS, after the same 12-minute wait as `destroy`. Run **Deploy** afterwards. |
| **Infra** | `destroy` | Removes the droplet and the records. The certificates, the attachments and the database survive. Waits 12 minutes first so the host's 10-minute ACME backup timer gets one tick before the droplet dies; `skip_acme_flush` skips the wait when nothing was issued recently. |

`Infra apply` on an existing droplet is a no-op unless cloud-init changed, in
which case the droplet is **replaced** — that is deliberate, since DigitalOcean
user-data is immutable for a droplet's life. The SAS is not counted as a change,
although every run mints a new one. Whenever the plan replaces a live droplet, the
apply waits out the ACME backup window first, like `destroy` does.

**The three GHCR packages (`api`, `app` and `auth`) have to be public.** Neither
**Deploy**, which resolves their digests, nor the droplet, which pulls them, logs
in to `ghcr.io`. GitHub creates a package as private, so after the first
**Images** run its visibility has to be changed once, in the package's settings.

The very first time, in this order: apply PLATFORM, create the settings below,
let **Images** finish on `main`, check that the packages are public, **Infra**
`apply`, **Deploy**. The first
convergence is the slow one: Keycloak builds its schema in an empty database.
That is also the only time `KC_BOOTSTRAP_ADMIN_*` is used. Keycloak creates its
administrator together with the `master` realm and never looks at those values
again, so changing them later changes nothing; do it in the admin console.

The `production` environment holds:

- **Secrets:** `TFSTATE_STORAGE_ACCOUNT`, `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`,
  `AZURE_SUBSCRIPTION_ID`, `DIGITALOCEAN_TOKEN`, `RESEND_API_KEY`,
  `CLAVIS_ACME_EMAIL`, `ROOT_EMAIL`, `ROOT_PASSWORD`,
  `KC_BOOTSTRAP_ADMIN_USERNAME`, `KC_BOOTSTRAP_ADMIN_PASSWORD`,
  `KEYCLOAK_API_CLIENT_SECRET`, and optionally `SSH_ALLOWED_CIDRS` and
  `ADMIN_ALLOWED_CIDRS`.
- **Variables:** `CLAVIS_APP_FQDN`, `CLAVIS_API_FQDN`, `CLAVIS_AUTH_FQDN`,
  `CLAVIS_CERT_RESOLVER`, `CLAVIS_REALM`, `DROPLET_REGION`, `DROPLET_SIZE`,
  `MAIL_FROM`, `KEYCLOAK_SMTP_FROM`, `SSH_PUBLIC_KEY`.

### After seven days

The shared account has its keys disabled, so the only SAS there is comes from a
*user delegation key*, and Azure caps those at seven days. Two are in use and
they expire separately:

| SAS | Minted by | Once it expires | Renewal |
|---|---|---|---|
| Attachments | every **Deploy** | The API cannot reach its container and `/api/health/ready` answers 503. Logging in and managing access keep working. | Run **Deploy** again |
| Deploy container | the **Infra** run that created the droplet | The host sees no new deploys, cannot save a renewed certificate, and would not come back from a reboot, because Docker requires the mount. What is already running keeps running. | **Infra** `apply` with `replace_droplet`, then **Deploy** |

So a demo that outlives a week takes those two runs, and they renew both. The
expiry dates are in each run's summary, and **Deploy** refuses to start when the
droplet's SAS has less than an hour left.

Cost while it is up is the droplet by the hour. Neon's free tier, the blob
storage and the Cloudflare zone are effectively free, and its scale-to-zero is a
feature here rather than a problem: with the stack down most of the time, the
100 CU-hour monthly allowance is never at risk.

---

## 4. What a successful deploy means

`scripts/smoke-production.sh` asserts five things, and each one exists because a
cheaper check passes while the thing is broken:

1. **The served certificate is not Traefik's self-signed default.** Traefik does
   not crash when its ACME store is unreadable — it logs one line, drops the
   resolver and keeps serving. Every "is it up?" check stays green while HTTPS
   is broken for every real browser.
2. **`/api/health/ready` answers with JSON.** The SPA replies to any unknown
   path with `index.html` and HTTP 200, so a misrouted probe passes forever.
3. **The runtime configuration handed to the browser is what the browser needs.**
   Everything else builds its own URLs, so it all stays green while the SPA is
   pointed somewhere useless.
4. **The discovery document reports the public issuer.** The cheapest single
   catch for the whole `KC_HOSTNAME` / proxy-headers / `sslRequired` family.
5. **A real token is granted and spends on a protected route**, and is refused
   without one.

And `wait-for-deploy.sh` polls for the *release* the host is serving, published
into `/config.js` at container start — not merely for a 200. The previous
release answers health checks perfectly well, so waiting on health alone hands
the smoke suite the old stack and every result afterwards describes the wrong
thing.

Even five is not everything, and that is not a hedge. Two defects passed the
whole suite and were only found by driving a real browser:

- a frame-options header at the edge broke Keycloak's third-party-cookie iframe,
  so `keycloak-js` never finished initialising and **logging in was impossible**.
  The assertions above use the direct grant and never touch the browser's
  framing rules.
- the SPA was handed an `apiUrl` ending in `/api`, and its client prepends `/api`
  itself, so every request after login went to `/api/api/...` and 404'd. The
  assertions build their own URLs and never read what the browser is told to
  call. Assertion 3 exists because of this one.

Anything that only a browser can see needs a browser. `chrome-devtools-mcp`
drives one; the flow worth walking is landing page → login → task list → create
→ confirm the API refuses what the UI hides.

---

## 5. Certificates

Let's Encrypt grants **five certificates per week for the same set of names**,
and Traefik has no ARI support. A host that re-ordered on every boot would lock
the hostname out by the sixth run of the week, which is why the ACME state is
persisted to blob storage and restored before Docker starts.

It cannot live *on* the blob mount, which is what the obvious design would do:

- Traefik refuses any ACME store whose permissions have group or other bits set.
- `chmod` on a flat-namespace blob container **returns success and does
  nothing**.
- `allow-other: true`, which the containers need, forces every entry to 0777 and
  overrides `default-permission` outright.

So the store lives on local ext4 at 0600, `clavis-acme-restore.service` copies it
in before `docker.service`, and a `.path` unit plus a timer copy it back.

Two resolvers are declared, `staging` and `production`, **each with its own
store**. Sharing one file does not work: Traefik loads every certificate it
finds into a single store and serves by SNI, so a staging certificate satisfies
the request and the production resolver never orders anything.

**A failed order is not retried.** Traefik logs the error and goes on serving its
built-in certificate until its configuration changes or it restarts; the daily
check only renews certificates it already has. `wait-for-deploy.sh` recognises
that certificate and stops five minutes after the new release is up, instead of
waiting for something that will not happen. Running **Deploy** again is the
recovery, because every deploy recreates Traefik. Check first that the three names
resolve to the droplet: Let's Encrypt limits failed validations as well.

Switch with the `CLAVIS_CERT_RESOLVER` environment variable. Use `staging` while
changing anything about the edge.

---

## 6. Credentials

The rule: **administrative credentials exist only on the operator's machine.**
GitHub and the droplet get limited ones, declared in Terraform by name and scope
wherever a provider allows it, so that what each can do is readable in this
repository.

| Credential | Scope | Declared or minted in | Used by |
|---|---|---|---|
| Operator's Azure login | The shared storage account | `az login` | Applying PLATFORM |
| Neon API key | The whole Neon account | Neon console, revoked after each apply | Applying PLATFORM |
| Cloudflare admin token | Creating account tokens, reading zones | Cloudflare dashboard | Applying PLATFORM |
| Azure identity `id-github-clavis` | Storage Blob Data Contributor on the shared account | The core repository. OIDC federation, so it has no secret | Infra, Deploy |
| Cloudflare token `clavis-dns-ci` | DNS Write and Zone Read, one zone | PLATFORM | Infra |
| Database role `clavis` | The Neon project `clavis`, both databases | PLATFORM | Deploy, then the API and Keycloak |
| Deploy SAS | Container `clavis-deploy`: read, list, create, write. 7 days | Every Infra run that plans | The droplet |
| Attachments SAS | Container `clavis-attachments`: read, list, create, write, delete. 7 days | Every Deploy | The API |
| `DIGITALOCEAN_TOKEN` | Custom scopes, listed below | DigitalOcean panel, GitHub secret | Infra |
| `RESEND_API_KEY` | Sending only, one domain | Resend CLI (key `clavis`), GitHub secret | Deploy, then the API and Keycloak's SMTP |
| `KC_BOOTSTRAP_ADMIN_*` | Keycloak's `master` realm | Chosen by hand, GitHub secret | The first start against an empty database |
| `KEYCLOAK_API_CLIENT_SECRET` | The API's service account in the `clavis` realm | Chosen by hand, GitHub secret | Deploy, then the API and Keycloak |
| `ROOT_EMAIL`, `ROOT_PASSWORD` | The application's root account | Chosen by hand, GitHub secret | The API at boot, the smoke test |
| `GITHUB_TOKEN` | This repository's packages | GitHub, per run | Images |

`DIGITALOCEAN_TOKEN` needs `droplet`, `firewall` and `ssh_key` with *create*,
*read* and *delete*, `firewall:update` as well, and the reads those depend on:
`actions:read`, `image:read`, `regions:read`, `sizes:read`, `snapshot:read` and
`vpc:read`.

None of these values may contain `$`, `#`, a quote or whitespace, a trailing line
break included. They travel through the bundle's `.env`, where Compose would alter
them silently, so the build refuses them and names the variable.

**The state of PLATFORM holds secret values** — the database password and the DNS
token — because that is how Terraform hands them to the workflows. The state
container is shared, and every demo's pipeline identity has data access to the
whole account, so the pipelines of the *other* demos could technically read them,
and this one could read theirs. The same goes for the deploy bundles. Private
containers keep the public out, not the neighbours.

The only credential in cloud-init user-data is the deploy SAS. DigitalOcean
serves user-data unauthenticated on the metadata endpoint for the droplet's
entire life and offers no way to clear it, so everything else is fetched from the
private container at boot instead. A `DOCKER-USER` rule blocks containers from
reaching the metadata service at all.

The rendered realm carries the Resend key as its SMTP password and the API
client secret, which is why it is built in CI and shipped through the private
container rather than baked into a public image.

The logs of a public repository are public. GitHub masks the secrets it stores;
whatever a workflow fetches or mints at run time has to be masked by hand, with
`mask` from `scripts/_ci.sh`, before any other command can print it. Masking
matches exact text, so it does not cover a base64 copy: that is why Terraform
treats the rendered user-data as sensitive.

---

## 7. Access

`SSH_ALLOWED_CIDRS` is empty by default and no port 22 rule is created; the
pipeline never needs it and DigitalOcean's browser console remains available.
`ADMIN_ALLOWED_CIDRS` defaults to loopback, which reaches nobody: on a public
demo the Keycloak administration console must be opened deliberately, never by
forgetting to close it.

Both are read from the `production` environment, as a secret or as a variable of
that name; the secret wins. Prefer the secret: variables are printed in clear in
public logs, and these are usually somebody's home address.

---

## 8. Traps

Every one of these cost a real failure during the first deployment.

**cloud-init runs `runcmd` with `/bin/sh`, which is dash.** A leading
`set -euxo pipefail` aborts on the `set` line itself and not one command below
it ever runs. The only symptom is `cloud-init status: error` on a host where
nothing was installed.

**blobfuse2 serves stale file content.** A blob overwritten in place keeps being
read as its previous version long after it changed, while the directory listing
refreshes normally. `current.json` is therefore fetched over HTTPS with the SAS,
not through the mount; the bundle still comes through the mount, where its name
carries the release and stale content is impossible.

**`libfuse.mount-options` is not a real key** in blobfuse2 2.5.4. It parses
without error and does nothing, so a uid/gid/umask written there is silently
ignored. The real keys are scalars: `libfuse.uid`, `libfuse.gid`.

**Declaring `components:` replaces the default pipeline.** Omitting `file_cache`
and `attr_cache` makes every read and write its own REST round trip.

**`rm -rf` next to the stack directory breaks Traefik.** Bind mounts resolve to
an inode when the container starts; deleting and recreating the directory leaves
the running container reading a path that no longer exists, and it keeps serving
its previous configuration. The bundle is copied over the tree in place, and
containers are recreated explicitly, because Compose leaves a container alone
when its service definition has not changed and Traefik never re-reads its
static configuration.

**An EXIT trap whose last command fails replaces the script's exit status.** A
clean `exit 0` became a silent `exit 1`, and systemd reported the deploy timer
failing every minute against a perfectly healthy stack.

**`cap_drop: ALL` takes `CAP_DAC_OVERRIDE` from root**, so root can no longer
read a file it does not own — and `CAP_CHOWN`, which is what the valkey
entrypoint needs. Valkey runs as its own user instead, which skips that branch
entirely; nginx keeps exactly four capabilities and nothing more.

**Keycloak cannot run with `read_only: true`**: Quarkus writes under `data/tmp`
even with `--optimized`. Traefik, the SPA, the API and Valkey all can.

**`kc.sh import` needs `--optimized`.** Without it Keycloak re-augments the
image, the baked `KC_DB=postgres` does not apply to that run, and it fails with
"Driver does not support the provided URL" followed by a thoroughly misleading
"No such file or directory" for a file that is present and readable.

**`start --import-realm` is hard-wired to IGNORE_EXISTING.** Against a database
that outlives the host it imports once and skips silently ever after, so the
realm would freeze at whatever the first droplet produced while every later
deploy reported success. A one-shot `import --override` runs before the stack
comes up. The cost, stated plainly: realm state created at runtime is discarded
on every deploy. The demo users carry **fixed ids** so that re-importing does
not mint new subjects and orphan the `clavis.users` rows keyed by them.

**Do not set frame-options at the edge at all.** It applies to every hostname,
and Keycloak serves endpoints that MUST be framable from the application's
origin — `/protocol/openid-connect/3p-cookies/step1.html` above all, which
keycloak-js loads on startup. Any value, `DENY` or even `SAMEORIGIN`, makes the
browser refuse the frame; keycloak-js then fails with "Timeout when waiting for
3rd party check iframe message" and login becomes impossible while every
container stays healthy. nginx and Keycloak each declare their own policy
correctly; the edge only gets in the way.

**The SPA's `apiUrl` is the bare origin.** Its client prepends `/api` to every
path itself, so an origin with `/api` on the end yields `/api/api/todos`.
Development gets this right by accident, since `VITE_API_URL` has no path.

**`/user/tokens/verify` is worthless as a preflight for a Cloudflare token.** It
does not know account-owned tokens, and for a user token it does not evaluate the
IP condition: it returns success from a source the token would reject for any
real operation. The workflow creates and deletes a record instead.

**The host converges on the release, not on the commit.** It used to compare
commits, so a deploy that only changed bundle *content* — another
`CLAVIS_CERT_RESOLVER`, a new SAS — was answered with "already on X, nothing to
do" for ever, and even with the marker removed blobfuse2 served the previous
bundle under its unchanged name. Every deploy now has an id of its own
(`<commit>-<run>-<attempt>`) that names the bundle and is what both the host and
the pipeline compare. Deploying the same commit again works, and is how settings
and the attachments SAS are renewed.

**A SAS scoped to a container cannot act on the container itself.** Azure refuses
to create it or to read its properties whatever permissions the token carries, so
`createIfNotExists()` and `getProperties()` answer 403 for ever against storage
that works. The API creates the container only when it holds an account key
(Azurite) and probes by listing one blob, which a SAS does allow.

**An expired SAS looks like an empty container through the mount.** The host used
to read that as "nothing published yet" and exit 0 every minute. It now asks over
HTTPS first and treats 401 and 403 as errors, and a 404 too unless Azure says
`BlobNotFound`: a missing *container* answers 404 as well. The mount is a fallback
only for a host that has no release yet. Later on, a stale pointer read through it
names an older release, and following it would roll the stack back.

**`azurerm_storage_container` reads the storage account**, even when it is given
`storage_account_id`: the provider needs it to compute the container's URL. An
identity with data access alone fails on refresh, which is why the containers are
in PLATFORM.

**`terraform output -raw` succeeds against an empty state**, printing nothing.
Only a state that has *other* outputs makes it fail. `platform_output` in
`scripts/_ci.sh` checks for emptiness.

**An output outlives the resource it describes.** When a replacement destroys the
old droplet and then fails to create the new one, `droplet_ipv4` is still in the
state. Whether there is a droplet is therefore asked of the resources, and with
`terraform state pull`: `state list` exits 1 both for a state that does not exist
yet and for one that cannot be read, which here have to mean opposite things.

**`DPkg::Lock::Timeout` covers one lock out of three.** `apt-get update` locks the
package lists and `apt-get install` the download archive, both without any
timeout, while a fresh Ubuntu is running its own apt jobs. cloud-init's
`packages:` waits thirty seconds and then boots on without them. The template
installs everything through a `retry` function instead.

**`terraform init` installs the providers the STATE mentions, too.** A directory
holding just a `backend` block looks like a cheap way to read another stack's
outputs, and it silently resolves that stack's providers without any pin. Read
them from the stack's own directory, where the lock file applies.

**A staging certificate shadows the production resolver even across separate
store files.** The per-resolver stores exist so that switching resolvers does
not destroy the ACME account, but Traefik still merges every certificate it
loads into one SNI store: with a valid staging certificate covering the
domains, the production resolver logs "Testing certificate renew..." and then
orders nothing, with no error anywhere. Flipping to production only takes
effect after the staging store is retired — locally in `/var/lib/traefik` and
in the blob copy — so the SNI lookup misses and the order fires.

**Renaming the GitHub repository breaks the Azure OIDC federation.** The federated
credential's subject embeds the repository *name*, right next to the numeric ids
(`repo:owner@id/name@id:environment:production`), so a rename must be followed by
updating it in the core repository, where the identity is declared. Propagation is eventually
consistent: for several minutes afterwards the same workflow can log in
successfully and then fail `AADSTS700213` on a later token request, and a step
that captures `terraform output` inside `$(...)` writes empty variables instead
of failing, surfacing the error two steps later inside `az storage blob upload`.

---

## 9. Known limits

- **Bundles accumulate.** Every deploy leaves one in `clavis-deploy`, each with
  the credentials that were live at the time, and nothing prunes them.
- **`commit` reaches back only so far.** Commits from before the release id do
  not contain the scripts the current workflow calls, so they cannot be deployed.
- **Rolling back does not cover state.** The digest tuple rolls back cleanly for
  the SPA and mostly for the API, but the API has already migrated a persistent
  schema, and a Keycloak downgrade will not start against a database Liquibase
  has migrated forward. Gate Keycloak version bumps behind a verified backup.
- **The records are DNS-only**, so the droplet's address is public and the
  Traefik rate limits plus the DigitalOcean firewall are the only protection
  against L7 traffic. Cloudflare's free Universal SSL does not cover a
  fourth-level name like `auth.clavis.mapineda48.com`, and proxying it
  would need Advanced Certificate Manager at $10/month per zone.
- **HSTS is deliberately short** (300 s). This host is destroyed and rebuilt
  regularly, and a year-long policy would turn one bad deploy into a lockout
  nobody can click through — during a live demo.
- **The password-reset form is reachable by anyone**, since the demo publishes
  its credentials. Keycloak only mails registered users, so the blast radius is
  the three demo accounts, and the reset endpoint carries its own much tighter
  rate limit.
