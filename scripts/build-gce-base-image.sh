#!/usr/bin/env bash
# Reproducible GCE golden base image builder for `treeward-shirudo-base-v1`.
#
# Creates an ephemeral Shielded VM (vTPM enabled, Secure Boot disabled) in GCP,
# installs the bpf-next Shirudo kernel + dm-verity runtime + Treeward binaries
# and systemd units from `treeward-lab` CI artifacts, scrubs all transient
# secrets/identity via scripts/scrub-base-image.sh, stops the VM, and cuts the
# immutable GCE image.
#
# Never bakes /etc/treeward/* enroll tokens or node identity into the image.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

PROJECT="${GCP_PROJECT:-treeward-dev-516017}"
ZONE="${GCP_ZONE:-us-central1-a}"
IMAGE_NAME="treeward-shirudo-base-v1"
IMAGE_FAMILY="treeward-shirudo-base"
SOURCE_IMAGE_FAMILY="ubuntu-2404-lts-amd64"
SOURCE_IMAGE_PROJECT="ubuntu-os-cloud"
MACHINE_TYPE="n2-standard-2"
DISK_SIZE_GB="20"
NETWORK="default"
SUBNET=""
SERVICE_ACCOUNT=""
ARTIFACTS_GCS=""
ARTIFACTS_DIR=""
KERNEL_GCS=""
KERNEL_DEBS_DIR=""
TREE_PUBKEY=""
KEEP_BUILDER_VM=0
FORCE_REPLACE=0
DRY_RUN=0

BUILDER_VM=""

log() { printf '[build-gce-base-image] %s\n' "$*" >&2; }
die() { printf '[build-gce-base-image] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Usage:
  build-gce-base-image.sh [options]

Options:
  --project <id>                GCP project ID (default: treeward-dev-516017).
  --zone <zone>                 GCE zone (default: us-central1-a).
  --image-name <name>           Output GCE image name (default: treeward-shirudo-base-v1).
  --image-family <family>       Output GCE image family (default: treeward-shirudo-base).
  --source-image-family <fam>   Base OS image family (default: ubuntu-2404-lts-amd64).
  --source-image-project <prj>  Base OS image project (default: ubuntu-os-cloud).
  --machine-type <type>         Builder VM machine type (default: n2-standard-2).
  --disk-size-gb <gb>           Boot disk size in GB (default: 20).
  --network <net>               VPC network (default: default).
  --subnet <subnet>             Optional VPC subnet.
  --service-account <email>     Optional builder VM service account.
  --artifacts-gcs <gs://...>    GCS prefix containing treeward-lab CI artifacts
                                (treeward-agent, treeward-connector, lab-config-v1.*,
                                lab-runtime-v1.*, initrd-bootstrap.conf, shirudo-target,
                                treeward-lab-agent-env(.service)).
  --artifacts-dir <dir>         Local directory containing the same artifacts
                                (alternative to --artifacts-gcs).
  --kernel-gcs <gs://...>       Optional GCS prefix with bpf-next Shirudo kernel .deb files.
  --kernel-debs-dir <dir>       Optional local directory with bpf-next Shirudo kernel .deb files.
  --tree-pubkey <key>           Pinned Treeward tree public key written to
                                /etc/systemd/system/treeward-agent.service.d/tree-pubkey.conf.
  --force-replace               Delete an existing GCE image with the same --image-name first.
  --keep-builder-vm             Do not delete the ephemeral builder VM on exit (for debugging).
  --dry-run                     Validate inputs and print the build plan without calling gcloud.
  -h, --help                    Show this help message.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project) PROJECT="$2"; shift 2 ;;
    --zone) ZONE="$2"; shift 2 ;;
    --image-name) IMAGE_NAME="$2"; shift 2 ;;
    --image-family) IMAGE_FAMILY="$2"; shift 2 ;;
    --source-image-family) SOURCE_IMAGE_FAMILY="$2"; shift 2 ;;
    --source-image-project) SOURCE_IMAGE_PROJECT="$2"; shift 2 ;;
    --machine-type) MACHINE_TYPE="$2"; shift 2 ;;
    --disk-size-gb) DISK_SIZE_GB="$2"; shift 2 ;;
    --network) NETWORK="$2"; shift 2 ;;
    --subnet) SUBNET="$2"; shift 2 ;;
    --service-account) SERVICE_ACCOUNT="$2"; shift 2 ;;
    --artifacts-gcs) ARTIFACTS_GCS="$2"; shift 2 ;;
    --artifacts-dir) ARTIFACTS_DIR="$2"; shift 2 ;;
    --kernel-gcs) KERNEL_GCS="$2"; shift 2 ;;
    --kernel-debs-dir) KERNEL_DEBS_DIR="$2"; shift 2 ;;
    --tree-pubkey) TREE_PUBKEY="$2"; shift 2 ;;
    --force-replace) FORCE_REPLACE=1; shift ;;
    --keep-builder-vm) KEEP_BUILDER_VM=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (use --help)" ;;
  esac
