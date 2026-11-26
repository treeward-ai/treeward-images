# Phase 2 Plan: Public Shirudo-Capable VM Images

**Goal:** Let a stranger on a clean machine boot a Shirudo-enforcing Linux VM (real `bpf-next` signed-loader LSM, dm-verity runtime/config images, and TPM 2.0 measurement) in 1–3 commands—without compiling a Linux kernel, OpenSSL 3.5.9, or `clang` 23 locally.

---

## 1. Host Prerequisites & Minimum Supported Host

| Profile | Minimum Host | CPU / RAM | Virtualization | Disk | Cold Setup Time |
| --- | --- | --- | --- | --- | --- |
| **Consumer (run prebuilt VM)** | Linux `x86_64` or `arm64` (Ubuntu 24.04+, Debian 12+, Fedora 41+, or WSL2 Ubuntu 24.04); macOS 15+ Apple M3+ via Lima (`infra/lima/shirudo.yaml`) | 4 vCPU, 8 GiB host RAM (guest uses 4 vCPU / 4 GiB) | `/dev/kvm` strongly preferred (~20–40 s boot); **TCG fallback** (`-accel tcg,thread=multi -cpu max`) works without KVM (~2–5 min boot) | ~4 GiB free (compressed qcow2 + UKI + overlay + `swtpm`) | 2–5 min (KVM) / 5–10 min (TCG) |
| **Builder / Native Operator** | Ubuntu 26.04 or Fedora 45 (or OCI container via Docker/Podman on Ubuntu 24.04+) | 4–8 vCPU, 8–16 GiB RAM | KVM recommended for `libguestfs`/`virt-customize` (TCG works but is 3–4× slower) | ~20 GiB (+25 GiB if building kernel from source) | 10–15 min (prebuilt kernel) / 30–60 min (full kernel build) |

- **Consumer host packages (Ubuntu/Debian):** `qemu-system-x86` (or `qemu-system-arm`), `qemu-utils`, `ovmf` (or `qemu-efi-aarch64`), `swtpm`, `swtpm-tools`, `cloud-image-utils`, `curl`, `openssh-client`, plus Docker or Podman if sealing customer keys via our builder container. Root is not required.
- **Native operator requirements (avoided when using the builder container):** OpenSSL >= 3.5 (`ML-DSA-87` + `X25519MLKEM768` hybrid TLS), `clang` 23 (BPF ISA v4), `libcurl >= 7.75`, `tss2-esys >= 4.0`, LuaJIT GC64, `veritysetup`, `mkfs.ext4`, `dracut-core`, `systemd-ukify`, and `ulimit -l unlimited` (`shirudo` calls `mlockall(2)`).
- **Operational note:** `testing/vm/run.sh` runs `swtpm` at `--log level=20`, which grows to multi-GiB on long-lived VMs (observed 3.0 GiB in a single day). The public launcher must cap `swtpm` logging (`level=1` or log rotation).

---

## 2. Per-Kernel-Release Artifacts

All paths and commands below come from `shirudo-dev/shirudo` (`VERSION=0.0.0-dev`).

