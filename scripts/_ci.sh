#!/usr/bin/env bash
# =============================================================================
# Helpers for the steps of infra.yml and deploy.yml.
#
# Not meant to be run directly: each step `source`s this file. Actions logs of a
# public repository are public, so anything secret that is fetched or minted at
# run time (GitHub only masks what it stores) goes through `mask` BEFORE another
# command gets a chance to print it.
# =============================================================================

# Tells the runner to replace each value with *** from here on. `%` is escaped
# because the runner unescapes command data: a value holding a literal `%25`
# would otherwise be registered as something else and printed in clear.
mask() {
  local value
  for value in "$@"; do
    if [ -n "$value" ]; then echo "::add-mask::${value//%/%25}"; fi
  done
}

url_decode() { printf '%b' "${1//%/\\x}"; }

# The state's storage account is a partial backend setting: the name is
# confidential and this repository is not. $1 = stack directory.
tf_init() {
  if [ -z "${TFSTATE_STORAGE_ACCOUNT:-}" ]; then
    echo "::error::The TFSTATE_STORAGE_ACCOUNT secret is missing from the production environment."
    return 1
  fi
  terraform -chdir="$1" init -lockfile=readonly \
    -backend-config="storage_account_name=${TFSTATE_STORAGE_ACCOUNT}"
}

# Reads the platform stack's outputs. `platform_init` first, then one call per
# output. Emptiness is an error of its own because `terraform output -raw`
# prints nothing and exits 0 against a state that was never applied.
PLATFORM_DIR="${GITHUB_WORKSPACE:-.}/infra/terraform/platform"

platform_init() { tf_init "$PLATFORM_DIR" >/dev/null; }

platform_output() {
  local value
  value=$(terraform -chdir="$PLATFORM_DIR" output -raw "$1") || return 1
  if [ -z "$value" ]; then
    echo "::error::The platform stack has no ${1}: it has not been applied. See docs/deployment.md." >&2
    return 1
  fi
  printf '%s' "$value"
}

# Whether a stack's state holds the droplet. $1 = stack directory, already
# initialised. Leaves `true` or `false` in DROPLET_EXISTS, and fails when the
# state cannot be READ, which must never pass for "no droplet". The date that
# droplet's storage access ends goes in DROPLET_SAS_EXPIRES_AT, empty when the
# apply that created it never got as far as recording one.
#
# The resources, not the outputs: when a replacement fails halfway, the outputs
# still describe the droplet that is gone.
#
# `state pull` rather than `state list`, because the latter exits 1 both for a
# state that does not exist yet and for one it cannot read. The whole state goes
# through a pipe and is never printed.
droplet_in_state() {
  local state
  state=$(terraform -chdir="$1" state pull) || return 1
  # shellcheck disable=SC2034  # read by the step that sources this file
  DROPLET_EXISTS=$(printf '%s' "$state" | jq -rs '[.[].resources[]?
    | select(.type == "digitalocean_droplet" and .name == "main") | .instances[]?] | length > 0') || return 1
  # shellcheck disable=SC2034
  DROPLET_SAS_EXPIRES_AT=$(printf '%s' "$state" | jq -rs '[.[].resources[]?
    | select(.type == "terraform_data" and .name == "deploy_sas_expiry")
    | .instances[0]?.attributes.output.value // empty] | first // empty')
}

# Mints a SAS for one container. $1 = account, $2 = container, $3 = permissions,
# which should be the fewest its holder can work with.
# Leaves it in SAS_TOKEN and its expiry in SAS_EXPIRES_AT instead of printing it.
#
# A user delegation SAS is the only kind available: the account has shared keys
# disabled. Azure caps it at seven days counted from the moment the delegation
# key is requested, so asking for exactly seven races the clock. The hour of
# slack is what keeps that from failing.
mint_container_sas() {
  local signature
  if [ -z "$1" ] || [ -z "$2" ] || [ -z "$3" ]; then
    echo "::error::mint_container_sas needs an account, a container and permissions."
    return 1
  fi
  # The identity can write to the whole account, so nothing on Azure's side would
  # stop a mix-up from handing a disposable host every demo's Terraform state.
  case "$2" in
    clavis-*) ;;
    *) echo "::error::Refusing to mint a SAS for '${2}': it is not one of this repository's containers."; return 1 ;;
  esac
  SAS_EXPIRES_AT=$(date -u -d '+6 days +23 hours' '+%Y-%m-%dT%H:%MZ')
  SAS_TOKEN=$(az storage container generate-sas --as-user --auth-mode login \
    --account-name "$1" --name "$2" \
    --permissions "$3" --https-only --expiry "$SAS_EXPIRES_AT" -o tsv)
  if [ -z "$SAS_TOKEN" ]; then
    echo "::error::Azure returned an empty SAS."
    return 1
  fi
  # The signature on its own as well, encoded and decoded: masking matches exact
  # text, and a tool that logs a URL may print either form.
  signature=$(printf '&%s' "$SAS_TOKEN" | sed -n 's/.*&sig=\([^&]*\).*/\1/p')
  mask "$SAS_TOKEN" "$signature" "$(url_decode "$signature")"
}

# Masks a connection string and every part of it that is useful alone.
mask_database_url() {
  local rest="${1#*://}" userinfo host password
  userinfo="${rest%%@*}"
  password="${userinfo#*:}"
  host="${rest#*@}"
  mask "$1" "$password" "$(url_decode "$password")" "${host%%/*}"
}