done

if [[ -n "$ARTIFACTS_GCS" && -n "$ARTIFACTS_DIR" ]]; then
  die "specify either --artifacts-gcs or --artifacts-dir, not both"
fi
if [[ -n "$KERNEL_GCS" && -n "$KERNEL_DEBS_DIR" ]]; then
  die "specify either --kernel-gcs or --kernel-debs-dir, not both"
fi

BUILDER_VM="tw-base-builder-$(date -u +%Y%m%d%H%M%S)"

if [[ "$DRY_RUN" -eq 1 ]]; then
  log "[dry-run] Plan for GCE golden base image:"
  log "  project:             ${PROJECT}"
  log "  zone:                ${ZONE}"
  log "  image_name:          ${IMAGE_NAME}"
  log "  image_family:        ${IMAGE_FAMILY}"
  log "  source_image:        ${SOURCE_IMAGE_PROJECT}/${SOURCE_IMAGE_FAMILY}"
  log "  builder_vm:          ${BUILDER_VM} (${MACHINE_TYPE}, ${DISK_SIZE_GB}GB, vTPM=on, SecureBoot=off)"
  log "  artifacts_gcs:       ${ARTIFACTS_GCS:-<none>}"
  log "  artifacts_dir:       ${ARTIFACTS_DIR:-<none>}"
  log "  kernel_gcs:          ${KERNEL_GCS:-<none>}"
  log "  kernel_debs_dir:     ${KERNEL_DEBS_DIR:-<none>}"
  log "  tree_pubkey_pinned:  $([[ -n "$TREE_PUBKEY" ]] && echo yes || echo no)"
  log "  force_replace:       ${FORCE_REPLACE}"
  log "[dry-run] Steps:"
  log "  1. Create ephemeral Shielded VM (vTPM enabled, Secure Boot disabled, VIRTIO_NET)"
  log "  2. Stage treeward-lab CI artifacts + systemd units + scrub-base-image.sh via IAP SSH"
  log "  3. Install bpf-next kernel (lsm=bpf bpf.keyring_unsealed=1 dm_verity.keyring_unsealed=1), Shirudo dm-verity runtime, treeward-connector, treeward-agent, treeward-lab-agent-env, treeward-gce-enroll"
  log "  4. Run scripts/scrub-base-image.sh on the builder VM"
  log "  5. Stop builder VM and create GCE image ${IMAGE_NAME} (family: ${IMAGE_FAMILY})"
  log "  6. Delete builder VM"
  exit 0
fi

command -v gcloud >/dev/null 2>&1 || die "gcloud CLI not found in PATH"
[[ -n "$ARTIFACTS_GCS" || -n "$ARTIFACTS_DIR" ]] \
  || die "one of --artifacts-gcs or --artifacts-dir is required"
