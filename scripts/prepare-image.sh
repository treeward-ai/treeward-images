#!/usr/bin/env bash
# Prepare a keyless Shirudo + Treeward VM image from an official public cloud image.
#
# Uses libguestfs (virt-customize) to patch an offline base image without requiring
# root privileges on the host:
#   - Downloads and SHA-256-verifies a known public cloud image (or uses --base-file)
#   - Installs systemd/dracut/TPM prerequisites inside the guest
#   - Installs the Shirudo bpf-next kernel (bzImage + modules, or .deb packages)
#   - Installs shirudo-target and treeward-agent + systemd unit & env template
#   - Scrubs SSH host keys, /etc/machine-id, and any stray *.pem files (keyless)
#   - Exports qcow2 (QEMU/KVM/TCG), gcp (disk.raw.tar.gz), or aws (raw) + MANIFEST.json
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# Disk tools (sfdisk, debugfs, mkfs.*) commonly live in sbin directories.
export PATH="$PATH:/usr/sbin:/sbin"

BASE="ubuntu-26.04"
BASE_FILE=""
DISTRO=""
ARCH="amd64"
TARGET="qcow2"
KERNEL_DIR=""
KERNEL_DEB=""
SHIRUDO_TARGET=""
SHIRUDO_ASSETS=""
SHIRUDO_TOOLS_DIR=""
BPF_CERT=""
TREEWARD_AGENT=""
OUTPUT=""
CACHE_DIR="${ROOT}/.cache/base-images"
NO_PKG_INSTALL=0
SKIP_VERIFY=0
DRY_RUN=0
LIST_ONLY=0

log()  { printf '[prepare-image] %s\n' "$*"; }
warn() { printf '[prepare-image] WARN: %s\n' "$*" >&2; }
die()  { printf '[prepare-image] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage:
  prepare-image.sh --list
  prepare-image.sh [options] --output <output-prefix>

Known base images (--base):
  ubuntu-26.04   Ubuntu 26.04 LTS Server Cloud Image (recommended; systemd >= 256, ukify, dracut)
  ubuntu-24.04   Ubuntu 24.04 LTS Server Cloud Image (systemd 255; direct-kernel/initrd boot)
  debian-13      Debian 13 (Trixie) Generic Cloud Image (systemd >= 256, dracut)
  al2023         Amazon Linux 2023 KVM Cloud Image (systemd + dracut + dnf)

  Note: Alpine Linux is intentionally not supported because Shirudo's initrd and
  TPM measurement pipeline (90shirudo, systemd-pcrextend, tpm2.target, ukify)
  requires systemd >= 256 and dracut (Alpine uses OpenRC + musl).

Options:
  --list                     List known base images and exit.
  --base <name>              Base image preset (default: ubuntu-26.04).
  --base-file <path>         Use a local base image instead of downloading.
  --distro <ubuntu|debian|al2023>
                             Package manager family when using --base-file.
  --arch <amd64|arm64>       Target architecture (default: amd64).
  --target <qcow2|gcp|aws>   Output image format (default: qcow2).
  --kernel-dir <dir>         Directory containing bzImage/vmlinuz* + lib/modules/<krel>/
                             (plus optional kernel.config and vmlinux.btf).
  --kernel-deb <dir|file>    Directory of Shirudo kernel .deb files (or single .deb)
                             for ubuntu/debian bases.
  --shirudo-target <path>    Path to static shirudo-target binary (optional, no boot integration).
  --shirudo-assets <tar.gz>  Signed Shirudo asset bundle from build-shirudo-assets.sh
                             (shirudo-target, initial.*, runtime.*, runtime-service.conf,
                             initrd-bootstrap.conf). Enables the Shirudo boot stage:
                             installs the runtime, builds a dracut initrd with shirudo
                             embedded, and creates the UKI + GRUB entry. Requires
                             --kernel-dir, --shirudo-tools-dir, and --bpf-cert.
  --shirudo-tools-dir <dir>  Shirudo tools/gen-initrd directory (shirudo-gen-initrd + module-setup.sh).
  --bpf-cert <der>           Primary BPF signing certificate (shirudo infra/certs/shirudo.der).
  --treeward-agent <path>    Path to static treeward-agent binary (optional).
  --output <prefix>          Output prefix (writes <prefix>.{qcow2|tar.gz|raw},
                             <prefix>.SHA256SUMS, and <prefix>.MANIFEST.json).
  --cache-dir <dir>          Base image download cache (default: .cache/base-images).
  --no-pkg-install           Skip guest apt-get/dnf package installation (offline mode).
  --skip-verify              Skip upstream SHA256SUMS verification (e.g. custom --base-file).
  --dry-run                  Validate inputs and print planned steps without modifying anything.
  -h, --help                 Show this help message.
EOF
}

