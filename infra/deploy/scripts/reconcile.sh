#!/usr/bin/env bash
# =============================================================================
# Brings the running stack in line with the desired state published to blob.
#
# This is the entire deployment trigger. GitHub Actions writes current.json and
# a bundle to a private container; a timer on this host notices within a minute.
# Nothing ever connects TO the droplet, so no port is open for deployment and no
# private key lives in GitHub.
#
# Rolling back is rewriting current.json.
# =============================================================================
set -euo pipefail

# shellcheck disable=SC1091
. /etc/clavis/deploy.env

MOUNT=/mnt/deploy
BASE="${MOUNT}/${CLAVIS_DEPLOY_PREFIX}"
STACK=/opt/clavis/stack
STATE=/var/lib/clavis/deployed-release

log() { echo "reconcile: $*"; }

# A failed blobfuse2 mount leaves /mnt/deploy as an ordinary empty directory, so
# without this guard the script would read "nothing published", exit 0 and
# report success forever while deploys silently stopped happening.
mountpoint -q "$MOUNT" || { echo "reconcile: $MOUNT is not a mount point" >&2; exit 1; }

# The pointer is read over HTTPS, NOT through the mount, and that is the single
# most important line in this script.
#
# blobfuse2 caches file CONTENT. current.json is overwritten in place on every
# deploy, keeping its name and roughly its size, and the cached copy is served
# long after the blob changed — measured on this host: the directory listing
# showed the new bundle while the pointer still returned the previous commit
# nineteen minutes later. Deploys simply stop happening, and nothing reports an
# error, because from the host's point of view there is nothing new to do.
#
# The bundle itself still comes through the mount: its name carries the release,
# so a new deploy is a new filename and stale content is impossible.
# One cleanup handler for the whole script: a second `trap ... EXIT` would
# silently replace this one and leak the staging directory.
CURRENT_JSON=$(mktemp)
work=""
# `return 0` is load-bearing: an EXIT trap whose last command fails REPLACES the
# script's exit status. Without it, `[ -n "$work" ]` on the already-converged
# path — where $work was never set — turned a clean `exit 0` into a silent
# exit 1, and systemd reported the timer as failing every minute while the
# stack was in fact perfectly healthy.
cleanup() {
  rm -f "$CURRENT_JSON"
  [ -n "$work" ] && rm -rf "$work"
  return 0
}
trap cleanup EXIT

SAS=$(sed -n 's/^[[:space:]]*sas:[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' /etc/blobfuse2.yaml)
status=000
code=""
if [ -n "$SAS" ]; then
  POINTER_URL="https://${CLAVIS_STORAGE_ACCOUNT}.blob.core.windows.net/${CLAVIS_DEPLOY_CONTAINER}/${CLAVIS_DEPLOY_PREFIX}/current.json?${SAS#\?}"
  # No -f: the status is the answer, and curl still exits non-zero (and prints
  # 000) when there was no answer at all.
  answer=$(curl -sS --max-time 30 -H 'Cache-Control: no-cache' -o "$CURRENT_JSON" \
    -w '%{http_code} %header{x-ms-error-code}' "$POINTER_URL") || true
  read -r status code <<<"$answer" || true
fi

case "$status" in
  200) ;;
  # Only a missing BLOB means that nothing was published. The container missing
  # is a 404 as well, and that one is a broken installation.
  404)
    if [ "$code" = BlobNotFound ]; then log "no desired state published yet"; exit 0; fi
    echo "reconcile: the deploy container cannot be read (HTTP 404 ${code:-without an error code})" >&2
    exit 1 ;;
  # The SAS lives seven days and this host cannot renew it: it was delivered in
  # user-data, which is immutable. Falling back to the mount would be worse than
  # useless, because the mount uses the same SAS: every read fails there too, and
  # "the pointer is not there" used to be read as "nothing published", exit 0,
  # every minute, for ever. The running stack is unaffected, so fail and say so.
  401|403)
    echo "reconcile: storage refused this host's SAS (HTTP ${status} ${code}); it has most likely expired. Run Infra with action=apply and replace_droplet=true." >&2
    exit 1 ;;
  # Anything else is the network or Azure having a moment, and the mount is
  # worth a try only on a host that has nothing yet. Once a release is recorded,
  # a stale pointer names an OLDER one, and following it would roll the stack
  # back. Staying put costs a minute; the timer asks again.
  *)
    if [ -s "$STATE" ]; then
      echo "reconcile: could not read the pointer over HTTPS (HTTP ${status}); staying on $(cat "$STATE")" >&2
      exit 1
    fi
    log "could not read the pointer over HTTPS (HTTP ${status}); falling back to the mount (may be stale)"
    [ -s "${BASE}/current.json" ] || { echo "reconcile: the pointer is not readable through the mount either" >&2; exit 1; }
    cp "${BASE}/current.json" "$CURRENT_JSON" ;;
esac