| Artifact | Current Build Command (in `shirudo`) | Key Inputs | Outputs & Observed Sizes | Build Time | Cache / Publish? |
| --- | --- | --- | --- | --- | --- |
| **1. Patched `bpf-next` Kernel** | `testing/kernel/build-kernel.sh --llvm 20 --arch x86-64` (or `testing/vm/kernel-artifact.sh fetch` for pinned CI `.deb`s) | `bpf-next` commit `2bf3351c5f894697e8443eeef5333d4c4ce90cab` (`testing/kernel/bpf-next.commit`), 8 patches in `testing/kernel/patches/`, `kernel-ci.conf` + arch fragment, LLVM 20 + headers (`BPF_FMODRET_SCAN`), `pahole` | `bzImage` (5.8 MiB), `vmlinux.btf` (3.9 MiB), `lib/modules/7.4-shirudo-ci-20261123/` (1.6 MiB), `kernel.config` (85 KiB), `.deb`s, `kernel-ci-source.tar.zst` | 15–45 min (120 min CI timeout) | **Yes** — once per kernel bump; publish `.deb`s, `vmlinux.btf`, `vmlinux.h`, `BUILD-INFO`, `SHA256SUMS`, and source tarball (GPLv2) |
| **2. Shirudo Target & Operator Binaries + `runtime.img`** | `make target` (builds `Makefile.target-deps` static OpenSSL `3.5.9`, `curl 8.18.0`, `tpm2-tss 4.2.0` -> static PIE `shirudo-target`); `make all shirudo-build quote-check`; `make -C packaging bindeb-pkg`; `tools/gen-image/shirudo-gen-runtime ...` | Shirudo source, `vmlinux.btf` (signed-loader ABI), `clang` 23, ~387 MiB static deps cache; for `runtime.img`: `shirudo-target`, `runtime.conf`, public BPF `cert.der`, public `--config-cert` | `shirudo-target` (19 MiB unstripped / ~13 MiB stripped static PIE); operator `shirudo` (6.8 MiB), `shirudo-build` (4.9 MiB), `shirudo-quote-check` (6.7 MiB); `runtime.{img,verity,roothash,p7s}` (15 MiB default; 64 MiB in test bundle with probes) | 5–10 min cold `target-deps`; 30–60 s cached | **Binaries: Yes** (per Shirudo+kernel pair). **`runtime.img`: Per-customer** (binds BPF + config verification certs) |
| **3. dm-verity Config Image Skeleton** | `tools/gen-image/shirudo-gen-image --source <dir> --output initial --kind config --keys-dir <dir>` (wrapped by `scripts/build-config-image.sh`) | `etc/shirudo/shirudo.conf`, optional `bpm/` & `node.labels`, `keys/trusted/<fp>.{der,vouch}`, `keys/revoked/<fp>.der`, ML-DSA-87 config signer | `initial.img` (1.0 MiB ext4, `^has_journal`), `.verity` (16 KiB), `.roothash` (64 B), `.p7s` (4.8 KiB) | <2 s | **Skeleton dir: Yes.** **Signed image: Per-customer** (or ephemeral-signed initial config) |
| **4. Initrd & UKI** | `tools/gen-initrd/shirudo-gen-initrd --kver <krel> --binary <shirudo-target> --binary-path /usr/bin/shirudo --cert <bpf-cert> --bootstrap-conf uki-bootstrap.conf --output initrd.img`; then `ukify build --linux=vmlinuz --initrd=initrd.img --cmdline="... bpf.keyring_unsealed=1 dm_verity.keyring_unsealed=1" --output=shirudo.efi` | Kernel `vmlinuz` + modules, `shirudo-target`, `shirudo-initrd.service`, `uki-bootstrap.conf` (pins `runtime.root_hash`), primary `cert.der`, dracut (`systemd`, `systemd-initrd`, `systemd-pcrextend`, `90shirudo`), `libtss2-tcti-device.so.0` | `initrd.img` (~44 MiB), `shirudo.efi` UKI (~50 MiB) | 15–45 s | **Per-customer / per-`runtime.root_hash`** (rebuilt when kernel, `shirudo-target`, or embedded certs change) |
| **5. Base `qcow2` Root Image** | `testing/vm/prepare-runtime.sh` (`virt-customize` on Ubuntu 26.04 cloud image) + target kernel/package/drop-in install (modeled on `infra/aws/packer/scripts/configure-shirudo-initrd.sh`) | `ubuntu-26.04-server-cloudimg-<arch>.img` (822 MiB, provides systemd >= 256 for `tpm2.target` + dracut + `ukify`), package manifest, kernel `.deb`, `shirudo-target` `.deb`, unit drop-ins | 685 MiB overlay on 822 MiB base, or **~1.0–1.4 GiB** standalone compressed `qcow2` | 3–8 min (KVM) / 10–25 min (TCG) | **Yes** — keyless base `qcow2` is 100% public and reusable across all customers |

**Kernel patch series detail (`testing/kernel/patches/`):** Five unmerged Shirudo patches (`0020` `tpm_command` LSM hook, `0021` BPF LSM `security.bpf.` xattr reads without caller perms, `0022` sleepable LSM on 6 inode hooks, `0023` trusted `dentry->d_parent`, `0024` `mm_read_access` LSM hook under `CAP_PERFMON`) plus three build/auxiliary patches (`0001` `task_cgroup_attach`, `0002` kbuild version suffix, `0018` riscv GlobalMerge). Upstream commits `1041fca2ee8a` (`KEY_SPEC_DM_VERITY_KEYRING`) and x86-64 `31ac959c915c` (ftrace trampoline jmp bit 63) are already present in `2bf3351c5f89` (note: `Documentation/internals/kernel-patches.rst` still references an earlier commit `57fae4059380`). The currently pinned upstream CI release is `shirudo-dev/shirudo` tag `test-kernel-45212180772` (`7.4-shirudo-ci-20261123`).

