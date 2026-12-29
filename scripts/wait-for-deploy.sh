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

# Under the staging resolver the chain is signed by Let's Encrypt's test CA and
# is not in any trust store. Certificate VALIDITY is asserted separately, by
# smoke-production.sh; here we only need to reach the service.
INSECURE=""
[ "${CLAVIS_CERT_RESOLVER:-staging}" = "staging" ] && INSECURE="-k"

echo "Waiting for https://${CLAVIS_APP_FQDN} to serve ${DEPLOY_RELEASE} (up to ${TIMEOUT_SECONDS}s)"

deadline=$(( SECONDS + TIMEOUT_SECONDS ))
last=""
while [ "$SECONDS" -lt "$deadline" ]; do
  # The release the host is actually serving, published into the SPA's runtime
  # configuration at container start.
  #
  # Waiting on health alone is not enough, and that is not hypothetical: the
  # PREVIOUS deployment answers /api/health perfectly well, so the wait returned
  # immediately and the smoke suite ran against the old stack — passing, or
  # failing, for reasons that had nothing to do with what was just published.
  served=$(curl -s $INSECURE --max-time 10 "https://${CLAVIS_APP_FQDN}/config.js" 2>/dev/null \
    | sed -n "s/.*release: *'\([^']*\)'.*/\1/p")

  if [ "$served" = "$DEPLOY_RELEASE" ]; then
    ready=$(curl -s $INSECURE --max-time 10 "https://${CLAVIS_API_FQDN}/api/health/ready" 2>/dev/null)
    status=$(printf '%s' "$ready" | jq -r '.status // empty' 2>/dev/null)
    if [ "$status" = "ok" ]; then
      echo "Converged after $((SECONDS))s: serving ${served}, readiness ok."
      exit 0
    fi
    state="serving the new release, readiness=${status:-<not json>}"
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
