#!/usr/bin/env bash
# =============================================================================
# Assembles the deploy bundle: everything the droplet needs and nothing it can
# derive for itself.
#
#   dist/bundle.tar.gz
#     docker-compose.yml
#     .env                      every secret this stack needs
#     traefik/traefik.yml       rendered
#     traefik/dynamic/stack.yml rendered
#     realm/realm-clavis.json      rendered
#   dist/current.json           the pointer the host polls
#
# The rendered realm carries the Resend key as its SMTP password and the API
# client secret, which is exactly why it is built here and shipped through a
# private container rather than baked into a public image.
#
# Run by .github/workflows/deploy.yml; every input arrives through the
# environment.
# =============================================================================
set -euo pipefail

CLAVIS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$CLAVIS_ROOT"

require() {
  local missing=0 name
  for name in "$@"; do
    if [ -z "${!name:-}" ]; then echo "missing required variable: $name" >&2; missing=1; fi
  done
  [ "$missing" -eq 0 ] || exit 1
}

require CLAVIS_APP_FQDN CLAVIS_API_FQDN CLAVIS_AUTH_FQDN CLAVIS_ACME_EMAIL CLAVIS_CERT_RESOLVER DEPLOY_SHA DEPLOY_RELEASE \
  CLAVIS_API_IMAGE CLAVIS_APP_IMAGE CLAVIS_AUTH_IMAGE \
  CLAVIS_DATABASE_URL CLAVIS_STORAGE_CONNECTION_STRING CLAVIS_ATTACHMENTS_CONTAINER \
  KC_BOOTSTRAP_ADMIN_USERNAME KC_BOOTSTRAP_ADMIN_PASSWORD \
  KEYCLOAK_API_CLIENT_SECRET ROOT_EMAIL ROOT_PASSWORD

umask 077
rm -rf dist
STAGE=dist/stage
mkdir -p "$STAGE/traefik/dynamic" "$STAGE/realm"

REALM="${CLAVIS_REALM:-clavis}"
APP_URL="https://${CLAVIS_APP_FQDN}"
AUTH_URL="https://${CLAVIS_AUTH_FQDN}"

# --- the database, split for two very different clients -----------------------
# The API takes the URL whole; Keycloak needs the parts, because its JDBC URL
# must carry only sslmode. Both point at the same Neon project, different
# databases.
#
# Parsed with node's WHATWG URL parser, not sed: KC_DB_PASSWORD travels as its
# own variable rather than inside a URL, so it must be DECODED — the old regex
# handed Keycloak a percent-encoded password verbatim, and one containing '@'
# or ':' split at the wrong place. Latent only because Neon's generated
# passwords are alphanumeric, which a rotation is free to stop being. node is
# already a hard dependency: render-realm.mjs runs a few lines below.
# The throw is caught on purpose: node's ERR_INVALID_URL prints its INPUT in
# the error — here the full connection string, password included. GitHub's
# secret masking would probably catch it, but only as an exact substring; the
# message below names the variable and never its value.
db_cred() { node -e 'try { process.stdout.write(decodeURIComponent(new URL(process.argv[2])[process.argv[1]])) } catch { console.error("could not parse CLAVIS_DATABASE_URL"); process.exit(1) }' "$1" "$CLAVIS_DATABASE_URL"; }
DB_USER="$(db_cred username)"
DB_PASSWORD="$(db_cred password)"
# The host is never percent-encoded; it keeps the port when one is present,
# exactly as the old regex captured it.
DB_HOST="$(node -e 'try { process.stdout.write(new URL(process.argv[1]).host) } catch { console.error("could not parse CLAVIS_DATABASE_URL"); process.exit(1) }' "$CLAVIS_DATABASE_URL")"
[ -n "$DB_USER" ] && [ -n "$DB_PASSWORD" ] && [ -n "$DB_HOST" ] || {
  echo "could not parse CLAVIS_DATABASE_URL" >&2; exit 1; }