if [[ -n "$ARTIFACTS_DIR" ]]; then
  [[ -d "$ARTIFACTS_DIR" ]] || die "--artifacts-dir not found: ${ARTIFACTS_DIR}"
fi
if [[ -n "$KERNEL_DEBS_DIR" ]]; then
  [[ -d "$KERNEL_DEBS_DIR" ]] || die "--kernel-debs-dir not found: ${KERNEL_DEBS_DIR}"
fi

cleanup() {
  if [[ -n "$BUILDER_VM" && "$KEEP_BUILDER_VM" -eq 0 ]]; then
    log "Cleaning up ephemeral builder VM ${BUILDER_VM}..."
    gcloud compute instances delete "$BUILDER_VM" \
      --project="$PROJECT" \
      --zone="$ZONE" \
      --quiet >/dev/null 2>&1 || true
  elif [[ -n "$BUILDER_VM" ]]; then
    log "Keeping builder VM ${BUILDER_VM} (--keep-builder-vm)."
  fi
}
trap cleanup EXIT

# 1. Create ephemeral Shielded VM (vTPM enabled, Secure Boot disabled).
log "Creating ephemeral builder VM ${BUILDER_VM} in ${PROJECT}/${ZONE}..."
CREATE_ARGS=(
  compute instances create "$BUILDER_VM"
  --project="$PROJECT"
  --zone="$ZONE"
  --machine-type="$MACHINE_TYPE"
  --image-family="$SOURCE_IMAGE_FAMILY"
  --image-project="$SOURCE_IMAGE_PROJECT"
  --boot-disk-type=pd-balanced
  --boot-disk-size="${DISK_SIZE_GB}GB"
  --network-interface="network=${NETWORK},nic-type=VIRTIO_NET${SUBNET:+,subnet=${SUBNET}}"
  --shielded-vtpm
  --no-shielded-secure-boot
  --shielded-integrity-monitoring
  --tags=shirudo-lab
)
if [[ -n "$SERVICE_ACCOUNT" ]]; then
  CREATE_ARGS+=(--service-account="$SERVICE_ACCOUNT" --scopes=cloud-platform)
fi
gcloud "${CREATE_ARGS[@]}"

# 2. Wait for IAP SSH readiness.
log "Waiting for SSH readiness on ${BUILDER_VM} via IAP..."
for i in $(seq 1 30); do
  if gcloud compute ssh "$BUILDER_VM" \
    --project="$PROJECT" \
    --zone="$ZONE" \
    --tunnel-through-iap \
    --command="true" >/dev/null 2>&1; then
    break
  fi
  if [[ "$i" -eq 30 ]]; then
    die "timed out waiting for SSH on ${BUILDER_VM}"
  fi
  sleep 5
done

# 3. Stage repo scripts/units and artifacts onto the builder VM.
log "Staging scripts, systemd units, and artifacts onto ${BUILDER_VM}..."
gcloud compute ssh "$BUILDER_VM" \
  --project="$PROJECT" \
  --zone="$ZONE" \
  --tunnel-through-iap \
  --command="mkdir -p /tmp/tw-stage/artifacts /tmp/tw-stage/kernel /tmp/tw-stage/repo"

gcloud compute scp \
  --project="$PROJECT" \
  --zone="$ZONE" \
  --tunnel-through-iap \
  "${REPO_ROOT}/scripts/scrub-base-image.sh" \
  "${REPO_ROOT}/scripts/guest/gce-enroll-token.sh" \
  "${REPO_ROOT}/systemd/treeward-agent.service" \
  "${REPO_ROOT}/systemd/agent.env.example" \
  "${REPO_ROOT}/systemd/treeward-gce-enroll.service" \
  "${BUILDER_VM}:/tmp/tw-stage/repo/"