list_bases() {
  cat <<'EOF'
Supported base image presets (all keyless, systemd + dracut compatible):

  NAME           DISTRO   ARCHES        NOTES
  ubuntu-26.04   ubuntu   amd64, arm64  Recommended. systemd >= 256, dracut-core, systemd-ukify
  ubuntu-24.04   ubuntu   amd64, arm64  LTS fallback. systemd 255 (direct-kernel/initrd boot)
  debian-13      debian   amd64, arm64  Debian Trixie generic cloud image (systemd >= 256)
  al2023         al2023   amd64, arm64  Amazon Linux 2023 KVM image (systemd + dracut + dnf)

Unsupported:
  alpine         (OpenRC + musl — incompatible with Shirudo's systemd-initrd / ukify / tpm2.target)

Output targets (--target):
  qcow2          Compressed qcow2 for local QEMU/KVM/TCG + swtpm
  gcp            disk.raw.tar.gz for gcloud compute images create (needs gVNIC/virtio-scsi kernel)
  aws            raw disk for aws ec2 import-image (needs ENA/NVMe kernel)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --list) LIST_ONLY=1; shift ;;
    --base) BASE="$2"; shift 2 ;;
    --base-file) BASE_FILE="$2"; shift 2 ;;
    --distro) DISTRO="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    --target) TARGET="$2"; shift 2 ;;
    --kernel-dir) KERNEL_DIR="$2"; shift 2 ;;
    --kernel-deb) KERNEL_DEB="$2"; shift 2 ;;
    --shirudo-target) SHIRUDO_TARGET="$2"; shift 2 ;;
    --shirudo-assets) SHIRUDO_ASSETS="$2"; shift 2 ;;
    --shirudo-tools-dir) SHIRUDO_TOOLS_DIR="$2"; shift 2 ;;
    --bpf-cert) BPF_CERT="$2"; shift 2 ;;
    --treeward-agent) TREEWARD_AGENT="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    --cache-dir) CACHE_DIR="$2"; shift 2 ;;
    --no-pkg-install) NO_PKG_INSTALL=1; shift ;;
    --skip-verify) SKIP_VERIFY=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown argument: $1 (run with --help)" ;;
  esac
done

if [[ "$LIST_ONLY" -eq 1 ]]; then
  list_bases
  exit 0
fi

case "$ARCH" in
  amd64|arm64) ;;
  *) die "Unsupported --arch '${ARCH}' (expected amd64 or arm64)." ;;
esac

case "$TARGET" in
  qcow2|gcp|aws) ;;
  *) die "Unsupported --target '${TARGET}' (expected qcow2, gcp, or aws)." ;;
esac

[[ -n "$OUTPUT" ]] || die "Missing required --output <prefix>."

if [[ -n "$KERNEL_DIR" && -n "$KERNEL_DEB" ]]; then
  die "Specify only one of --kernel-dir or --kernel-deb."
fi

# Resolve preset metadata (URL, checksum URL, filename, distro family).
BASE_URL=""
SUMS_URL=""
BASE_FILENAME=""

resolve_preset() {
  local preset="$1" arch="$2"
  case "$preset" in
    alpine|alpine-*)
      die "Alpine Linux is not supported: Shirudo's initrd and TPM measurement path requires systemd >= 256 and dracut (Alpine uses OpenRC + musl). Choose ubuntu-26.04, ubuntu-24.04, debian-13, or al2023."
      ;;
    ubuntu-26.04)
      DISTRO="${DISTRO:-ubuntu}"
      BASE_FILENAME="ubuntu-26.04-server-cloudimg-${arch}.img"
      BASE_URL="https://cloud-images.ubuntu.com/releases/26.04/release/${BASE_FILENAME}"
      SUMS_URL="https://cloud-images.ubuntu.com/releases/26.04/release/SHA256SUMS"
      ;;
    ubuntu-24.04)
      DISTRO="${DISTRO:-ubuntu}"
      BASE_FILENAME="ubuntu-24.04-server-cloudimg-${arch}.img"
      BASE_URL="https://cloud-images.ubuntu.com/releases/24.04/release/${BASE_FILENAME}"
      SUMS_URL="https://cloud-images.ubuntu.com/releases/24.04/release/SHA256SUMS"
      ;;
    debian-13)
      DISTRO="${DISTRO:-debian}"
      BASE_FILENAME="debian-13-genericcloud-${arch}.qcow2"
      BASE_URL="https://cloud.debian.org/images/cloud/trixie/latest/${BASE_FILENAME}"
      SUMS_URL="https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS"
      ;;
    al2023)
      DISTRO="${DISTRO:-al2023}"
      local aws_arch="x86_64"
      [[ "$arch" == "arm64" ]] && aws_arch="arm64"
      # Official Amazon Linux 2023 KVM image index (pinned to latest 2023.x release directory).
      BASE_FILENAME="al2023-kvm-${aws_arch}.qcow2"
      BASE_URL="https://cdn.amazonlinux.com/al2023/os-images/latest/kvm/${aws_arch}/"
      SUMS_URL=""
      ;;
    *)
      die "Unknown --base '${preset}'. Run --list to see supported presets, or pass --base-file <path>."
      ;;
  esac
}