# The release, not the commit. A bundle also carries configuration and a storage
# SAS that expires, so the same commit published again IS something new to do;
# comparing commits is how a re-deploy used to be ignored for ever.
release=$(jq -r '.release // empty' "$CURRENT_JSON")
bundle=$(jq -r '.bundle // empty' "$CURRENT_JSON")
[ -n "$release" ] && [ -n "$bundle" ] || { echo "reconcile: current.json is malformed" >&2; exit 1; }

# Converged means every DECLARED service is running — a SUBSET test, not set
# equality, and the difference is a live stack: `config --services` filters
# out profiled one-shots (keycloak-import) but `ps` does NOT, and `--rm`
# cleanup is client-side, so a reconcile killed mid-import (TimeoutStartSec)
# leaves that container running. Equality would then read "not converged"
# forever and re-run the full path — realm import included — every minute,
# killing every live session each cycle, on a host nothing can SSH into.
#
# The old "at least one container answers" test failed the other way: a stack
# that lost its api to an OOM kill still matched the recorded release and read
# as "nothing to do" while the timer reported success. A missing service is
# logged BY NAME, because otherwise a convergence loop looks exactly like a
# normal deploy in the journal.
running() {
  [ -f "${STACK}/docker-compose.yml" ] || return 1
  local expected actual missing
  expected=$(docker compose --project-directory "$STACK" config --services 2>/dev/null | sort) || return 1
  actual=$(docker compose --project-directory "$STACK" ps --status running --format '{{.Service}}' 2>/dev/null | sort -u) || return 1
  [ -n "$expected" ] || return 1
  missing=$(comm -23 <(printf '%s\n' "$expected") <(printf '%s\n' "$actual"))
  [ -z "$missing" ] && return 0
  log "not converged: not running: $(printf '%s' "$missing" | tr '\n' ' ')"
  return 1
}

if [ -f "$STATE" ] && [ "$(cat "$STATE")" = "$release" ] && running; then
  log "already on ${release}, nothing to do"
  exit 0
fi

log "converging on ${release}"

BUNDLE_PATH="${BASE}/bundles/${bundle}"
[ -s "$BUNDLE_PATH" ] || { echo "reconcile: bundle $BUNDLE_PATH is missing" >&2; exit 1; }

# The bundle carries the rendered realm and the .env: every secret this stack
# needs. Nothing here may become world-readable.
umask 077
work="$(mktemp -d /opt/clavis/.stage.XXXXXX)"

tar -xzf "$BUNDLE_PATH" -C "$work"

for required in docker-compose.yml .env traefik/traefik.yml traefik/dynamic/stack.yml realm/realm-clavis.json; do
  [ -e "${work}/${required}" ] || { echo "reconcile: bundle is missing ${required}" >&2; exit 1; }
done

# Fail before touching the running stack if the file would not parse.
docker compose --project-directory "$work" config -q

# 0700 root-owned: this directory is what keeps the bundle private. The files
# inside carry their own modes from the bundle, which are deliberately readable
# by the containers that need them — Traefik runs without CAP_DAC_OVERRIDE and
# the Keycloak import container runs as uid 1000.
install -d -m 0700 -o root -g root "$STACK"

# Copy OVER the existing tree; never `rm -rf` it first.
#
# Traefik bind-mounts ./traefik/dynamic and ./traefik/traefik.yml, and a bind
# mount is resolved to an inode when the container starts. Deleting and
# recreating those paths leaves the running container pointed at something that
# no longer exists — observed as "reading directory /etc/traefik/dynamic: no
# such file or directory" while Traefik happily kept serving the previous
# configuration. `cp` truncates in place, so the inodes survive.
cp -a "${work}/." "$STACK/"

# Then drop only the files the new bundle no longer ships, leaving directories
# alone.
(cd "$STACK" && find . -type f -printf '%P\n') | while IFS= read -r rel; do
  [ -e "${work}/${rel}" ] || rm -f "${STACK:?}/${rel}"
done

chmod 0700 "$STACK"
chmod 0600 "${STACK}/.env"

cd "$STACK"

log "pulling images by digest"
docker compose pull --quiet

# Realm convergence, before anything serves traffic.
#
# `start --import-realm` is hard-wired to IGNORE_EXISTING: against a database
# that outlives the host it imports once and skips silently ever after, so the
# realm would freeze at whatever the first droplet produced while every later
# deploy reported success. `import --override` is what actually converges, and
# it runs as a one-shot under a compose profile so it can never be part of `up`.
log "converging the realm"
docker compose --profile import run --rm --no-deps keycloak-import

# --force-recreate, deliberately. Compose only recreates a container whose
# service definition changed, and Traefik's does not change between deploys —
# only the files it reads do. Its static configuration is read once at startup
# and never re-watched, so without this a resolver or entry-point change is
# published, reported as deployed, and silently never applied.
log "starting"
docker compose up -d --force-recreate --remove-orphans --wait --wait-timeout 300

printf '%s' "$release" > "$STATE"
log "converged on ${release}"

# Free the disk the previous release's images are holding. The droplet is small
# and every deploy adds three more layers sets.
docker image prune -af --filter "until=24h" >/dev/null 2>&1 || true
