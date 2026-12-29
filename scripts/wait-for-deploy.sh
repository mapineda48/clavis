#!/usr/bin/env bash
# =============================================================================
# Waits until the droplet has converged on the release just published.
#
# There is nothing to poll on the host itself — no port is open for it — so this
# polls the public surface instead and matches the release the SPA reports. Not
# the commit: a droplet created a moment ago first converges on whatever was
# published last, which may well be this same commit with an expired storage SAS.
# =============================================================================
set -uo pipefail

: "${CLAVIS_APP_FQDN:?}"
: "${CLAVIS_API_FQDN:?}"
: "${DEPLOY_RELEASE:?}"

# Long enough for the slowest honest path: a droplet still running cloud-init,
# converging on the previous release first, and Keycloak building its schema in an
# empty database. A healthy host answers in two or three minutes.
TIMEOUT_SECONDS="${DEPLOY_TIMEOUT_SECONDS:-1500}"
INTERVAL=10

# How long the new release may go without a certificate of its own. An order takes
# well under a minute, and a failed one is never retried (see below).
CERT_GRACE_SECONDS=300

# Reads the release through whatever certificate is there, under either resolver:
# telling "not deployed yet" from "deployed without a certificate" takes reading
# it through a bad one.
fetch() { curl -sk --max-time 10 "$1" 2>/dev/null; }

# Readiness is what ends the wait, so in production it has to come over a
# certificate a browser would accept. Otherwise a stored certificate that expired
# while the stack was down passes here and fails the smoke test a second later,
# with its renewal still in flight. Staging certificates are never trusted.
READY_INSECURE=""
[ "${CLAVIS_CERT_RESOLVER:-staging}" = "staging" ] && READY_INSECURE="-k"
# shellcheck disable=SC2086  # empty on purpose under production
fetch_ready() { curl -s $READY_INSECURE --max-time 10 "$1" 2>/dev/null; }

# Traefik answers with this one whenever it has none for the name. Nothing else
# looks wrong: the containers are healthy and every route works.
default_certificate() {
  echo | timeout 10 openssl s_client -connect "$1:443" -servername "$1" 2>/dev/null \
    | openssl x509 -noout -subject 2>/dev/null | grep -qi 'TRAEFIK DEFAULT CERT'
}

echo "Waiting for https://${CLAVIS_APP_FQDN} to serve ${DEPLOY_RELEASE} (up to ${TIMEOUT_SECONDS}s)"

deadline=$(( SECONDS + TIMEOUT_SECONDS ))
last=""
bare_since=""
while [ "$SECONDS" -lt "$deadline" ]; do
  # The release the host is actually serving, published into the SPA's runtime
  # configuration at container start.
  #
  # Waiting on health alone is not enough, and that is not hypothetical: the
  # PREVIOUS deployment answers /api/health perfectly well, so the wait returned
  # immediately and the smoke suite ran against the old stack — passing, or
  # failing, for reasons that had nothing to do with what was just published.
  served=$(fetch "https://${CLAVIS_APP_FQDN}/config.js" \
    | sed -n "s/.*release: *'\([^']*\)'.*/\1/p")

  if [ "$served" = "$DEPLOY_RELEASE" ] && default_certificate "$CLAVIS_APP_FQDN"; then
    bare_since="${bare_since:-$SECONDS}"
    if [ $(( SECONDS - bare_since )) -ge "$CERT_GRACE_SECONDS" ]; then
      echo "The new release is up, but Traefik has no certificate for ${CLAVIS_APP_FQDN} and is" >&2
      echo "answering with its built-in one. The ACME order failed, and Traefik does not" >&2
      echo "retry a failed order until it restarts." >&2
      echo "To recover: check that the three names resolve to the droplet, then run Deploy" >&2
      echo "again, which recreates Traefik. If it fails twice, read Traefik's log before a" >&2
      echo "third attempt: Let's Encrypt limits failed validations." >&2
      exit 1
    fi
    state="serving the new release, but with Traefik's built-in certificate"
  elif [ "$served" = "$DEPLOY_RELEASE" ]; then
    bare_since=""
    ready=$(fetch_ready "https://${CLAVIS_API_FQDN}/api/health/ready")
    status=$(printf '%s' "$ready" | jq -r '.status // empty' 2>/dev/null)
    if [ "$status" = "ok" ]; then
      echo "Converged after $((SECONDS))s: serving ${served}, readiness ok."
      exit 0
    fi
    state="serving the new release, readiness=${status:-<no trusted answer yet>}"
  elif [ -n "$served" ]; then
    state="still serving ${served}"
  else
    state="no runtime configuration yet"
  fi

  [ "$state" != "$last" ] && echo "  [$SECONDS s] ${state}"
  last="$state"
  sleep "$INTERVAL"
done

echo "The deployment never became ready within ${TIMEOUT_SECONDS}s." >&2
echo "The host polls every 60s, so a bundle published moments ago may simply" >&2
echo "not have been picked up; check the droplet's clavis-deploy.service." >&2
exit 1
