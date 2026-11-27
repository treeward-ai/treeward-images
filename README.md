# treeward-images

Open-source host OS image build pipeline for running [Shirudo](https://docs.shirudo.dev/) + [Treeward](https://github.com/treeward-ai/treeward).

## Why this exists
Shirudo requires a `bpf-next` Linux kernel with signed-loader patches, `systemd` + `dracut` initrd/UKI integration, dm-verity signed config images, and a TPM 2.0. Standard distro and cloud node images do not ship these patches today.

## Quick start: build a Shirudo + Treeward image

Use `scripts/build-image.sh` as the single entrypoint. It orchestrates building `treeward-agent` (optional), assembling the signed Shirudo asset bundle (`build-shirudo-assets.sh`), and patching an official public cloud image offline via `libguestfs` (`prepare-image.sh`, no host root required) to emit a **keyless** image + `SHA256SUMS` + `MANIFEST.json`.

```bash
# List supported base images and output targets
./scripts/build-image.sh --list

# One-command build (auto-discovers kernel, shirudo-target, gen-initrd, and BPF cert
# from --shirudo-dir, and builds treeward-agent from --treeward-dir)
./scripts/build-image.sh \
  --base ubuntu-26.04 \
  --target qcow2 \
  --shirudo-dir /path/to/shirudo \
  --treeward-dir /path/to/treeward \
  --output out/treeward-ubuntu-26.04-shirudo

# Or preview the plan first with --dry-run (pass --config-keys-dir <dir> for your own
# config signing key instead of the default throwaway key)
```

If you prefer to run the individual stages yourself:

```bash

# Preview the exact build plan without downloading or modifying anything
./scripts/prepare-image.sh \
  --base ubuntu-26.04 \
  --target qcow2 \
  --kernel-dir /path/to/shirudo-kernel-artifacts \
  --shirudo-target /path/to/shirudo-target \
  --treeward-agent /path/to/treeward-agent \
  --output out/treeward-ubuntu-26.04 \
  --dry-run

# 1. Build the signed Shirudo asset bundle (throwaway config key for local testing;
#    pass --config-keys-dir <dir> for your own config signing key)
./scripts/build-shirudo-assets.sh \
  --shirudo-dir /path/to/shirudo \
  --shirudo-target /path/to/shirudo/shirudo-target \
  --output-dir out/shirudo-assets

# 2. Build the full Shirudo UKI + Treeward image
./scripts/prepare-image.sh \
  --base ubuntu-26.04 \
  --target qcow2 \
  --kernel-dir /path/to/shirudo-kernel-artifacts \
  --shirudo-assets out/shirudo-assets/shirudo-image-assets.tar.gz \
  --shirudo-tools-dir /path/to/shirudo/tools/gen-initrd \
  --bpf-cert /path/to/shirudo/infra/certs/shirudo.der \
  --treeward-agent /path/to/treeward-agent \
  --output out/treeward-ubuntu-26.04-shirudo
```

> **Note:** Passing `--shirudo-target` without `--shirudo-assets` stages the binary only and skips the dracut initrd, dm-verity runtime, UKI, and GRUB setup. For real Shirudo enforcement, use `--shirudo-assets`, `--shirudo-tools-dir`, and `--bpf-cert` as shown above.

### What the Shirudo boot stage does
When `--shirudo-assets` is supplied, `scripts/guest/setup-shirudo.sh` runs offline inside the guest via `virt-customize` and:
1. Installs the dm-verity runtime and initial config images into `/var/lib/shirudo/images/` and symlinks `/usr/local/bin/shirudo` and `/usr/local/bin/shirudo-runtime` into the verified runtime mount.
2. Builds a `dracut` initrd (`shirudo-gen-initrd`) embedding `shirudo-target`, the BPF signing cert, `/etc/shirudo-initrd-bootstrap.conf`, and `libtss2-tcti-device.so.0`.
3. Assembles a Unified Kernel Image (UKI) at `/boot/efi/EFI/Linux/shirudo-<krel>.efi` with `bpf.keyring_unsealed=1 dm_verity.keyring_unsealed=1`.
4. Adds `/etc/grub.d/41_shirudo_uki`, sets `GRUB_DEFAULT=saved`, and pins the Shirudo UKI as the default boot entry.
5. Removes any stray `*.pem` files and fails the build if private key material remains.

### Supported base images (`--base`)

| Preset | Distro | Arches | Notes |
| --- | --- | --- | --- |
| `ubuntu-26.04` | Ubuntu 26.04 LTS | `amd64`, `arm64` | **Recommended.** Ships `systemd >= 256`, `dracut-core`, and `systemd-ukify` (required for UKI + PCR 11 measurement). |
| `ubuntu-24.04` | Ubuntu 24.04 LTS | `amd64`, `arm64` | LTS fallback (`systemd` 255; suitable for direct-kernel/initrd boot). |
| `debian-13` | Debian 13 (Trixie) | `amd64`, `arm64` | Generic cloud image (`systemd >= 256`, `dracut-core`). |
| `al2023` | Amazon Linux 2023 | `amd64`, `arm64` | Official AL2023 KVM image (`systemd` + `dracut` + `dnf`). |
| `--base-file <path>` | Custom (`--distro ubuntu\|debian\|al2023`) | `amd64`, `arm64` | Use any local qcow2/raw base image. |

> **Why Alpine is not supported:** Shirudo's initrd and TPM measurement pipeline (`90shirudo`, `shirudo-initrd.service`, `systemd-pcrextend`, `tpm2.target`, `ukify`) requires `systemd >= 256` and `dracut`. Alpine Linux uses OpenRC and musl, so `prepare-image.sh` explicitly rejects `--base alpine`.

### Output targets (`--target`)

| Target | Output | Notes |
| --- | --- | --- |
| `qcow2` | `<output>.qcow2` | Compressed `qcow2` for local QEMU/KVM (or TCG fallback) + `swtpm`. |
| `gcp` | `<output>.tar.gz` (`disk.raw`) | Ready for `gcloud compute images create --source-uri gs://...`. Requires a Shirudo kernel built with `gVNIC` and `virtio-scsi` (not the minimal QEMU `kernel-ci.conf`). |
| `aws` | `<output>.raw` | Ready for `aws ec2 import-image`. Requires a Shirudo kernel built with `ENA` and `NVMe`. |

### Host prerequisites
- Ubuntu/Debian host: `sudo apt install libguestfs-tools qemu-utils fdisk e2fsprogs curl tar` (no root required at runtime).
- **WSL2 / hosts without `/boot/vmlinuz-*` or `/dev/kvm`:** `prepare-image.sh` automatically extracts a generic appliance kernel from the base image when `/boot/vmlinuz-*` is missing or unreadable, and falls back to `LIBGUESTFS_BACKEND_SETTINGS=force_tcg` when `/dev/kvm` is not accessible. Expect ~8–10 minutes per build under TCG.
- **Booting locally with QEMU:** install `qemu-system-x86`, `ovmf`, and `swtpm` (`swtpm-tools`), and provision `/etc/treeward/agent.env` via a NoCloud seed ISO (or cloud-init) with `TREEWARD_CONNECTOR_URL`, `TREEWARD_LOCAL_TOKEN`, and `TREEWARD_TREE_PUBKEY`.

## Key handling & provisioning
Customer operator keys and runtime tokens are **never** stored in, generated by, or baked into images built by this repository:
- `prepare-image.sh` strips `/etc/ssh/ssh_host_*`, truncates `/etc/machine-id`, and removes any stray `*.pem` files.
- `systemd/treeward-agent.service` is gated on `ConditionPathExists=/etc/treeward/agent.env` so unprovisioned images fail closed rather than crash-looping. At boot (via cloud-init or your provisioning tool), write `/etc/treeward/agent.env` (`chmod 0600`) from `/etc/treeward/agent.env.example` with your `TREEWARD_CONNECTOR_URL`, `TREEWARD_LOCAL_TOKEN`, and pinned `TREEWARD_TREE_PUBKEY`.
- `scripts/build-config-image.sh` accepts customer public certificates and vouches as inputs to build and verify a dm-verity signed Shirudo config image.

## Current scripts & docs
- `scripts/build-image.sh` — single-command wrapper that builds `treeward-agent` (optional), builds the Shirudo asset bundle, and runs `prepare-image.sh`.
- `scripts/prepare-image.sh` — downloads/verifies a public cloud image, patches it keyless via `virt-customize`, and exports `qcow2` / `gcp` / `aws` + `SHA256SUMS` + `MANIFEST.json`.
- `scripts/build-shirudo-assets.sh` — builds the signed Shirudo image asset bundle (`shirudo-image-assets.tar.gz`) consumed by `prepare-image.sh --shirudo-assets`.
- `scripts/guest/setup-shirudo.sh` — in-guest script executed by `virt-customize` to install Shirudo, build the dracut initrd and UKI, and set GRUB to boot the UKI by default.
- `scripts/build-config-image.sh` — builds and verifies a dm-verity signed Shirudo config image embedding a vouched operator certificate.
- `systemd/treeward-agent.service` & `systemd/agent.env.example` — hardened systemd unit and env template installed into prepared images.
- `docs/PHASE2.md` — full Phase 2 roadmap for public prebuilt Shirudo VM releases and builder containers.