if [[ -n "$ARTIFACTS_DIR" ]]; then
  gcloud compute scp --recurse \
    --project="$PROJECT" \
    --zone="$ZONE" \
    --tunnel-through-iap \
    "${ARTIFACTS_DIR}/." \
    "${BUILDER_VM}:/tmp/tw-stage/artifacts/"
else
  gcloud compute ssh "$BUILDER_VM" \
    --project="$PROJECT" \
    --zone="$ZONE" \
    --tunnel-through-iap \
    --command="gcloud storage cp -r '${ARTIFACTS_GCS%/}/*' /tmp/tw-stage/artifacts/"
fi

if [[ -n "$KERNEL_DEBS_DIR" ]]; then
  gcloud compute scp --recurse \
    --project="$PROJECT" \
    --zone="$ZONE" \
    --tunnel-through-iap \
    "${KERNEL_DEBS_DIR}/." \
    "${BUILDER_VM}:/tmp/tw-stage/kernel/"
elif [[ -n "$KERNEL_GCS" ]]; then
  gcloud compute ssh "$BUILDER_VM" \
    --project="$PROJECT" \
    --zone="$ZONE" \
    --tunnel-through-iap \
    --command="gcloud storage cp -r '${KERNEL_GCS%/}/*' /tmp/tw-stage/kernel/"
fi

# 4. Run in-guest provisioning + scrub.
log "Provisioning Shirudo + Treeward base image on ${BUILDER_VM}..."
gcloud compute ssh "$BUILDER_VM" \
  --project="$PROJECT" \
  --zone="$ZONE" \
  --tunnel-through-iap \
  --command="sudo TREE_PUBKEY='${TREE_PUBKEY}' bash -s" <<'REMOTE_EOF'
set -euo pipefail

STAGE=/tmp/tw-stage
ART="${STAGE}/artifacts"
KERN="${STAGE}/kernel"
REPO="${STAGE}/repo"

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends curl ca-certificates tpm2-tools

