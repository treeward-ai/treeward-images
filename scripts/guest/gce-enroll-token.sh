#!/usr/bin/env bash
# Boot-time GCP Secret Manager bootstrapper for GCE Shirudo VMs.
#
# Installed at /usr/local/sbin/treeward-gce-enroll and invoked by
# treeward-gce-enroll.service BEFORE treeward-lab-agent-env.service and
# treeward-agent.service.
#
# Fetches the fleet enroll token from GCP Secret Manager using the VM's
# attached service account (no secrets are ever baked into the image) and
# renders /etc/treeward/agent.env (0600) and /etc/treeward/connector.env (0600)
# if they do not already exist.
set -euo pipefail

META_URL="http://metadata.google.internal/computeMetadata/v1"
META_HDR="Metadata-Flavor: Google"

log() { printf '[treeward-gce-enroll] %s\n' "$*"; }
die() { printf '[treeward-gce-enroll] ERROR: %s\n' "$*" >&2; exit 1; }

meta_get() {
  local path="$1"
  curl -fsS --connect-timeout 3 --max-time 5 -H "$META_HDR" "${META_URL}/${path}" 2>/dev/null || true
}

fetch_secret() {
  local project="$1"
  local secret_name="$2"
  local version="${3:-latest}"

  if command -v gcloud >/dev/null 2>&1; then
    gcloud secrets versions access "$version" \
      --secret="$secret_name" \
      --project="$project" 2>/dev/null && return 0
  fi

  local token_json access_token payload_b64
  token_json="$(meta_get "instance/service-accounts/default/token")"
  [[ -n "$token_json" ]] || return 1
  access_token="$(printf '%s' "$token_json" | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')"
  [[ -n "$access_token" ]] || return 1

  payload_b64="$(curl -fsS --connect-timeout 5 --max-time 15 \
    -H "Authorization: Bearer ${access_token}" \
    "https://secretmanager.googleapis.com/v1/projects/${project}/secrets/${secret_name}/versions/${version}:access" \
    | sed -n 's/.*"data"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
  [[ -n "$payload_b64" ]] || return 1
  printf '%s' "$payload_b64" | base64 -d
}

PROJECT_ID="$(meta_get "project/project-id")"
[[ -n "$PROJECT_ID" ]] || die "not running on GCE or metadata server unreachable"

ENROLL_SECRET="$(meta_get "instance/attributes/treeward-enroll-secret")"
ENROLL_SECRET="${ENROLL_SECRET:-treeward-gcp-lab-enroll-token}"

LOCAL_TOKEN_SECRET="$(meta_get "instance/attributes/treeward-local-token-secret")"
CONNECTOR_URL="$(meta_get "instance/attributes/treeward-connector-url")"
CONNECTOR_URL="${CONNECTOR_URL:-http://127.0.0.1:8090}"

API_URL="$(meta_get "instance/attributes/treeward-api-url")"
API_URL="${API_URL:-https://api.treeward.ai}"

install -d -o root -g root -m 0755 /etc/treeward

if [[ ! -s /etc/treeward/connector.env ]]; then
  ENROLL_TOKEN="$(fetch_secret "$PROJECT_ID" "$ENROLL_SECRET" || true)"
  if [[ -z "$ENROLL_TOKEN" ]]; then
    log "Secret '${ENROLL_SECRET}' not readable in project '${PROJECT_ID}'; skipping connector.env generation (fail-closed)."
  else
    LOCAL_TOKEN=""
    if [[ -n "$LOCAL_TOKEN_SECRET" ]]; then
      LOCAL_TOKEN="$(fetch_secret "$PROJECT_ID" "$LOCAL_TOKEN_SECRET" || true)"
    fi
    if [[ -z "$LOCAL_TOKEN" ]]; then
      # Ephemeral per-boot shared token between local connector and local agent.
      LOCAL_TOKEN="$(od -An -tx1 -N 32 /dev/urandom | tr -d ' \n')"
    fi

    umask 077
    cat > /etc/treeward/connector.env <<EOF
TREEWARD_API_URL=${API_URL}
TREEWARD_ENROLL_TOKEN=${ENROLL_TOKEN}
TREEWARD_LOCAL_TOKEN=${LOCAL_TOKEN}
EOF
    chmod 0600 /etc/treeward/connector.env
    log "Rendered /etc/treeward/connector.env from Secret Manager (${ENROLL_SECRET})."

    if [[ ! -s /etc/treeward/agent.env ]]; then
      cat > /etc/treeward/agent.env <<EOF
TREEWARD_CONNECTOR_URL=${CONNECTOR_URL}
TREEWARD_LOCAL_TOKEN=${LOCAL_TOKEN}
SHIRUDO_UPATCH_DIR=/var/lib/treeward-agent/upatches
SHIRUDO_STATE_DIR=/var/lib/treeward-agent
SHIRUDO_RUNTIME_BIN=/usr/local/bin/shirudo-runtime
EOF
      chmod 0600 /etc/treeward/agent.env
      log "Rendered /etc/treeward/agent.env."
    fi
  fi
else
  log "/etc/treeward/connector.env already present; leaving untouched."
fi