**Test VM vs. production boot delta:** In `shirudo`, `testing/vm/build-bundle.sh` + `testing/vm/image-fixtures.sh` + `testing/vm/bundle-images.sh` build a test host bundle (`build/test-vm/host-bundle-bpf-next-verity/`, 108 MiB) containing ~30 test config images, a 64 MiB `runtime.img` with test probes, and test upatches, while `testing/vm/run.sh` builds a dracut initrd (`~44 MiB`) and boots QEMU via direct `-kernel`/`-initrd` (skipping `ukify`/OVMF, so PCR 11 is not measured). The production UKI path is already scripted in `infra/aws/packer/scripts/configure-shirudo-initrd.sh` and is what `treeward-images` should adopt.

---

## 3. Key Handling & Trust Boundaries

| Key | Format / Location | Role | In Public Image? |
| --- | --- | --- | --- |
| **Primary BPF signing key** | ML-DSA-87 (`signing_key.pem` on operator; `cert.der` in `runtime.img` + initrd) | Signs `.upatch` loaders & tree publications; enrolled in kernel `.bpf` keyring at boot; roots `.vouch` chain | **Private: NEVER.** Public: only if customer-supplied at seal time |
| **Vouched BPF operator key(s)** | ML-DSA-87 (`<fp>.der` + `<fp>.vouch` in config image `keys/trusted/`, max 16) | Signs `.upatch` loaders after vouch verification; can revoke primary via `keys/revoked/<fp>.der` | **Private: NEVER.** Public: supplied via `scripts/build-config-image.sh` |
| **Config signing key** | ML-DSA-87 (`signing_key.pem` on operator; `config-cert*.der` in `runtime.img`) | Signs dm-verity config root hashes (`.p7s`); enrolled in kernel `.dm-verity` keyring | **Private: NEVER.** Public: customer cert embedded in `runtime.img` |
| **UKI Secure Boot key** | X.509 RSA/ECDSA (optional locally, required for Secure Boot) | Authenticates UKI (`vmlinuz` + `initrd` + `.cmdline`) under OVMF/UEFI | **Private: NEVER.** Customer signs UKI locally if enabling Secure Boot |
| **TPM EK / AK / NV writer** | Generated inside `swtpm` / vTPM at provisioning & boot | Measures upatches (`NV 0x01818E00`, PCR 9/11/14) and signs `shirudo attest` quotes | **NEVER** — each VM creates fresh `swtpm` state on first boot |

**Public image hygiene (enforced in CI):** Published artifacts must contain **zero** `*.pem` private keys, **zero** `swtpm` state, **zero** SSH host keys, `uninitialized` `/etc/machine-id`, no builder hostname in initrd, no test probes (`shirudo-policy-probe`, `shirudo-image-fault`), and no test-limit compile flags (`-DTREE_MAX_WALK_OPS=4`).

**Customer key injection (two supported flows):**
1. **Local Seal (recommended default for strangers):** Customer pulls the keyless base `qcow2` + kernel/modules + `shirudo-target` + builder container, runs `shirudo genkey` locally, and runs `treeward-vm init --bpf-cert ... --config-keys ...` to generate `initial.*`, `runtime.*`, `initrd`, and `UKI` locally in ~45 s, then boots QEMU + fresh `swtpm`. Customer holds 100% of root trust; `scripts/build-config-image.sh` remains the config-image builder inside this flow.
2. **Prebuilt Demo / Dual-Cert Takeover (AWS Packer pattern):** Mirrors `.github/scripts/build-image-assets.sh`: CI signs `initial.*` with a throwaway config key (deleted immediately) and accepts a public `additional_config_cert` in `runtime.img` so the customer can sign live config updates (`shirudo image update`) without rebuilding the UKI. Still requires either a customer-supplied primary BPF cert or revoking a bootstrap primary cert in the customer's first signed config.

---

## 4. Publishing Strategy & Versioning