if [[ -n "$BASE_FILE" ]]; then
  [[ -f "$BASE_FILE" ]] || die "--base-file does not exist: ${BASE_FILE}"
  if [[ -z "$DISTRO" ]]; then
    DISTRO="ubuntu"
    warn "--distro not specified with --base-file; defaulting to '${DISTRO}'."
  fi
  BASE="custom"
  BASE_FILENAME="$(basename "$BASE_FILE")"
  SKIP_VERIFY=1
else
  resolve_preset "$BASE" "$ARCH"
fi

case "$DISTRO" in
  ubuntu|debian|al2023) ;;
  *) die "Unsupported --distro '${DISTRO}' (expected ubuntu, debian, or al2023)." ;;
esac

if [[ -n "$KERNEL_DEB" && "$DISTRO" == "al2023" ]]; then
  die "--kernel-deb is only supported on ubuntu/debian bases; use --kernel-dir for al2023."
fi

# Validate optional input files.
KERNEL_IMAGE=""
KERNEL_RELEASE=""
if [[ -n "$KERNEL_DIR" ]]; then
  [[ -d "$KERNEL_DIR" ]] || die "--kernel-dir does not exist: ${KERNEL_DIR}"
  if [[ -f "$KERNEL_DIR/bzImage" ]]; then
    KERNEL_IMAGE="$KERNEL_DIR/bzImage"
  else
    KERNEL_IMAGE="$(find "$KERNEL_DIR" -maxdepth 2 -type f -name 'vmlinuz*' | head -n1 || true)"
  fi
  [[ -n "$KERNEL_IMAGE" ]] || die "No bzImage or vmlinuz* found in ${KERNEL_DIR}."
  if [[ -d "$KERNEL_DIR/lib/modules" ]]; then
    KERNEL_RELEASE="$(ls -1 "$KERNEL_DIR/lib/modules" | head -n1 || true)"
  fi
  [[ -n "$KERNEL_RELEASE" ]] || die "No kernel release directory found under ${KERNEL_DIR}/lib/modules/."
fi

if [[ -n "$KERNEL_DEB" ]]; then
  [[ -e "$KERNEL_DEB" ]] || die "--kernel-deb does not exist: ${KERNEL_DEB}"
fi

if [[ -n "$SHIRUDO_TARGET" ]]; then
  [[ -f "$SHIRUDO_TARGET" ]] || die "--shirudo-target does not exist: ${SHIRUDO_TARGET}"
fi

if [[ -n "$SHIRUDO_ASSETS" ]]; then
  [[ -f "$SHIRUDO_ASSETS" ]] || die "--shirudo-assets does not exist: ${SHIRUDO_ASSETS}"
  [[ -n "$SHIRUDO_TARGET" ]] && die "--shirudo-target and --shirudo-assets are mutually exclusive (the bundle carries shirudo-target)."
  [[ -n "$KERNEL_DIR" ]] || die "--shirudo-assets requires --kernel-dir (the Shirudo bpf-next kernel)."
  [[ -d "$SHIRUDO_TOOLS_DIR" && -f "$SHIRUDO_TOOLS_DIR/shirudo-gen-initrd" ]] \
    || die "--shirudo-assets requires --shirudo-tools-dir containing shirudo-gen-initrd."
  [[ -s "$BPF_CERT" ]] || die "--shirudo-assets requires --bpf-cert (shirudo infra/certs/shirudo.der)."
  [[ "$DISTRO" == "ubuntu" || "$DISTRO" == "debian" ]] \
    || die "the Shirudo boot stage currently supports ubuntu/debian bases only (dracut + GRUB ESP layout)."
fi

if [[ -n "$TREEWARD_AGENT" ]]; then
  [[ -f "$TREEWARD_AGENT" ]] || die "--treeward-agent does not exist: ${TREEWARD_AGENT}"
fi

if [[ "$TARGET" == "gcp" ]]; then
  warn "GCP target selected: ensure your Shirudo kernel enables gVNIC and virtio-scsi (kernel-ci.conf is QEMU-only)."
elif [[ "$TARGET" == "aws" ]]; then
  warn "AWS target selected: ensure your Shirudo kernel enables ENA and NVMe (kernel-ci.conf is QEMU-only)."
fi