# 4a. Install bpf-next Shirudo kernel .deb packages if staged.
if compgen -G "${KERN}/*.deb" >/dev/null 2>&1; then
  dpkg -i "${KERN}"/*.deb || apt-get install -f -y
fi

# Ensure Shirudo kernel parameters are present in GRUB_CMDLINE_LINUX_DEFAULT.
REQUIRED_PARAMS="lsm=bpf bpf.keyring_unsealed=1 dm_verity.keyring_unsealed=1"
if [[ -f /etc/default/grub ]]; then
  for param in $REQUIRED_PARAMS; do
    if ! grep -Eq "^GRUB_CMDLINE_LINUX_DEFAULT=.*${param}" /etc/default/grub; then
      sed -i -E "s|^GRUB_CMDLINE_LINUX_DEFAULT=\"([^\"]*)\"|GRUB_CMDLINE_LINUX_DEFAULT=\"\1 ${param}\"|" /etc/default/grub
    fi
  done
  update-grub
fi

# 4b. Install Shirudo dm-verity runtime + config images + bootstrap config.
install -d -o root -g root -m 0755 /var/lib/shirudo/images /etc/shirudo /etc/treeward
for prefix in lab-config-v1 lab-runtime-v1; do
  for suffix in img verity roothash p7s; do
    if [[ -f "${ART}/${prefix}.${suffix}" ]]; then
      install -o root -g root -m 0644 "${ART}/${prefix}.${suffix}" "/var/lib/shirudo/images/${prefix}.${suffix}"
    fi
  done
done

if [[ -f "${ART}/initrd-bootstrap.conf" ]]; then
  install -o root -g root -m 0644 "${ART}/initrd-bootstrap.conf" /etc/shirudo-initrd-bootstrap.conf
fi
if [[ -f "${ART}/shirudo-target" ]]; then
  install -o root -g root -m 0755 "${ART}/shirudo-target" /usr/bin/shirudo
fi
ln -sf /run/shirudo/runtime/usr/bin/shirudo /usr/local/bin/shirudo
ln -sf /run/shirudo/runtime/usr/bin/shirudo /usr/local/bin/shirudo-runtime

# 4c. Install Treeward binaries.
[[ -f "${ART}/treeward-agent" ]] || { echo "missing treeward-agent in artifacts" >&2; exit 1; }
[[ -f "${ART}/treeward-connector" ]] || { echo "missing treeward-connector in artifacts" >&2; exit 1; }
install -o root -g root -m 0755 "${ART}/treeward-agent" /usr/local/bin/treeward-agent
install -o root -g root -m 0755 "${ART}/treeward-connector" /usr/local/bin/treeward-connector

# 4d. Install systemd units and drop-ins.
install -o root -g root -m 0644 "${REPO}/treeward-agent.service" /etc/systemd/system/treeward-agent.service
install -o root -g root -m 0644 "${REPO}/agent.env.example" /etc/treeward/agent.env.example
install -o root -g root -m 0755 "${REPO}/gce-enroll-token.sh" /usr/local/sbin/treeward-gce-enroll
install -o root -g root -m 0644 "${REPO}/treeward-gce-enroll.service" /etc/systemd/system/treeward-gce-enroll.service

if [[ -f "${ART}/treeward-lab-agent-env" && -f "${ART}/treeward-lab-agent-env.service" ]]; then
  install -o root -g root -m 0755 "${ART}/treeward-lab-agent-env" /usr/local/sbin/treeward-lab-agent-env
  install -o root -g root -m 0644 "${ART}/treeward-lab-agent-env.service" /etc/systemd/system/treeward-lab-agent-env.service
  systemctl enable treeward-lab-agent-env.service
fi

if [[ -n "${TREE_PUBKEY:-}" ]]; then
  install -d -o root -g root -m 0755 /etc/systemd/system/treeward-agent.service.d
  cat > /etc/systemd/system/treeward-agent.service.d/tree-pubkey.conf <<EOF
[Service]
Environment=TREEWARD_TREE_PUBKEY=${TREE_PUBKEY}
EOF
  chmod 0644 /etc/systemd/system/treeward-agent.service.d/tree-pubkey.conf
fi

systemctl daemon-reload
systemctl enable treeward-gce-enroll.service treeward-agent.service

# 4e. Scrub all transient state, secrets, identity, and staging directory.
install -o root -g root -m 0755 "${REPO}/scrub-base-image.sh" /usr/local/sbin/treeward-scrub-base-image
rm -rf "${STAGE}"
/usr/local/sbin/treeward-scrub-base-image
REMOTE_EOF

# 5. Stop the builder VM cleanly before cutting the image.
log "Stopping builder VM ${BUILDER_VM}..."
gcloud compute instances stop "$BUILDER_VM" \
  --project="$PROJECT" \
  --zone="$ZONE" \
  --quiet

if [[ "$FORCE_REPLACE" -eq 1 ]]; then
  log "Deleting existing image ${IMAGE_NAME} (if present)..."
  gcloud compute images delete "$IMAGE_NAME" \
    --project="$PROJECT" \
    --quiet >/dev/null 2>&1 || true
fi

# 6. Create the immutable GCE image.
log "Creating GCE image ${IMAGE_NAME} (family: ${IMAGE_FAMILY}) in ${PROJECT}..."
gcloud compute images create "$IMAGE_NAME" \
  --project="$PROJECT" \
  --source-disk="$BUILDER_VM" \
  --source-disk-zone="$ZONE" \
  --family="$IMAGE_FAMILY" \
  --guest-os-features=UEFI_COMPATIBLE,VIRTIO_SCSI_MULTIQUEUE,GVNIC \
  --description="Treeward Shirudo golden base image (Ubuntu 24.04 + bpf-next + vTPM + keyless Secret Manager enroll)"

log "Successfully built GCE image: projects/${PROJECT}/global/images/${IMAGE_NAME}"