- **GitHub Releases (`treeward-ai/treeward-images`) — Primary for Phase 2:** Free for public repos, 2 GiB per-asset cap easily fits compressed `qcow2` (~1.0–1.4 GiB), kernel `.deb`/BTF (~15 MiB), `shirudo-target` (~13 MiB), `MANIFEST.json`, and `SHA256SUMS` (+ GitHub Artifact Attestations / Cosign). Plain `curl` download with zero auth—same pattern as `shirudo-dev/shirudo`'s `test-kernel-*` prereleases.
- **OCI Registry (`ghcr.io/treeward-ai/treeward-images`) — Companion for Builder/Operator Container:** Publishes the Ubuntu 26.04 container holding `shirudo` (operator), `shirudo-build`, `shirudo-gen-{image,runtime,initrd}`, `clang-23`, OpenSSL 3.5.9, `veritysetup`, `dracut`, and `ukify`. Eliminates host toolchain pain on Ubuntu 24.04 and macOS. (Can also mirror `qcow2` via ORAS later if images exceed 2 GiB.)
- **GCS (`gs://...`) — Deferred to GCP/GKE milestone:** Only required when importing `disk.raw.tar.gz` into Compute Engine custom images (`gcloud compute images create --source-uri`).
- **Versioning scheme:** Immutable tags `v<YYYY.MM.DD>-k<krel>-s<shirudo_sha7>` (e.g., `v2026.11.26-k7.4-shirudo-ci-20261123-s8c35953`) or SemVer `v0.<minor>.<patch>` paired with a machine-readable `MANIFEST.json` recording `bpf_next_commit`, `kernel_release`, `kernel_patches_sha256`, `shirudo_commit`, `ubuntu_rootfs_sha256`, `openssl_version`, and SHA-256 of every release file.

---

## 5. Gaps Blocking a Fully Public Build

1. **Out-of-tree kernel patches:** Five required Shirudo patches (`0020`–`0024`) plus three auxiliary patches (`0001`, `0002`, `0018`) are not merged into mainline Linux or `bpf-next`. Until upstreamed, `treeward-images` must track and rebuild/republish a custom kernel.
2. **CI kernel is non-deployable for cloud/bare-metal:** `testing/kernel/kernel-ci.conf` builds from `allnoconfig` with minimal QEMU/ENA drivers, omits GCP `gVNIC`/`virtio-scsi` and bare-metal drivers, and enables `AF_ALG` solely for CVE-2026-31431 tests. Production configs live in `shirudo-dev/kernel` (external/not bundled in `shirudo`). Acceptable for local QEMU Milestone 1, **blocker for GCP/GKE**.
3. **TCG fallback lives on a fork branch:** Commit `ce59302` (`testing/vm: fall back to TCG when /dev/kvm is unavailable`) sits on `damianFC/shirudo` (`feat/qemu-tcg-fallback`), not `shirudo-dev/shirudo:main`, and only patches `x86_64` (not `aarch64`). `treeward-images` should own its own standalone QEMU launcher rather than wrapping `testing/vm/run.sh`.
4. **Coupling to local checkout & test bundle:** `testing/vm/run.sh` assumes `build/test-vm/host-bundle-bpf-next-verity`, 9p host mounts (`shirudo-src`, `shirudo-bundle`), and test-only flags (`-DTREE_MAX_WALK_OPS=4`). `scripts/build-config-image.sh` similarly requires `--shirudo-dir` pointing at a compiled checkout.
5. **OpenSSL 3.5.9 + `clang` 23 host friction:** Ubuntu 24.04 ships OpenSSL 3.0 and older clang, forcing manual builds of OpenSSL 3.5.9 (`Makefile.target-deps`) and `apt.llvm.org` repos. Shipping the Ubuntu 26.04 builder container removes this for strangers, but CI must maintain that container image.
6. **Direct `-kernel`/`-initrd` vs UKI + OVMF (PCR 11 gap):** `testing/vm/run.sh` boots QEMU directly without `systemd-stub`, so `systemd-pcrphase-initrd.service` never measures `enter-initrd` into PCR 11. Real attestation verification requires booting a `ukify` UKI under OVMF UEFI (as `infra/aws/packer/scripts/configure-shirudo-initrd.sh` already implements for EC2).
7. **Upstream `shirudo` pre-release churn:** `shirudo` is `0.0.0-dev` with no tagged releases; CLI flags, `shirudo.conf` schema, and BTF ABI checks can break between commits, requiring strict SHA pinning.
8. **Incomplete key-sealing orchestration:** `scripts/build-config-image.sh` builds only the config image and assumes an already-vouched cert; strangers also need automated `shirudo-gen-runtime` + `shirudo-gen-initrd` + `ukify` wiring.

---

## 6. Phased Work Breakdown