# Pull a generic distro kernel and its modules out of the base image, offline (debugfs),
# to act as the libguestfs appliance kernel. Shirudo's CI kernel is too minimal for the
# appliance (no virtio/ext4 modules), so it must not be used for this.
extract_appliance_kernel() {
  local dest="$1" raw part_json part_info root_start root_size boot_start boot_size
  local boot_img boot_dir vmlinuz krel vmlinuz_path
  for t in qemu-img sfdisk debugfs python3; do
    command -v "$t" >/dev/null 2>&1 || die "appliance kernel extraction needs '$t' (apt install qemu-utils util-linux e2fsprogs python3)."
  done
  mkdir -p "$dest"
  raw="${dest}/base.raw"
  log "Extracting a generic appliance kernel from the base image (no host kernel in /boot)..."
  qemu-img convert -O raw "$BASE_FILE" "$raw" || die "failed to convert ${BASE_FILE} to raw for appliance kernel extraction."
  part_json="$(sfdisk -J "$raw")" || die "failed to inspect partition table of ${BASE_FILE} with sfdisk."
  part_info="$(printf '%s' "$part_json" | python3 -c '
import json, sys
ptable = json.load(sys.stdin).get("partitiontable", {})
parts = ptable.get("partitions", [])
root_guids = {
    "4f68bce3-e8cd-4db1-96e7-fbcaf984b709",  # Linux root (x86-64)
    "b921b045-1df0-41c3-af44-4c6f280d3fae",  # Linux root (ARM64)
}
linux_fs_guids = {
    "0fc63daf-8483-4772-8e79-3d69d8477de4",  # Linux filesystem
    "83",                                    # MBR Linux
}
xbootldr_guid = "bc13c2ff-59e6-4262-a352-b275fd6f7172"

root_part = None
for p in parts:
    if p.get("type", "").lower() in root_guids:
        root_part = p
        break
if root_part is None:
    linux_parts = [p for p in parts if p.get("type", "").lower() in linux_fs_guids]
    if linux_parts:
        root_part = max(linux_parts, key=lambda p: int(p.get("size", 0)))

boot_part = None
for p in parts:
    if p.get("type", "").lower() == xbootldr_guid:
        boot_part = p
        break

if root_part is not None:
    rs, rz = root_part["start"], root_part["size"]
    bs, bz = (boot_part["start"], boot_part["size"]) if boot_part is not None else (0, 0)
    print(rs, rz, bs, bz)
')" || die "failed to parse partition table of ${BASE_FILE}."
  read -r root_start root_size boot_start boot_size <<<"${part_info}" || true
  [[ -n "${root_start:-}" && -n "${root_size:-}" ]] || die "could not find the Linux root partition in ${BASE_FILE}."

  log "Extracting root partition (start=${root_start}, sectors=${root_size})..."
  dd if="$raw" of="${dest}/root.ext4" bs=512 skip="$root_start" count="$root_size" status=none \
    || die "failed to extract root partition from ${BASE_FILE}."

  if [[ "${boot_start:-0}" -gt 0 && "${boot_size:-0}" -gt 0 ]]; then
    log "Extracting separate /boot (XBOOTLDR) partition (start=${boot_start}, sectors=${boot_size})..."
    dd if="$raw" of="${dest}/boot.ext4" bs=512 skip="$boot_start" count="$boot_size" status=none \
      || die "failed to extract /boot partition from ${BASE_FILE}."
    boot_img="${dest}/boot.ext4"
    boot_dir="/"
  else
    boot_img="${dest}/root.ext4"
    boot_dir="/boot"
  fi
  rm -f "$raw"

  vmlinuz="$(debugfs -R "ls ${boot_dir}" "$boot_img" 2>/dev/null | tr -s ' ' '\n' | { grep -E '^vmlinuz-[0-9]' || true; } | sort -V | tail -n1)"
  if [[ -z "$vmlinuz" && "$boot_img" != "${dest}/root.ext4" ]]; then
    boot_img="${dest}/root.ext4"
    boot_dir="/boot"
    vmlinuz="$(debugfs -R "ls ${boot_dir}" "$boot_img" 2>/dev/null | tr -s ' ' '\n' | { grep -E '^vmlinuz-[0-9]' || true; } | sort -V | tail -n1)"
  fi
  [[ -n "$vmlinuz" ]] || die "no vmlinuz-* found in ${boot_dir} inside ${BASE_FILE}."
  krel="${vmlinuz#vmlinuz-}"
  log "Found appliance kernel ${krel}; dumping kernel and modules..."

  vmlinuz_path="${boot_dir%/}/${vmlinuz}"
  debugfs -R "dump ${vmlinuz_path} ${dest}/vmlinuz" "$boot_img" >/dev/null 2>&1 \
    || die "failed to dump ${vmlinuz_path} from ${BASE_FILE}."
  mkdir -p "${dest}/modules"
  debugfs -R "rdump /lib/modules/${krel} ${dest}/modules" "${dest}/root.ext4" >/dev/null 2>&1 || true
  if [[ ! -d "${dest}/modules/${krel}" ]]; then
    debugfs -R "rdump /usr/lib/modules/${krel} ${dest}/modules" "${dest}/root.ext4" >/dev/null 2>&1 || true
  fi
  rm -f "${dest}/root.ext4" "${dest}/boot.ext4"
  [[ -s "${dest}/vmlinuz" ]] || die "extracted appliance kernel ${dest}/vmlinuz is empty or missing."
  [[ -d "${dest}/modules/${krel}" ]] || die "failed to extract appliance kernel modules for ${krel}."
  export SUPERMIN_KERNEL="${dest}/vmlinuz"
  export SUPERMIN_MODULES="${dest}/modules/${krel}"
  if [[ -z "${LIBGUESTFS_CACHEDIR:-}" ]]; then
    mkdir -p "${dest}/guestfs-cache"
    export LIBGUESTFS_CACHEDIR="${dest}/guestfs-cache"
  fi
  log "Appliance kernel: ${krel} (from base image)."
}