# --- what the bundle .env can carry -------------------------------------------
# These values are written there unquoted, and Compose's dotenv parser expands
# `$`, treats ` #` as a comment and gives quotes a meaning of their own; no
# quoting style carries arbitrary bytes through that file. The damage would be
# silent, too: a service gets a password that is almost right, and the deploy
# fails five minutes later on an authentication error with nothing pointing
# here. Refuse loudly instead, naming every offender and never its value.
#
# DB_USER and DB_PASSWORD are the decoded parts of CLAVIS_DATABASE_URL, which is
# what makes such bytes possible in them at all.
unsafe=0
for name in DB_USER DB_PASSWORD CLAVIS_DATABASE_URL CLAVIS_STORAGE_CONNECTION_STRING \
  KC_BOOTSTRAP_ADMIN_USERNAME KC_BOOTSTRAP_ADMIN_PASSWORD KEYCLOAK_API_CLIENT_SECRET \
  ROOT_USERNAME ROOT_EMAIL ROOT_PASSWORD RESEND_API_KEY; do
  case "${!name:-}" in
    *[\$\#[:space:]\'\"]*)
      echo "${name} contains a character the bundle .env cannot carry (\$, #, a quote or whitespace): change it for one without" >&2
      unsafe=1 ;;
  esac
done
[ "$unsafe" -eq 0 ] || exit 1

# --- realm --------------------------------------------------------------------
echo "==> rendering the realm"
OUTPUT_DIR="$STAGE/realm" \
KEYCLOAK_REALM="$REALM" \
KEYCLOAK_APP_CLIENT_ID="${KEYCLOAK_APP_CLIENT_ID:-clavis-app}" \
KEYCLOAK_API_CLIENT_ID="${KEYCLOAK_API_CLIENT_ID:-clavis-api}" \
KEYCLOAK_API_CLIENT_SECRET="$KEYCLOAK_API_CLIENT_SECRET" \
KEYCLOAK_PUBLIC_URL="$AUTH_URL" \
KEYCLOAK_LOGIN_THEME="${KEYCLOAK_LOGIN_THEME:-clavis}" \
KEYCLOAK_EMAIL_THEME="${KEYCLOAK_EMAIL_THEME:-clavis}" \
KEYCLOAK_SMTP_HOST="${KEYCLOAK_SMTP_HOST:-smtp.resend.com}" \
KEYCLOAK_SMTP_PORT="${KEYCLOAK_SMTP_PORT:-587}" \
KEYCLOAK_SMTP_FROM="${KEYCLOAK_SMTP_FROM:-onboarding@resend.dev}" \
KEYCLOAK_SMTP_FROM_DISPLAY_NAME="${KEYCLOAK_SMTP_FROM_DISPLAY_NAME:-Clavis}" \
KEYCLOAK_SMTP_SSL="${KEYCLOAK_SMTP_SSL:-false}" \
KEYCLOAK_SMTP_STARTTLS="${KEYCLOAK_SMTP_STARTTLS:-true}" \
KEYCLOAK_SMTP_AUTH="${KEYCLOAK_SMTP_AUTH:-true}" \
KEYCLOAK_SMTP_USER="${KEYCLOAK_SMTP_USER:-resend}" \
KEYCLOAK_SMTP_PASSWORD="${RESEND_API_KEY:-not-configured}" \
APP_DEV_URL="$APP_URL" \
APP_PROD_URL="$APP_URL" \
  node infra/keycloak/render-realm.mjs >/dev/null

[ -s "$STAGE/realm/realm-clavis.json" ] || { echo "the realm did not render" >&2; exit 1; }

# --- traefik ------------------------------------------------------------------
echo "==> rendering the Traefik configuration"
# Defaults to loopback, which reaches nobody: on a public demo the admin console
# must be opened deliberately.
ADMIN_LIST=$(
  if [ -z "${CLAVIS_ADMIN_ALLOWLIST_RAW:-}" ]; then echo '"127.0.0.1/32"'
  else printf '%s' "$CLAVIS_ADMIN_ALLOWLIST_RAW" | tr ',' '\n' | sed 's/^ *//; s/ *$//' \
       | grep -v '^$' | sed 's/.*/"&"/' | paste -sd, -
  fi
)
export CLAVIS_ADMIN_ALLOWLIST="$ADMIN_LIST" CLAVIS_REALM="$REALM"

envsubst '${CLAVIS_APP_FQDN} ${CLAVIS_API_FQDN} ${CLAVIS_AUTH_FQDN} ${CLAVIS_ACME_EMAIL} ${CLAVIS_CERT_RESOLVER}' \
  < infra/deploy/traefik/traefik.yml.tpl > "$STAGE/traefik/traefik.yml"
envsubst '${CLAVIS_APP_FQDN} ${CLAVIS_API_FQDN} ${CLAVIS_AUTH_FQDN} ${CLAVIS_ADMIN_ALLOWLIST} ${CLAVIS_REALM}' \
  < infra/deploy/traefik/dynamic/stack.yml.tpl > "$STAGE/traefik/dynamic/stack.yml"

# An unresolved placeholder means Traefik would start with a literal ${...} in
# its routing rules and match nothing.
if grep -n '\${' "$STAGE/traefik/traefik.yml" "$STAGE/traefik/dynamic/stack.yml"; then
  echo "unresolved placeholders in the Traefik configuration" >&2
  exit 1
fi

# --- compose and environment --------------------------------------------------
# No Cloudflare credential travels to the host: ACME uses HTTP-01, so the
# droplet never holds a token that could rewrite the zone.
cp infra/deploy/docker-compose.prod.yml "$STAGE/docker-compose.yml"

cat > "$STAGE/.env" <<EOF
# Generated by scripts/build-deploy-bundle.sh for ${DEPLOY_SHA}.
# Contains live credentials. Never leaves the private blob container.
CLAVIS_APP_FQDN=${CLAVIS_APP_FQDN}
CLAVIS_API_FQDN=${CLAVIS_API_FQDN}
CLAVIS_AUTH_FQDN=${CLAVIS_AUTH_FQDN}
CLAVIS_COMMIT=${DEPLOY_SHA}
CLAVIS_RELEASE=${DEPLOY_RELEASE}

CLAVIS_API_IMAGE=${CLAVIS_API_IMAGE}
CLAVIS_APP_IMAGE=${CLAVIS_APP_IMAGE}
CLAVIS_AUTH_IMAGE=${CLAVIS_AUTH_IMAGE}

KEYCLOAK_REALM=${REALM}
KEYCLOAK_APP_CLIENT_ID=${KEYCLOAK_APP_CLIENT_ID:-clavis-app}
KEYCLOAK_API_CLIENT_ID=${KEYCLOAK_API_CLIENT_ID:-clavis-api}

CLAVIS_DATABASE_URL=${CLAVIS_DATABASE_URL}
CLAVIS_DB_HOST=${DB_HOST}
CLAVIS_DB_USER=${DB_USER}
CLAVIS_DB_PASSWORD=${DB_PASSWORD}
CLAVIS_KC_DB_NAME=${CLAVIS_KC_DB_NAME:-keycloak}

KC_BOOTSTRAP_ADMIN_USERNAME=${KC_BOOTSTRAP_ADMIN_USERNAME}
KC_BOOTSTRAP_ADMIN_PASSWORD=${KC_BOOTSTRAP_ADMIN_PASSWORD}

# The API's service-account credential and the root account it seeds at boot.
KEYCLOAK_API_CLIENT_SECRET=${KEYCLOAK_API_CLIENT_SECRET}
ROOT_USERNAME=${ROOT_USERNAME:-root}
ROOT_EMAIL=${ROOT_EMAIL}
ROOT_PASSWORD=${ROOT_PASSWORD}
ROOT_DISPLAY_NAME=${ROOT_DISPLAY_NAME:-Root}
PUBLIC_APP_URL=${APP_URL}

CLAVIS_STORAGE_CONNECTION_STRING=${CLAVIS_STORAGE_CONNECTION_STRING}
CLAVIS_ATTACHMENTS_CONTAINER=${CLAVIS_ATTACHMENTS_CONTAINER}

RESEND_API_KEY=${RESEND_API_KEY:-}
# Quoted because it contains <...>. Compose strips the quotes when it
# interpolates, but an unquoted value makes the file impossible to \`source\`
# from a shell — which is the same trap the repository root .env already
# documents.
MAIL_FROM="${MAIL_FROM:-Clavis <onboarding@resend.dev>}"
MAIL_ENABLED=${MAIL_ENABLED:-true}

LOG_LEVEL=${LOG_LEVEL:-info}
CACHE_TTL_SECONDS=${CACHE_TTL_SECONDS:-60}
MAX_UPLOAD_BYTES=${MAX_UPLOAD_BYTES:-10485760}
EOF
chmod 600 "$STAGE/.env"

# Catch a missing substitution here rather than on the host, where the symptom
# is a compose file that refuses to parse two minutes into a deploy.
docker compose --project-directory "$STAGE" config -q

# Explicit modes, because `umask 077` above would otherwise ship everything as
# 0600 and two containers could not read what they need:
#
#   * Traefik runs as root but with cap_drop: ALL, which takes CAP_DAC_OVERRIDE
#     away — so root can no longer read a file it does not own.
#   * the Keycloak import container runs as uid 1000 and has to read the realm.
#
# Confidentiality comes from the host instead: reconcile.sh keeps
# /opt/clavis/stack at 0700 root-owned, so nothing here is reachable by a non-root
# user on the droplet.
find "$STAGE" -type d -exec chmod 0755 {} +
find "$STAGE" -type f -exec chmod 0644 {} +
# The one file that really is a secret, and only root reads it.
chmod 0600 "$STAGE/.env"

tar -czf dist/bundle.tar.gz -C "$STAGE" .

# `release` is what the host compares. It names the bundle too, so every deploy
# is a new blob and blobfuse2 has no cached content to serve in its place.
cat > dist/current.json <<EOF
{
  "release": "${DEPLOY_RELEASE}",
  "commit": "${DEPLOY_SHA}",
  "bundle": "${DEPLOY_RELEASE}.tar.gz",
  "images": {
    "api": "${CLAVIS_API_IMAGE}",
    "app": "${CLAVIS_APP_IMAGE}",
    "auth": "${CLAVIS_AUTH_IMAGE}"
  }
}
EOF

echo "==> bundle ready ($(stat -c %s dist/bundle.tar.gz) bytes) for ${DEPLOY_RELEASE}"
