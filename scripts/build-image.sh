#!/usr/bin/env bash
# One-command wrapper to build a complete Shirudo + Treeward VM image.
#
# Orchestrates:
#   1. (Optional) Build treeward-agent from --treeward-dir (or use --treeward-agent).
#   2. (Optional) Build the signed Shirudo asset bundle via build-shirudo-assets.sh
#      (or reuse a prebuilt bundle via --shirudo-assets).
#   3. Run prepare-image.sh to download/verify the base cloud image, install the
#      Shirudo kernel + dm-verity runtime + dracut initrd + UKI + GRUB default +
#      treeward-agent, and emit <output>.{qcow2|tar.gz|raw}, .SHA256SUMS, and
#      .MANIFEST.json.
#
# Note: This script does NOT compile the Linux bpf-next kernel from source. Pass
# --kernel-dir (or let it auto-detect <shirudo-dir>/artifacts/bpf-next-kernel-debs).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

BASE="ubuntu-26.04"
BASE_FILE=""
DISTRO=""
ARCH="amd64"
TARGET="qcow2"
SHIRUDO_DIR=""
SHIRUDO_TARGET=""
SHIRUDO_ASSETS=""
CONFIG_KEYS_DIR=""
ADDITIONAL_CONFIG_CERT=""
BPF_CERT=""
KERNEL_DIR=""
TREEWARD_DIR=""
TREEWARD_AGENT=""
OUTPUT=""
CACHE_DIR=""
NO_PKG_INSTALL=0
SKIP_VERIFY=0
DRY_RUN=0

log() { echo "[build-image] $*" >&2; }
die() { echo "[build-image] ERROR: $*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Usage:
  build-image.sh --list
  build-image.sh [options] --output <output-prefix>

Options:
  --list                         List supported base images and exit.
  --base <preset>                Base image preset (default: ubuntu-26.04).
                                 Supported: ubuntu-26.04, ubuntu-24.04, debian-13, al2023.
  --base-file <path>             Local qcow2/raw base image instead of downloading.
  --distro <ubuntu|debian|al2023>
                                 Package manager family when using --base-file.
  --arch <amd64|arm64>           Target architecture (default: amd64).
  --target <qcow2|gcp|aws>       Output format (default: qcow2).
  --shirudo-dir <dir>            Path to a Shirudo checkout (auto-discovers
                                 shirudo-target, tools/gen-initrd, infra/certs/shirudo.der,
                                 and artifacts/bpf-next-kernel-debs).
  --shirudo-target <path>        Override path to built shirudo-target binary.
  --shirudo-assets <tar.gz>      Reuse an existing shirudo-image-assets.tar.gz instead
                                 of running build-shirudo-assets.sh.
  --config-keys-dir <dir>        Customer config signing key directory (forwarded to
                                 build-shirudo-assets.sh; default uses a throwaway key).
  --additional-config-cert <der> Extra public config cert to embed in runtime.img.
  --bpf-cert <der>               Override BPF signing cert (default: <shirudo-dir>/infra/certs/shirudo.der).
  --kernel-dir <dir>             Directory with bzImage/vmlinuz* + lib/modules/<krel>/
                                 (default: <shirudo-dir>/artifacts/bpf-next-kernel-debs).
  --treeward-dir <dir>           Path to treeward repo checkout; builds treeward-agent
                                 for linux/<arch> automatically.
  --treeward-agent <path>        Prebuilt treeward-agent binary (alternative to --treeward-dir).
  --output <prefix>              Output prefix (required).
  --cache-dir <dir>              Base image download cache directory.
  --no-pkg-install               Skip guest package installation (offline mode).
  --skip-verify                  Skip upstream SHA256SUMS verification.
  --dry-run                      Validate inputs and print planned steps without building.
  -h, --help                     Show this help message.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --list)
      exec "${SCRIPT_DIR}/prepare-image.sh" --list
      ;;
    --base) BASE="$2"; shift 2 ;;
    --base-file) BASE_FILE="$2"; shift 2 ;;
    --distro) DISTRO="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --target) TARGET="$2"; shift 2 ;;
    --shirudo-dir) SHIRUDO_DIR="$2"; shift 2 ;;
    --shirudo-target) SHIRUDO_TARGET="$2"; shift 2 ;;
    --shirudo-assets) SHIRUDO_ASSETS="$2"; shift 2 ;;
    --config-keys-dir) CONFIG_KEYS_DIR="$2"; shift 2 ;;
    --additional-config-cert) ADDITIONAL_CONFIG_CERT="$2"; shift 2 ;;
    --bpf-cert) BPF_CERT="$2"; shift 2 ;;
    --kernel-dir) KERNEL_DIR="$2"; shift 2 ;;
    --treeward-dir) TREEWARD_DIR="$2"; shift 2 ;;
    --treeward-agent) TREEWARD_AGENT="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    --cache-dir) CACHE_DIR="$2"; shift 2 ;;
    --no-pkg-install) NO_PKG_INSTALL=1; shift ;;
    --skip-verify) SKIP_VERIFY=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (use --help)" ;;
  esac
done

[[ -n "$OUTPUT" ]] || die "--output <prefix> is required"
if [[ -n "$TREEWARD_DIR" && -n "$TREEWARD_AGENT" ]]; then
  die "specify either --treeward-dir or --treeward-agent, not both"
fi