libguestfs_preflight() {
  # supermin needs a readable kernel on the host to build the appliance (WSL2 hosts have none).
  if [[ -z "${SUPERMIN_KERNEL:-}" ]] && ! ls /boot/vmlinuz-* >/dev/null 2>&1; then
    extract_appliance_kernel "${WORK}/appliance"
  fi
  # Without access to /dev/kvm, qemu inside libguestfs must run under TCG.
  if [[ -z "${LIBGUESTFS_BACKEND_SETTINGS:-}" ]] && { [[ ! -r /dev/kvm || ! -w /dev/kvm ]] 2>/dev/null; }; then
    export LIBGUESTFS_BACKEND_SETTINGS=force_tcg
    warn "/dev/kvm is not accessible to this user; libguestfs will run qemu under TCG (slower)."
  fi
}

check_host_tools() {
  local missing=0
  local tools=(virt-customize qemu-img sha256sum)
  [[ -z "$BASE_FILE" ]] && tools+=(curl)
  [[ "$TARGET" == "gcp" ]] && tools+=(tar)
  for t in "${tools[@]}"; do
    if ! command -v "$t" >/dev/null 2>&1; then
      printf '  missing host tool: %s\n' "$t" >&2
      missing=1
    fi
  done
  if [[ "$missing" -ne 0 ]]; then
    die "Install missing host tools (on Ubuntu/Debian: apt install libguestfs-tools qemu-utils curl tar)."
  fi
}

# Build guest package list per distro.
guest_pkg_cmd() {
  case "$DISTRO" in
    ubuntu|debian)
      printf '%s' "DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends dracut-core cryptsetup tpm2-tools curl ca-certificates && (DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends systemd-ukify || true) && apt-get clean && rm -rf /var/lib/apt/lists/*"
      ;;
    al2023)
      printf '%s' "dnf install -y dracut cryptsetup tpm2-tools curl ca-certificates && dnf clean all"
      ;;
  esac
}

if [[ "$DRY_RUN" -eq 1 ]]; then
  cat <<EOF
[dry-run] Planned image preparation:
  base:            ${BASE} (distro=${DISTRO}, arch=${ARCH})
  source:          ${BASE_FILE:-$BASE_URL}
  checksums:       ${SUMS_URL:-none (skipped)}
  target:          ${TARGET}
  output prefix:   ${OUTPUT}
  pkg install:     $([[ "$NO_PKG_INSTALL" -eq 1 ]] && echo "disabled" || guest_pkg_cmd)
  kernel:          ${KERNEL_IMAGE:-${KERNEL_DEB:-none (base distro kernel)}} (release=${KERNEL_RELEASE:-n/a})
  shirudo-target:  ${SHIRUDO_TARGET:-none}
  shirudo boot:    $([[ -n "$SHIRUDO_ASSETS" ]] && echo "assets=${SHIRUDO_ASSETS} tools=${SHIRUDO_TOOLS_DIR} bpf-cert=${BPF_CERT} (initrd + UKI + GRUB)" || echo "disabled (no --shirudo-assets)")
  treeward-agent:  ${TREEWARD_AGENT:-none}
  systemd unit:    ${ROOT}/systemd/treeward-agent.service (gated by ConditionPathExists=/etc/treeward/agent.env)
  hygiene:         remove /etc/ssh/ssh_host_*, scrub /etc/machine-id, remove stray *.pem
EOF
  exit 0
fi

check_host_tools

download_base_image() {
  mkdir -p "$CACHE_DIR"
  local dest="${CACHE_DIR}/${BASE_FILENAME}"

  if [[ "$BASE" == "al2023" ]]; then
    # Amazon Linux 2023 publishes versioned qcow2 filenames under the latest/kvm/<arch>/ index.
    local index_html qcow_name
    index_html="$(curl -fsSL "$BASE_URL")"
    qcow_name="$(printf '%s\n' "$index_html" | grep -oE 'al2023-kvm-[^"]+\.qcow2' | head -n1 || true)"
    [[ -n "$qcow_name" ]] || die "Could not resolve latest AL2023 qcow2 filename from ${BASE_URL}."
    BASE_FILENAME="$qcow_name"
    BASE_URL="${BASE_URL}${qcow_name}"
    dest="${CACHE_DIR}/${BASE_FILENAME}"
  fi

  if [[ ! -f "$dest" ]]; then
    log "Downloading ${BASE_URL}..."
    curl -fL --progress-bar -o "${dest}.part" "$BASE_URL"
    mv -f "${dest}.part" "$dest"
  else
    log "Using cached base image: ${dest}"
  fi

  if [[ "$SKIP_VERIFY" -eq 0 && -n "$SUMS_URL" ]]; then
    log "Verifying base image checksum against ${SUMS_URL}..."
    local sums_tmp expected actual
    sums_tmp="$(mktemp)"
    curl -fsSL "$SUMS_URL" -o "$sums_tmp"
    if [[ "$SUMS_URL" == *SHA512SUMS* ]]; then
      expected="$(grep -E "[ *]${BASE_FILENAME}\$" "$sums_tmp" | awk '{print $1}' | head -n1 || true)"
      rm -f "$sums_tmp"
      [[ -n "$expected" ]] || die "Checksum entry for ${BASE_FILENAME} not found in ${SUMS_URL}."
      actual="$(sha512sum "$dest" | awk '{print $1}')"
    else
      expected="$(grep -E "[ *]${BASE_FILENAME}\$" "$sums_tmp" | awk '{print $1}' | head -n1 || true)"
      rm -f "$sums_tmp"
      [[ -n "$expected" ]] || die "Checksum entry for ${BASE_FILENAME} not found in ${SUMS_URL}."
      actual="$(sha256sum "$dest" | awk '{print $1}')"
    fi
    if [[ "$expected" != "$actual" ]]; then
      die "Checksum mismatch for ${dest}! Expected ${expected}, got ${actual}."
    fi
    log "Base image checksum verified."
  elif [[ "$SKIP_VERIFY" -eq 0 ]]; then
    warn "No upstream checksum file configured for '${BASE}'; proceeding without checksum verification."
  fi

  BASE_FILE="$dest"
}

