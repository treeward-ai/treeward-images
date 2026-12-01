# GCE Golden Base Image Pipeline (`treeward-shirudo-base-v1`)

This document describes how to build and maintain the immutable GCE golden base image `treeward-shirudo-base-v1` in GCP project `treeward-dev-516017` (`us-central1-a`).

This base image unblocks on-demand CVE lab VMs (`treeward-lab` / `treeward-infra`) and serves as the Cloud VM onboarding path.

## Image Specification

- **OS & Kernel:** Ubuntu 24.04 LTS + `bpf-next` Shirudo kernel booted with `lsm=bpf bpf.keyring_unsealed=1 dm_verity.keyring_unsealed=1`
- **Shielded VM:** vTPM enabled (`/dev/tpmrm0`), Secure Boot disabled (until the custom kernel is signed), Integrity Monitoring enabled, `VIRTIO_NET`
- **Pre-installed components:**
  - `shirudo` dm-verity runtime (`/var/lib/shirudo/images/lab-runtime-v1.*`, `/var/lib/shirudo/images/lab-config-v1.*`, `/etc/shirudo-initrd-bootstrap.conf`, `/run/shirudo/runtime/usr/bin/shirudo` symlinked at `/usr/local/bin/shirudo` and `/usr/local/bin/shirudo-runtime`)
  - `treeward-connector` (`/usr/local/bin/treeward-connector`)
  - `treeward-agent --runtime=shirudo` (`/usr/local/bin/treeward-agent`, `treeward-agent.service`) with `TREEWARD_TREE_PUBKEY` pinned in `/etc/systemd/system/treeward-agent.service.d/tree-pubkey.conf`
  - `treeward-lab-agent-env.service` (populates `NODE_NAME` and `TREEWARD_ROLLOUT` from GCE instance metadata)
  - `treeward-gce-enroll.service` (`/usr/local/sbin/treeward-gce-enroll`) — fetches the fleet enroll token from **GCP Secret Manager** at boot using the VM's attached service account
- **Keyless guarantee:** No `/etc/treeward/agent.env`, `/etc/treeward/connector.env`, enroll tokens, or node identity are ever baked into the image.

## Artifacts Required

The builder consumes the artifacts published by `treeward-lab` CI (`rebuild-lab-artifacts.yml`):

- `treeward-agent` and `treeward-connector` (`linux/amd64`)
- `lab-config-v1.{img,verity,roothash,p7s}`
- `lab-runtime-v1.{img,verity,roothash,p7s}`
- `initrd-bootstrap.conf`
- `shirudo-target`
- `treeward-lab-agent-env` and `treeward-lab-agent-env.service`
- Optional: `bpf-next` Shirudo kernel `.deb` packages (`--kernel-gcs` or `--kernel-debs-dir`)

## Running Manually

Preview the build plan without touching GCP:

```bash
./scripts/build-gce-base-image.sh \
  --artifacts-gcs gs://treeward-dev-516017-lab-artifacts/lab-images/latest \
  --dry-run
```

Build `treeward-shirudo-base-v1` in `treeward-dev-516017` (`us-central1-a`):

```bash
./scripts/build-gce-base-image.sh \
  --project treeward-dev-516017 \
  --zone us-central1-a \
  --image-name treeward-shirudo-base-v1 \
  --image-family treeward-shirudo-base \
  --artifacts-gcs gs://treeward-dev-516017-lab-artifacts/lab-images/latest \
  --kernel-gcs gs://treeward-dev-516017-lab-artifacts/kernel-debs/latest \
  --tree-pubkey "<pinned-tree-pubkey>" \
  --force-replace
```

Pass `--artifacts-dir <local-dir>` instead of `--artifacts-gcs` if you already downloaded the artifacts locally.

## Running via GitHub Actions

`.github/workflows/build-gce-base-image.yml` supports:

