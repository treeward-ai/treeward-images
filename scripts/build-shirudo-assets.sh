#!/usr/bin/env bash
# Build the signed Shirudo image asset bundle consumed by prepare-image.sh.
#
# Mirrors shirudo's .github/scripts/build-image-assets.sh so local builds produce
# the same bundle layout as CI:
#   shirudo-target, initial.{img,verity,roothash,p7s}, runtime.{img,verity,roothash,p7s},
#   runtime-service.conf, initrd-bootstrap.conf
#
# Key handling:
#   * Default: a THROWAWAY config signing key is generated in a private temp dir and
#     deleted when the script exits (demo / evaluation bundles; no later config updates).
#   * --config-keys-dir <dir>: use an existing config signing key (customer-held) so the
#     operator can sign later config updates. The key never leaves that directory.
#   * --additional-config-cert <der>: embed an extra public config cert in runtime.img
#     (dual-cert takeover pattern).
#
# Usage:
#   build-shirudo-assets.sh \
#     --shirudo-dir <path-to-shirudo-checkout> \
#     --shirudo-target <path-to-built-shirudo-target> \
#     --output-dir <dir>
set -euo pipefail

SHIRUDO_DIR=""
SHIRUDO_TARGET=""
OUTPUT_DIR=""
CONFIG_KEYS_DIR=""
ADDITIONAL_CONFIG_CERT=""
BPF_CERT=""
SHIRUDO_BIN=""
SHIRUDO_BUILD=""

log() { printf '[build-shirudo-assets] %s\n' "$*"; }
die() { printf '[build-shirudo-assets] ERROR: %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --shirudo-dir) SHIRUDO_DIR="$2"; shift 2 ;;
    --shirudo-target) SHIRUDO_TARGET="$2"; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --config-keys-dir) CONFIG_KEYS_DIR="$2"; shift 2 ;;
    --additional-config-cert) ADDITIONAL_CONFIG_CERT="$2"; shift 2 ;;
    --bpf-cert) BPF_CERT="$2"; shift 2 ;;
    --shirudo-bin) SHIRUDO_BIN="$2"; shift 2 ;;
    --shirudo-build) SHIRUDO_BUILD="$2"; shift 2 ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[[ -n "$SHIRUDO_DIR" ]] || die "missing --shirudo-dir"
[[ -n "$SHIRUDO_TARGET" ]] || die "missing --shirudo-target"
[[ -n "$OUTPUT_DIR" ]] || die "missing --output-dir"
[[ -x "$SHIRUDO_TARGET" ]] || die "--shirudo-target is not executable: ${SHIRUDO_TARGET}"

SHIRUDO_BIN="${SHIRUDO_BIN:-$SHIRUDO_DIR/shirudo}"
SHIRUDO_BUILD="${SHIRUDO_BUILD:-$SHIRUDO_DIR/tools/shirudo-build/shirudo-build}"
GEN_IMAGE="$SHIRUDO_DIR/tools/gen-image/shirudo-gen-image"
GEN_RUNTIME="$SHIRUDO_DIR/tools/gen-image/shirudo-gen-runtime"
CONFIG_ROOT="$SHIRUDO_DIR/infra/image-inputs/config-root"
RUNTIME_CONF="$SHIRUDO_DIR/infra/image-inputs/runtime-root/etc/shirudo/shirudo.conf"
BPF_CERT="${BPF_CERT:-$SHIRUDO_DIR/infra/certs/shirudo.der}"

for f in "$SHIRUDO_BIN" "$SHIRUDO_BUILD" "$GEN_IMAGE" "$GEN_RUNTIME"; do
  [[ -x "$f" ]] || die "missing executable: $f"
done
for f in "$CONFIG_ROOT" "$RUNTIME_CONF" "$BPF_CERT"; do
  [[ -e "$f" ]] || die "missing Shirudo input: $f"
done
if [[ -n "$ADDITIONAL_CONFIG_CERT" ]]; then
  [[ -s "$ADDITIONAL_CONFIG_CERT" ]] || die "missing --additional-config-cert: $ADDITIONAL_CONFIG_CERT"
  openssl x509 -inform DER -in "$ADDITIONAL_CONFIG_CERT" -noout >/dev/null \
    || die "--additional-config-cert is not a DER X.509 certificate"
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
chmod 0700 "$WORK"

KEYS_DIR="${WORK}/config-signing"
IMG_DIR="${WORK}/images"
ASSET_DIR="${WORK}/assets"
mkdir -p "$IMG_DIR" "$ASSET_DIR" "$OUTPUT_DIR"