if [[ -z "$BASE_FILE" ]]; then
  download_base_image
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

WORK_IMG="${WORK}/work.qcow2"
log "Cloning base image into temporary working qcow2..."
qemu-img convert -O qcow2 "$BASE_FILE" "$WORK_IMG"

# Stage Shirudo boot inputs: unpack the signed bundle and check its layout first.
SHIRUDO_STAGE="${WORK}/shirudo-stage"
SHIRUDO_BOOT=0
BUNDLE_SHA=""
RUNTIME_ROOT_HASH=""
if [[ -n "$SHIRUDO_ASSETS" ]]; then
  SHIRUDO_BOOT=1
  log "Unpacking Shirudo asset bundle and staging boot inputs..."
  mkdir -p "${WORK}/bundle" "$SHIRUDO_STAGE"
  tar -xzf "$SHIRUDO_ASSETS" -C "${WORK}/bundle"
  EXPECTED_BUNDLE="$(printf '%s\n' initrd-bootstrap.conf initial.img initial.p7s initial.roothash initial.verity \
    runtime-service.conf runtime.img runtime.p7s runtime.roothash runtime.verity shirudo-target | LC_ALL=C sort)"
  ACTUAL_BUNDLE="$(cd "${WORK}/bundle" && find . -type f | sed 's#^\./##' | LC_ALL=C sort)"
  [[ "$EXPECTED_BUNDLE" == "$ACTUAL_BUNDLE" ]] || die "Shirudo asset bundle layout does not match the CI contract."
  RUNTIME_ROOT_HASH="$(cat "${WORK}/bundle/runtime.roothash")"
  grep -Fxq "runtime.root_hash = ${RUNTIME_ROOT_HASH}" "${WORK}/bundle/initrd-bootstrap.conf" \
    || die "Shirudo bootstrap root hash does not match runtime.roothash."
  BUNDLE_SHA="$(sha256sum "$SHIRUDO_ASSETS" | awk '{print $1}')"

  cp "${WORK}/bundle/"* "$SHIRUDO_STAGE/"
  cp "$BPF_CERT" "$SHIRUDO_STAGE/bpf-cert.der"
  cp -r "$SHIRUDO_TOOLS_DIR" "$SHIRUDO_STAGE/gen-initrd"
  if [[ ! -f "$SHIRUDO_STAGE/gen-initrd/shirudo-initrd.service" ]]; then
    if [[ -f "$SHIRUDO_TOOLS_DIR/../../systemd/shirudo-initrd.service" ]]; then
      cp "$SHIRUDO_TOOLS_DIR/../../systemd/shirudo-initrd.service" "$SHIRUDO_STAGE/gen-initrd/shirudo-initrd.service"
    elif [[ -f "$SHIRUDO_TOOLS_DIR/../../systemd/shirudo-initrd.service.in" ]]; then
      sed 's|@bindir@|/usr/bin|g' "$SHIRUDO_TOOLS_DIR/../../systemd/shirudo-initrd.service.in" \
        > "$SHIRUDO_STAGE/gen-initrd/shirudo-initrd.service"
    else
      die "shirudo-initrd.service(.in) not found relative to --shirudo-tools-dir (${SHIRUDO_TOOLS_DIR})."
    fi
  fi
  install -m 0755 "${SCRIPT_DIR}/guest/setup-shirudo.sh" "$SHIRUDO_STAGE/setup-shirudo.sh"
fi

# Assemble virt-customize arguments.
VC_ARGS=(-a "$WORK_IMG")

if [[ "$NO_PKG_INSTALL" -eq 0 ]]; then
  VC_ARGS+=(--run-command "$(guest_pkg_cmd)")
