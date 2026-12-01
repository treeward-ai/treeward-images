#!/usr/bin/env bash
# Idempotent guest-side scrub script for GCE Shirudo golden base images.
#
# Run as root on the builder VM immediately before stopping it and cutting the
# GCE image (`treeward-shirudo-base-v1`). Ensures no enroll tokens, node
# identity, SSH host keys, machine-id, cloud-init state, or transient vTPM /
# Shirudo state are ever baked into the shared image.
set -euo pipefail

DRY_RUN=0

log() { printf '[scrub-base-image] %s\n' "$*"; }
die() { printf '[scrub-base-image] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Usage:
  scrub-base-image.sh [--dry-run]

Options:
  --dry-run    Print scrub actions without modifying the filesystem.
  -h, --help   Show this help message.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (use --help)" ;;
  esac
done

run() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "[dry-run] $*"
  else
    "$@"
  fi
}

if [[ "$DRY_RUN" -eq 0 && "${EUID:-$(id -u)}" -ne 0 ]]; then
  die "must be run as root (or pass --dry-run)"
fi

log "Stopping Treeward services before scrub..."
if command -v systemctl >/dev/null 2>&1; then
  for svc in treeward-agent treeward-connector treeward-lab-agent-env treeward-gce-enroll; do
    if systemctl is-active --quiet "${svc}.service" 2>/dev/null; then
      run systemctl stop "${svc}.service" || true
    fi
  done
fi

log "Wiping Treeward secrets, enroll tokens, and per-node identity..."
# Never bake /etc/treeward/agent.env, connector.env, or node identity into the image.
# Preserve /etc/treeward/agent.env.example and systemd drop-ins (e.g. TREEWARD_TREE_PUBKEY).
run rm -f \
  /etc/treeward/agent.env \
  /etc/treeward/connector.env \
  /etc/treeward/enroll.token \
  /etc/treeward/identity \
  /etc/treeward/identity.json \
  /etc/treeward/*.key \
  /etc/treeward/*.pem
run rm -rf /var/lib/treeward-agent/* /var/lib/treeward-connector/*

log "Wiping transient vTPM and Shirudo runtime state (preserving /var/lib/shirudo/images/)..."
run rm -rf \
  /var/lib/shirudo/config-update \
  /var/lib/shirudo/config-update.* \
  /var/lib/shirudo/eventlog \
  /var/lib/shirudo/eventlog.* \
  /var/lib/shirudo/state \
  /var/lib/shirudo/state.* \
  /run/shirudo/*

log "Verifying no private key material (*.pem) remains in Shirudo or Treeward paths..."
if [[ "$DRY_RUN" -eq 0 ]]; then
  for dir in /etc/shirudo /var/lib/shirudo /etc/treeward /usr/local/bin /usr/local/sbin; do
    [[ -d "$dir" ]] || continue
    find "$dir" -name '*.pem' -delete 2>/dev/null || true
    if find "$dir" -name '*.pem' 2>/dev/null | grep -q .; then
      die "private key material (*.pem) still present under ${dir}"
    fi
  done
else
  log "[dry-run] would delete and verify absence of *.pem under /etc/shirudo /var/lib/shirudo /etc/treeward /usr/local/bin /usr/local/sbin"
fi

log "Resetting machine-id and D-Bus machine-id..."
if [[ "$DRY_RUN" -eq 1 ]]; then
  log "[dry-run] truncate -s 0 /etc/machine-id"
  log "[dry-run] rm -f /var/lib/dbus/machine-id"
else
  : > /etc/machine-id
  rm -f /var/lib/dbus/machine-id
fi

log "Removing SSH host keys (regenerated on first boot)..."
run rm -f /etc/ssh/ssh_host_*

log "Cleaning cloud-init state..."
if command -v cloud-init >/dev/null 2>&1; then
  run cloud-init clean --logs --seed || true
fi
run rm -rf /var/lib/cloud/instances/* /var/lib/cloud/instance /var/lib/cloud/data/*

log "Cleaning shell history, temporary files, and journald logs..."
run rm -f /root/.bash_history /home/*/.bash_history
run rm -rf /tmp/* /var/tmp/*
if command -v journalctl >/dev/null 2>&1; then
  run journalctl --rotate || true
  run journalctl --vacuum-time=1s || true
fi

run sync
log "Scrub complete. Safe to power off and capture GCE image."