| Phase | Scope & Deliverable | Depends On | Parallel With | Effort (person-days) | Uncertainty & Risk |
| --- | --- | --- | --- | --- | --- |
| **P0: Pin & Contract** | Pin `shirudo` SHA & kernel artifact (`test-kernel-45212180772`), define `MANIFEST.json` schema, finalize release naming & key-flow UX | None | — | 1–2 d | **Low** — mostly decisions |
| **P1: Builder/Operator OCI Image** | Publish `ghcr.io/treeward-ai/treeward-images-builder` (Ubuntu 26.04 + OpenSSL 3.5.9 + `clang` 23 + `shirudo` operator/target + `dracut` + `ukify` + `veritysetup`) | P0 | P2 | 2–3 d | **Low** — mirrors `testing/container/Containerfile` & `packages.yml` |
| **P2: Keyless Base `qcow2` CI** | GitHub Actions workflow building keyless Ubuntu 26.04 `qcow2` (pinned kernel `.deb`, `shirudo-target`, unit drop-ins, zero keys/machine-id) + `SHA256SUMS` + `MANIFEST.json` on GitHub Releases | P0 | P1 | 3–5 d | **Medium** — `virt-customize` under TCG on GitHub runners without KVM can be slow/flaky; may need chroot/nbd or KVM-enabled runners |
| **P3: Stranger Launcher (`treeward-vm`)** | 1–3 command CLI (`init` / `up` / `ssh` / `verify`): pulls release, seals customer keys via P1 container (`initial` + `runtime` + `initrd` + `UKI`), boots OVMF+QEMU (auto KVM/TCG on `x86_64`/`arm64`) + `swtpm` (capped logs) | P1, P2 | — | 3–5 d | **Medium** — OVMF+UKI boot + PCR 11 verification under both KVM and TCG; WSL2/macOS Lima testing |
| **P4: Hardened Deployable Kernel** | Replace `kernel-ci.conf` with hardened deployable config (drop `AF_ALG`, enable `gVNIC`/`virtio-scsi`, `MODULE_SIG_FORCE`), build/publish from `treeward-images` CI (or mirror `shirudo-dev/kernel`), optional Secure Boot UKI signing | P2, P3 | — | 4–8 d | **High** — depends on whether `shirudo-dev/kernel` becomes public and how often `bpf-next` patches need rebasing |
| **P5: GCP / GKE Standard Image** | Export `disk.raw.tar.gz` to GCS, `gcloud compute images create` (`UEFI_COMPATIBLE`, `GVNIC`, Shielded vTPM), verify `shirudo init` + `attest` on GCE & GKE Standard | P4 | — | 4–7 d | **High** — GCE Shielded vTPM/UKI boot quirks & GKE Standard custom-image node bootstrap |

*Total to Milestone 1 (P0–P3): ~9–15 person-days (~6–10 calendar days with P1/P2 parallelized). Total through GCP/GKE (P4–P5): +8–15 person-days.*

---

## 7. Recommended First Milestone & Acceptance Test

**Milestone 1 (M1 = P0 + P1 + P2 + P3):** *Reproducible keyless `qcow2` and builder container built in GitHub Actions from the pinned `7.4-shirudo-ci` kernel, bootable by a stranger on Linux (KVM or TCG) with their own ML-DSA-87 key in 3 commands:*

```bash
./scripts/treeward-vm pull v2026.11.26-k7.4-shirudo-ci-20261123-s8c35953
./scripts/treeward-vm init --keys-dir ~/.treeward-keys   # generates/seals customer cert -> runtime + initial + UKI
./scripts/treeward-vm up                                 # starts swtpm + OVMF + QEMU (auto KVM/TCG)
```

**Acceptance Test (automated in CI & verified manually on clean Ubuntu 24.04 without KVM):**
1. **Clean host check:** Host has only Docker/Podman, QEMU, `ovmf`, `swtpm`, `curl` (no `shirudo` checkout, no OpenSSL 3.5, no `clang` 23).
2. **Release hygiene check:** Downloaded release archives pass `sha256sum -c SHA256SUMS`; `qcow2` inspection confirms zero `*.pem` files, zero `swtpm` state, and `/etc/machine-id` is `uninitialized`.
3. **Boot & enforcement check:** Inside booted guest, `uname -r` matches `MANIFEST.json`; `/run/shirudo/runtime/usr/bin/shirudo status --show-full` exits `0` with `Status: ok`, all 7 conditions `OK` (`LsmAttached`, `KeyringSealed`, `ChainIntact`, `UpatchesMeasured`, `TpmMeasured`, `ConfigActive`, `XdpCovered`), `Bound in: initrd` (PCR 11 measured via UKI), and `keys/signing_key.pem absent`.
4. **Negative tamper checks:** Running `/usr/bin/shirudo status` fails (`Permission denied`); writing under `/var/lib/shirudo` fails and increments `SealWrite`; an unsigned BPF load fails and increments `LoadNotLoader`.
5. **End-to-end upatch & attestation:** Stranger signs a sample upatch with `~/.treeward-keys` via the builder container, loads it on the guest, runs `shirudo attest --challenge`, and verifies the TPM quote offline.