fi

# Install Shirudo kernel from --kernel-dir (vmlinuz/bzImage + lib/modules/<krel>).
if [[ -n "$KERNEL_DIR" ]]; then
  log "Staging Shirudo kernel (${KERNEL_RELEASE}) for guest installation..."
  VC_ARGS+=(
    --upload "${KERNEL_IMAGE}:/boot/vmlinuz-${KERNEL_RELEASE}"
    --mkdir "/lib/modules/${KERNEL_RELEASE}"
    --copy-in "${KERNEL_DIR}/lib/modules/${KERNEL_RELEASE}:/lib/modules/"
    --run-command "chmod 0644 /boot/vmlinuz-${KERNEL_RELEASE} && depmod -a '${KERNEL_RELEASE}'"
  )
  if [[ -f "$KERNEL_DIR/kernel.config" ]]; then
    VC_ARGS+=(--upload "${KERNEL_DIR}/kernel.config:/boot/config-${KERNEL_RELEASE}")
  fi
  if [[ -f "$KERNEL_DIR/vmlinux.btf" ]]; then
    VC_ARGS+=(--mkdir /usr/lib/shirudo --upload "${KERNEL_DIR}/vmlinux.btf:/usr/lib/shirudo/vmlinux-${KERNEL_RELEASE}.btf")
  fi
fi

# Install Shirudo kernel from --kernel-deb.
if [[ -n "$KERNEL_DEB" ]]; then
  log "Staging Shirudo kernel .deb package(s) for guest installation..."
  VC_ARGS+=(--mkdir /tmp/shirudo-debs)
  if [[ -d "$KERNEL_DEB" ]]; then
    VC_ARGS+=(--copy-in "${KERNEL_DEB}:/tmp/shirudo-debs/")
  else
    VC_ARGS+=(--upload "${KERNEL_DEB}:/tmp/shirudo-debs/$(basename "$KERNEL_DEB")")
  fi
  VC_ARGS+=(--run-command "dpkg -i /tmp/shirudo-debs/*.deb /tmp/shirudo-debs/*/*.deb 2>/dev/null || dpkg -i \$(find /tmp/shirudo-debs -name '*.deb') && rm -rf /tmp/shirudo-debs")
fi

# Shirudo boot stage: install runtime + signed images, build initrd, create UKI and GRUB entry.
if [[ "$SHIRUDO_BOOT" -eq 1 ]]; then
  log "Staging Shirudo boot stage (kernel ${KERNEL_RELEASE})..."
  VC_ARGS+=(
    --copy-in "${SHIRUDO_STAGE}:/tmp/"
    --run-command "bash /tmp/shirudo-stage/setup-shirudo.sh '${KERNEL_RELEASE}'"
  )
fi

# Install shirudo-target binary (standalone; not used when --shirudo-assets is set).
if [[ -n "$SHIRUDO_TARGET" ]]; then
  log "Staging shirudo-target..."
  VC_ARGS+=(
    --mkdir /usr/local/bin
    --upload "${SHIRUDO_TARGET}:/usr/local/bin/shirudo-target"
    --run-command "chmod 0755 /usr/local/bin/shirudo-target"
  )
fi

# Install treeward-agent + systemd unit + env template (always keyless).
VC_ARGS+=(
  --mkdir /etc/treeward
  --mkdir /var/lib/treeward-agent
  --mkdir /var/lib/treeward-agent/upatches
  --upload "${ROOT}/systemd/treeward-agent.service:/etc/systemd/system/treeward-agent.service"
  --upload "${ROOT}/systemd/agent.env.example:/etc/treeward/agent.env.example"
  --run-command "chmod 0700 /var/lib/treeward-agent && chmod 0644 /etc/systemd/system/treeward-agent.service /etc/treeward/agent.env.example && systemctl enable treeward-agent.service"
)

if [[ -n "$TREEWARD_AGENT" ]]; then
  log "Staging treeward-agent..."
  VC_ARGS+=(
    --mkdir /usr/local/bin
    --upload "${TREEWARD_AGENT}:/usr/local/bin/treeward-agent"
    --run-command "chmod 0755 /usr/local/bin/treeward-agent"
  )
fi

# Uploaded/copied files keep the builder's UID; the guest must own them as root.
VC_ARGS+=(
  --run-command "chown root:root /usr/local/bin/treeward-agent /etc/systemd/system/treeward-agent.service /etc/treeward/agent.env.example && chown -R root:root /var/lib/treeward-agent"
)
if [[ -n "$KERNEL_DIR" ]]; then
  VC_ARGS+=(--run-command "chown root:root /boot/vmlinuz-${KERNEL_RELEASE} && chown -R root:root /lib/modules/${KERNEL_RELEASE}")
fi

# Keyless public-image hygiene: scrub host keys, machine-id, and any stray private keys.
VC_ARGS+=(
  --run-command "rm -f /etc/ssh/ssh_host_* /etc/treeward/agent.env && find /etc/shirudo /etc/treeward -name '*.pem' -delete 2>/dev/null || true"
  --run-command "truncate -s 0 /etc/machine-id && rm -f /var/lib/dbus/machine-id"
)

