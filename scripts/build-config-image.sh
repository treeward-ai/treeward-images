#!/usr/bin/env bash
set -euo pipefail

# Build and verify a dm-verity signed Shirudo config image carrying a customer's
# vouched operator certificate. Customer signing keys stay on the operator host.
#
# Usage:
#   build-config-image.sh \
#     --shirudo-dir <path-to-shirudo> \
#     --config-dir <dir-with-etc-shirudo-files> \
#     --trusted-cert <operator-cert.der> \
#     --trusted-vouch <operator.vouch> \
#     --signing-keys-dir <dm-verity-config-signing-keys-dir> \
#     --output <output-prefix>

SHIRUDO_DIR=""
CONFIG_DIR=""
TRUSTED_CERT=""
TRUSTED_VOUCH=""
SIGNING_KEYS_DIR=""
OUTPUT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --shirudo-dir) SHIRUDO_DIR="$2"; shift 2 ;;
    --config-dir) CONFIG_DIR="$2"; shift 2 ;;
    --trusted-cert) TRUSTED_CERT="$2"; shift 2 ;;
    --trusted-vouch) TRUSTED_VOUCH="$2"; shift 2 ;;
    --signing-keys-dir) SIGNING_KEYS_DIR="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

for v in SHIRUDO_DIR CONFIG_DIR TRUSTED_CERT TRUSTED_VOUCH SIGNING_KEYS_DIR OUTPUT; do
  [[ -n "${!v}" ]] || { echo "missing required flag for $v" >&2; exit 2; }
done

SHIRUDO_BIN="${SHIRUDO_BIN:-$SHIRUDO_DIR/shirudo}"
SHIRUDO_BUILD="${SHIRUDO_BUILD:-$SHIRUDO_DIR/tools/shirudo-build/shirudo-build}"
GEN_IMAGE="$SHIRUDO_DIR/tools/gen-image/shirudo-gen-image"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/etc/shirudo" "$WORK/keys/trusted" "$WORK/keys/revoked"
cp -a "$CONFIG_DIR/." "$WORK/etc/shirudo/"

FP=$("$SHIRUDO_BIN" bpm key fingerprint "$TRUSTED_CERT")
cp "$TRUSTED_CERT" "$WORK/keys/trusted/$FP.der"
cp "$TRUSTED_VOUCH" "$WORK/keys/trusted/$FP.vouch"

"$GEN_IMAGE" \
  --source "$WORK" \
  --output "$OUTPUT" \
  --keys-dir "$SIGNING_KEYS_DIR" \
  --builder "$SHIRUDO_BUILD"

SHIRUDO_BUILD="$SHIRUDO_BUILD" "$SHIRUDO_BIN" image verify "$OUTPUT" \
  --cert "$SIGNING_KEYS_DIR/cert.der"