- **Manual trigger (`workflow_dispatch`):** Run from the GitHub Actions tab with optional overrides for `image_name`, `image_family`, `artifacts_gcs`, `kernel_gcs`, `force_replace`, and `dry_run`.
- **Automated trigger (`repository_dispatch`):** Accepts `lab-artifacts-updated` or `rebuild-gce-base-image` events with optional `client_payload` fields (`image_name`, `image_family`, `artifacts_gcs`, `kernel_gcs`, `force_replace`).

### Required GitHub Secrets & Variables

| Type | Name | Description |
| --- | --- | --- |
| Secret | `GCP_WORKLOAD_IDENTITY_PROVIDER` | Full WIF provider resource name (`projects/<num>/locations/global/workloadIdentityPools/<pool>/providers/<provider>`) |
| Secret | `GCP_SERVICE_ACCOUNT` | CI service account email |
| Variable | `GCP_PROJECT` | GCP project ID (default: `treeward-dev-516017`) |
| Variable | `GCP_ZONE` | GCE zone (default: `us-central1-a`) |
| Variable | `LAB_ARTIFACTS_GCS` | Default GCS prefix for `treeward-lab` CI artifacts |
| Variable | `SHIRUDO_KERNEL_GCS` | Optional GCS prefix for `bpf-next` kernel `.deb`s |
| Variable | `TREEWARD_TREE_PUBKEY` | Pinned Treeward tree public key for the `treeward-agent` drop-in |
| Variable | `GCE_BUILDER_SERVICE_ACCOUNT` | Optional service account attached to the ephemeral builder VM |

Until `GCP_WORKLOAD_IDENTITY_PROVIDER` and `GCP_SERVICE_ACCOUNT` are set, the workflow skips cleanly with a notice.

### Required IAM Roles for the CI Service Account

| Role | Scope | Purpose |
| --- | --- | --- |
| `roles/compute.instanceAdmin.v1` | project | Create, stop, and delete the ephemeral builder VM |
| `roles/compute.imageUser` + `roles/compute.storageAdmin` | project | Create and replace GCE images from the builder disk |
| `roles/iap.tunnelResourceAccessor` | project | IAP SSH/SCP to the ephemeral builder VM |
| `roles/iam.serviceAccountUser` | builder VM SA | Attach the builder service account to the ephemeral VM |
| `roles/storage.objectViewer` | artifacts bucket | Read `treeward-lab` CI artifacts and kernel `.deb`s |

> **Workflow ordering rule:** `actions/checkout@v4` must always run **before** `google-github-actions/auth@v2`, because `checkout`'s `git clean` removes the `gha-creds-*.json` credentials file written by the auth action.

## What Gets Scrubbed Before Image Capture

`scripts/scrub-base-image.sh` runs as root on the builder VM immediately before power-off:

1. Stops `treeward-agent`, `treeward-connector`, `treeward-lab-agent-env`, and `treeward-gce-enroll`.
2. Deletes `/etc/treeward/agent.env`, `/etc/treeward/connector.env`, `/etc/treeward/enroll.token`, `/etc/treeward/identity*`, `/etc/treeward/*.key`, `/etc/treeward/*.pem`, `/var/lib/treeward-agent/*`, and `/var/lib/treeward-connector/*`.
3. Deletes transient vTPM and Shirudo state (`/var/lib/shirudo/config-update*`, `/var/lib/shirudo/eventlog*`, `/var/lib/shirudo/state*`, `/run/shirudo/*`) while preserving `/var/lib/shirudo/images/*` and `/etc/shirudo-initrd-bootstrap.conf`.
4. Deletes and verifies the absence of any `*.pem` private key files under `/etc/shirudo`, `/var/lib/shirudo`, `/etc/treeward`, `/usr/local/bin`, and `/usr/local/sbin`.
5. Truncates `/etc/machine-id` and removes `/var/lib/dbus/machine-id`.
6. Removes `/etc/ssh/ssh_host_*`.
7. Runs `cloud-init clean --logs --seed` and removes `/var/lib/cloud/instances/*`, `/var/lib/cloud/instance`, and `/var/lib/cloud/data/*`.
8. Removes `/root/.bash_history`, `/home/*/.bash_history`, `/tmp/*`, `/var/tmp/*`, and vacuums journald logs.