expand_work_image() {
  # Cloud base images (e.g. Ubuntu 26.04 at 3.5 GiB virtual / ~2.4 GiB rootfs) can run
  # out of disk space during apt-get + Shirudo asset staging + dracut initrd generation.
  # Expand the sparse working qcow2 to 8 GiB before virt-customize; unused blocks are
  # discarded during final qcow2 compression.
  [[ "$DISTRO" == "ubuntu" || "$DISTRO" == "debian" ]] || return 0
  command -v guestfish >/dev/null 2>&1 || return 0
  command -v python3 >/dev/null 2>&1 || return 0

  local target_bytes=8589934592 # 8 GiB
  local cur_bytes
  cur_bytes="$(qemu-img info --output=json "$WORK_IMG" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("virtual-size", 0))')" || return 0
  if [[ "$cur_bytes" -ge "$target_bytes" ]]; then
    return 0
  fi

  log "Expanding working image from $((cur_bytes / 1024 / 1024)) MiB to 8192 MiB..."
  qemu-img resize "$WORK_IMG" 8G || die "failed to resize ${WORK_IMG} to 8G."
  # End sector = (8 GiB / 512) - 2048 = 16775168 (1 MiB aligned, safely before backup GPT).
  guestfish -a "$WORK_IMG" -- \
    run : \
    part-expand-gpt /dev/sda : \
    part-resize /dev/sda 1 16775168 : \
    e2fsck-f /dev/sda1 : \
    resize2fs /dev/sda1 \
    || die "failed to expand root partition/filesystem on ${WORK_IMG}."
}

libguestfs_preflight
expand_work_image
log "Running virt-customize on working image (no host root required)..."
virt-customize "${VC_ARGS[@]}"

# Export target artifact format.
OUT_DIR="$(dirname "$OUTPUT")"
mkdir -p "$OUT_DIR"

OUT_FILE=""
case "$TARGET" in
  qcow2)
    OUT_FILE="${OUTPUT}.qcow2"
    log "Compressing output qcow2 -> ${OUT_FILE}..."
    qemu-img convert -c -O qcow2 "$WORK_IMG" "$OUT_FILE"
    ;;
  gcp)
    OUT_FILE="${OUTPUT}.tar.gz"
    log "Exporting GCP Compute Engine archive (disk.raw.tar.gz) -> ${OUT_FILE}..."
    qemu-img convert -O raw "$WORK_IMG" "${WORK}/disk.raw"
    tar --format=oldgnu -Sczf "$OUT_FILE" -C "$WORK" disk.raw
    ;;
  aws)
    OUT_FILE="${OUTPUT}.raw"
    log "Exporting AWS raw disk image -> ${OUT_FILE}..."
    qemu-img convert -O raw "$WORK_IMG" "$OUT_FILE"
    ;;
esac

# Emit SHA256SUMS and MANIFEST.json.
OUT_SHA="$(sha256sum "$OUT_FILE" | awk '{print $1}')"
BASE_SHA="$(sha256sum "$BASE_FILE" | awk '{print $1}')"
AGENT_SHA="none"
TARGET_SHA="none"
[[ -n "$TREEWARD_AGENT" ]] && AGENT_SHA="$(sha256sum "$TREEWARD_AGENT" | awk '{print $1}')"
[[ -n "$SHIRUDO_TARGET" ]] && TARGET_SHA="$(sha256sum "$SHIRUDO_TARGET" | awk '{print $1}')"

(cd "$OUT_DIR" && sha256sum "$(basename "$OUT_FILE")") > "${OUTPUT}.SHA256SUMS"

cat > "${OUTPUT}.MANIFEST.json" <<EOF
{
  "schema": "treeward-image-manifest-v1",
  "builtAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "keyless": true,
  "base": {
    "preset": "${BASE}",
    "distro": "${DISTRO}",
    "arch": "${ARCH}",
    "filename": "${BASE_FILENAME}",
    "sha256": "${BASE_SHA}"
  },
  "target": "${TARGET}",
  "output": {
    "filename": "$(basename "$OUT_FILE")",
    "sha256": "${OUT_SHA}"
  },
  "components": {
    "kernelRelease": "${KERNEL_RELEASE:-distro-default}",
    "shirudoTargetSha256": "${TARGET_SHA}",
    "shirudoBoot": {
      "enabled": $([[ "$SHIRUDO_BOOT" -eq 1 ]] && echo true || echo false),
      "assetsBundleSha256": "${BUNDLE_SHA:-none}",
      "runtimeRootHash": "${RUNTIME_ROOT_HASH:-none}"
    },
    "treewardAgentSha256": "${AGENT_SHA}"
  }
}
EOF

log "Done!"
log "  Image:    ${OUT_FILE}"
log "  SHA256:   ${OUTPUT}.SHA256SUMS"
log "  Manifest: ${OUTPUT}.MANIFEST.json"