# Auto-discover Shirudo paths when --shirudo-dir is provided.
SHIRUDO_TOOLS_DIR=""
if [[ -n "$SHIRUDO_DIR" ]]; then
  [[ -d "$SHIRUDO_DIR" ]] || die "--shirudo-dir not found: $SHIRUDO_DIR"
  SHIRUDO_TOOLS_DIR="${SHIRUDO_DIR}/tools/gen-initrd"
  [[ -d "$SHIRUDO_TOOLS_DIR" ]] || die "missing ${SHIRUDO_TOOLS_DIR}"
  if [[ -z "$BPF_CERT" && -f "${SHIRUDO_DIR}/infra/certs/shirudo.der" ]]; then
    BPF_CERT="${SHIRUDO_DIR}/infra/certs/shirudo.der"
  fi
  if [[ -z "$SHIRUDO_TARGET" && -f "${SHIRUDO_DIR}/shirudo-target" ]]; then
    SHIRUDO_TARGET="${SHIRUDO_DIR}/shirudo-target"
  fi
  if [[ -z "$KERNEL_DIR" && -d "${SHIRUDO_DIR}/artifacts/bpf-next-kernel-debs" ]]; then
    KERNEL_DIR="${SHIRUDO_DIR}/artifacts/bpf-next-kernel-debs"
  fi
fi

OUT_DIR="$(dirname "$OUTPUT")"
mkdir -p "$OUT_DIR"

# Step 1: Build treeward-agent if --treeward-dir was provided.
if [[ -n "$TREEWARD_DIR" ]]; then
  [[ -d "$TREEWARD_DIR" ]] || die "--treeward-dir not found: $TREEWARD_DIR"
  BUILT_AGENT="${OUT_DIR}/treeward-agent-linux-${ARCH}"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "[dry-run] Step 1: would build treeward-agent from ${TREEWARD_DIR} -> ${BUILT_AGENT} (GOOS=linux GOARCH=${ARCH})"
    TREEWARD_AGENT=""
  else
    command -v go >/dev/null 2>&1 || die "go toolchain not found in PATH (needed for --treeward-dir)"
    log "Step 1: Building treeward-agent (linux/${ARCH}) -> ${BUILT_AGENT}..."
    (
      cd "$TREEWARD_DIR"
      CGO_ENABLED=0 GOOS=linux GOARCH="$ARCH" go build -trimpath -ldflags='-s -w' -o "$BUILT_AGENT" ./cmd/agent
    )
    TREEWARD_AGENT="$BUILT_AGENT"
  fi
fi

# Step 2: Build Shirudo asset bundle if --shirudo-dir was given and --shirudo-assets was not.
if [[ -z "$SHIRUDO_ASSETS" && -n "$SHIRUDO_DIR" ]]; then
  [[ -n "$SHIRUDO_TARGET" && -f "$SHIRUDO_TARGET" ]] \
    || die "shirudo-target not found (pass --shirudo-target or build it in ${SHIRUDO_DIR})"
  ASSETS_OUT_DIR="${OUT_DIR}/shirudo-assets"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "[dry-run] Step 2: would run build-shirudo-assets.sh -> ${ASSETS_OUT_DIR}/shirudo-image-assets.tar.gz"
  else
    log "Step 2: Building Shirudo asset bundle -> ${ASSETS_OUT_DIR}..."
    ASSET_ARGS=(
      --shirudo-dir "$SHIRUDO_DIR"
      --shirudo-target "$SHIRUDO_TARGET"
      --output-dir "$ASSETS_OUT_DIR"
    )
    [[ -n "$CONFIG_KEYS_DIR" ]] && ASSET_ARGS+=(--config-keys-dir "$CONFIG_KEYS_DIR")
    [[ -n "$ADDITIONAL_CONFIG_CERT" ]] && ASSET_ARGS+=(--additional-config-cert "$ADDITIONAL_CONFIG_CERT")
    [[ -n "$BPF_CERT" ]] && ASSET_ARGS+=(--bpf-cert "$BPF_CERT")
    "${SCRIPT_DIR}/build-shirudo-assets.sh" "${ASSET_ARGS[@]}"
    SHIRUDO_ASSETS="${ASSETS_OUT_DIR}/shirudo-image-assets.tar.gz"
  fi
fi

# Step 3: Assemble prepare-image.sh invocation.
PREP_ARGS=(
  --base "$BASE"
  --arch "$ARCH"
  --target "$TARGET"
  --output "$OUTPUT"
)
[[ -n "$BASE_FILE" ]] && PREP_ARGS+=(--base-file "$BASE_FILE")
[[ -n "$DISTRO" ]] && PREP_ARGS+=(--distro "$DISTRO")
[[ -n "$KERNEL_DIR" ]] && PREP_ARGS+=(--kernel-dir "$KERNEL_DIR")
if [[ -n "$SHIRUDO_ASSETS" ]]; then
  PREP_ARGS+=(--shirudo-assets "$SHIRUDO_ASSETS")
  [[ -n "$SHIRUDO_TOOLS_DIR" ]] && PREP_ARGS+=(--shirudo-tools-dir "$SHIRUDO_TOOLS_DIR")
  [[ -n "$BPF_CERT" ]] && PREP_ARGS+=(--bpf-cert "$BPF_CERT")
fi
[[ -n "$TREEWARD_AGENT" ]] && PREP_ARGS+=(--treeward-agent "$TREEWARD_AGENT")
[[ -n "$CACHE_DIR" ]] && PREP_ARGS+=(--cache-dir "$CACHE_DIR")
[[ "$NO_PKG_INSTALL" -eq 1 ]] && PREP_ARGS+=(--no-pkg-install)
[[ "$SKIP_VERIFY" -eq 1 ]] && PREP_ARGS+=(--skip-verify)
[[ "$DRY_RUN" -eq 1 ]] && PREP_ARGS+=(--dry-run)

log "Step 3: Running prepare-image.sh..."
exec "${SCRIPT_DIR}/prepare-image.sh" "${PREP_ARGS[@]}"