if [[ -n "$CONFIG_KEYS_DIR" ]]; then
  [[ -s "$CONFIG_KEYS_DIR/signing_key.pem" && -s "$CONFIG_KEYS_DIR/cert.der" ]] \
    || die "--config-keys-dir must contain signing_key.pem and cert.der"
  KEYS_DIR="$CONFIG_KEYS_DIR"
  log "Using customer config signing key from ${CONFIG_KEYS_DIR} (not copied)."
else
  mkdir -p "$KEYS_DIR"
  chmod 0700 "$KEYS_DIR"
  log "Generating THROWAWAY config signing key (deleted on exit; demo bundle only)."
  "$SHIRUDO_BIN" genkey --keys-dir "$KEYS_DIR" >/dev/null
fi

EXTRA_CERT_ARGS=()
if [[ -n "$ADDITIONAL_CONFIG_CERT" ]]; then
  EXTRA_CERT_ARGS=(--config-cert "$ADDITIONAL_CONFIG_CERT")
fi

CONFIG_PREFIX="${IMG_DIR}/initial"
RUNTIME_PREFIX="${IMG_DIR}/runtime"
RUNTIME_SERVICE="${IMG_DIR}/runtime-service.conf"

log "Building initial (config) image..."
"$GEN_IMAGE" \
  --source "$CONFIG_ROOT" \
  --output "$CONFIG_PREFIX" \
  --kind config \
  --keys-dir "$KEYS_DIR" \
  --builder "$SHIRUDO_BUILD"

log "Building runtime image (bound to the shirudo-target binary)..."
"$GEN_RUNTIME" \
  --binary "$SHIRUDO_TARGET" \
  --bootstrap-conf "$RUNTIME_CONF" \
  --cert "$BPF_CERT" \
  --config-cert "${KEYS_DIR}/cert.der" \
  "${EXTRA_CERT_ARGS[@]}" \
  --output "$RUNTIME_PREFIX" \
  --keys-dir "$KEYS_DIR" \
  --builder "$SHIRUDO_BUILD" \
  --unit-output "$RUNTIME_SERVICE"

for suffix in img verity roothash p7s; do
  [[ -s "${CONFIG_PREFIX}.${suffix}" && -s "${RUNTIME_PREFIX}.${suffix}" ]] \
    || die "gen-image/gen-runtime did not produce .${suffix}"
  install -m 0644 "${CONFIG_PREFIX}.${suffix}" "$ASSET_DIR/initial.${suffix}"
  install -m 0644 "${RUNTIME_PREFIX}.${suffix}" "$ASSET_DIR/runtime.${suffix}"
done
install -m 0644 "$RUNTIME_SERVICE" "$ASSET_DIR/runtime-service.conf"
install -m 0755 "$SHIRUDO_TARGET" "$ASSET_DIR/shirudo-target"

RUNTIME_ROOT_HASH="$(cat "${RUNTIME_PREFIX}.roothash")"
[[ "$RUNTIME_ROOT_HASH" =~ ^[[:xdigit:]]{64}$ ]] || die "invalid runtime root hash: ${RUNTIME_ROOT_HASH}"
printf 'runtime.image = /var/lib/shirudo/images/runtime\nruntime.root_hash = %s\n' \
  "$RUNTIME_ROOT_HASH" > "$ASSET_DIR/initrd-bootstrap.conf"
chmod 0644 "$ASSET_DIR/initrd-bootstrap.conf"

BUNDLE="${OUTPUT_DIR}/shirudo-image-assets.tar.gz"
tar -czf "$BUNDLE" -C "$ASSET_DIR" \
  shirudo-target \
  initial.img initial.verity initial.roothash initial.p7s \
  runtime.img runtime.verity runtime.roothash runtime.p7s \
  runtime-service.conf initrd-bootstrap.conf

# Same completeness check as CI.
EXPECTED="$(printf '%s\n' initrd-bootstrap.conf initial.img initial.p7s initial.roothash initial.verity \
  runtime-service.conf runtime.img runtime.p7s runtime.roothash runtime.verity shirudo-target | LC_ALL=C sort)"
ACTUAL="$(tar -tzf "$BUNDLE" | LC_ALL=C sort)"
[[ "$EXPECTED" == "$ACTUAL" ]] || die "asset bundle contents do not match the expected CI layout"

(cd "$OUTPUT_DIR" && sha256sum "$(basename "$BUNDLE")" > "$(basename "$BUNDLE").sha256")
log "Wrote ${BUNDLE}"
log "Runtime root hash: ${RUNTIME_ROOT_HASH}"
if [[ -z "$CONFIG_KEYS_DIR" ]]; then
  log "NOTE: config key was throwaway; this bundle cannot receive signed config updates."
fi
