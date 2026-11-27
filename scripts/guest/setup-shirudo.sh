#!/usr/bin/env bash
# Guest-side Shirudo boot setup, executed inside the image by prepare-image.sh via
# virt-customize --run. Mirrors shirudo's infra/aws/packer/scripts/configure-shirudo-initrd.sh
# but runs offline (no sudo, no running kernel required).
#
# Stage directory (uploaded by prepare-image.sh): /tmp/shirudo-stage
#   shirudo-target, initial.*, runtime.*, runtime-service.conf, initrd-bootstrap.conf,
#   bpf-cert.der, gen-initrd/ (shirudo tools/gen-initrd)
#
# Usage: setup-shirudo.sh <kernel-release>
set -euo pipefail

KREL="${1:?kernel release required}"
STAGE=/tmp/shirudo-stage
KERNEL_IMAGE="/boot/vmlinuz-${KREL}"
INITRD="/boot/initrd.img-${KREL}"
UKI_DIR="/boot/efi/EFI/Linux"
UKI="${UKI_DIR}/shirudo-${KREL}.efi"

log() { printf '[setup-shirudo] %s\n' "$*"; }
die() { printf '[setup-shirudo] ERROR: %s\n' "$*" >&2; exit 1; }

for f in shirudo-target initial.img initial.verity initial.roothash initial.p7s \
  runtime.img runtime.verity runtime.roothash runtime.p7s runtime-service.conf \
  initrd-bootstrap.conf bpf-cert.der; do
  [[ -s "$STAGE/$f" ]] || die "missing staged asset: $f"
done
[[ -x "$STAGE/shirudo-target" ]] || die "shirudo-target is not executable"
[[ -x "$STAGE/gen-initrd/shirudo-gen-initrd" ]] || die "shirudo-gen-initrd missing from staged tools"
[[ -f "$KERNEL_IMAGE" ]] || die "kernel image not found: $KERNEL_IMAGE"
[[ -d "/lib/modules/${KREL}" ]] || die "kernel modules not found for ${KREL}"

export DEBIAN_FRONTEND=noninteractive

# Boot-time tooling: dracut (initrd), ukify + systemd-stub (UKI), grub (ESP entry), TPM TCTI.
apt-get update
apt-get install -y --no-install-recommends dracut-core systemd-boot-efi systemd-ukify \
  grub-common grub-efi-amd64-bin tpm2-tools
TCTI_PKG=""
for candidate in libtss2-tcti-device0t64 libtss2-tcti-device0; do
  if apt-cache show "$candidate" >/dev/null 2>&1; then TCTI_PKG="$candidate"; break; fi
done
[[ -n "$TCTI_PKG" ]] || die "no libtss2-tcti-device package available"
apt-get install -y --no-install-recommends "$TCTI_PKG"
apt-get clean
rm -rf /var/lib/apt/lists/*

command -v dracut >/dev/null || die "dracut missing after install"
command -v ukify >/dev/null || die "ukify missing after install"
[[ -f /usr/lib/systemd/boot/efi/linuxx64.efi.stub ]] || die "systemd-stub missing"

# 1. Runtime binary and signed images (same destinations as the packer path).
install -o root -g root -m 0755 "$STAGE/shirudo-target" /usr/bin/shirudo
install -d -o root -g root -m 0755 /var/lib/shirudo/images
for prefix in initial runtime; do
  for suffix in img verity roothash p7s; do
    install -o root -g root -m 0644 "$STAGE/$prefix.$suffix" "/var/lib/shirudo/images/$prefix.$suffix"
  done
done
install -D -o root -g root -m 0644 "$STAGE/runtime-service.conf" /etc/systemd/system/shirudo.service.d/verity.conf

# Keepalive / map / bpm drop-ins point at the verity runtime tree, as in the packer path.
for service in shirudo-keepalive shirudo-map-export shirudo-bpm-repo-update shirudo-bpm-tree-sync; do
  install -d -o root -g root -m 0755 "/etc/systemd/system/${service}.service.d"
done
cat > /etc/systemd/system/shirudo-keepalive.service.d/runtime.conf <<'EOF'
[Service]
ExecStart=
ExecStart=/run/shirudo/runtime/usr/bin/shirudo status --otel
EOF
cat > /etc/systemd/system/shirudo-map-export.service.d/runtime.conf <<'EOF'
[Service]
ExecStart=
ExecStart=/run/shirudo/runtime/usr/bin/shirudo upatch map --all
EOF
cat > /etc/systemd/system/shirudo-bpm-repo-update.service.d/runtime.conf <<'EOF'
[Service]
ExecStart=
ExecStart=-/run/shirudo/runtime/usr/bin/shirudo bpm repo update
ExecStart=/run/shirudo/runtime/usr/bin/shirudo bpm upgrade
EOF
cat > /etc/systemd/system/shirudo-bpm-tree-sync.service.d/runtime.conf <<'EOF'
[Service]
ExecStart=
ExecStart=/run/shirudo/runtime/usr/bin/shirudo bpm tree sync
EOF

ln -sf /run/shirudo/runtime/usr/bin/shirudo /usr/local/bin/shirudo
# treeward-agent --runtime=shirudo defaults to /usr/local/bin/shirudo-runtime.
ln -sf /run/shirudo/runtime/usr/bin/shirudo /usr/local/bin/shirudo-runtime

# 2. Bootstrap config: shirudo rejects group/other-writable bootstrap settings.
install -o root -g root -m 0644 "$STAGE/initrd-bootstrap.conf" /etc/shirudo-initrd-bootstrap.conf
RUNTIME_ROOT_HASH="$(cat "$STAGE/runtime.roothash")"
grep -Fxq "runtime.root_hash = ${RUNTIME_ROOT_HASH}" /etc/shirudo-initrd-bootstrap.conf \
  || die "bootstrap root hash does not match runtime.roothash"
grep -Fxq 'runtime.image = /var/lib/shirudo/images/runtime' /etc/shirudo-initrd-bootstrap.conf \
  || die "bootstrap must name /var/lib/shirudo/images/runtime"

# 3. Initrd with shirudo embedded (dracut, offline, for the staged kernel release).
TCTI_DEVICE="$(ldconfig -p | awk '$1 == "libtss2-tcti-device.so.0" { print $NF; exit }')"
[[ -n "$TCTI_DEVICE" && -r "$TCTI_DEVICE" ]] || die "libtss2-tcti-device.so.0 not found"

log "Building initrd for ${KREL} with shirudo embedded..."
"$STAGE/gen-initrd/shirudo-gen-initrd" --kver "$KREL" \
  --output "$INITRD" \
  --binary "$STAGE/shirudo-target" \
  --binary-path /usr/bin/shirudo \
  --cert "$STAGE/bpf-cert.der" \
  --bootstrap-conf /etc/shirudo-initrd-bootstrap.conf \
  --module-dir "$STAGE/gen-initrd" \
  -- --no-hostonly --install "$TCTI_DEVICE"

"$STAGE/gen-initrd/shirudo-gen-initrd" --check "$INITRD"
INITRD_LISTING="$(lsinitrd "$INITRD")"
grep -q 'libtss2-tcti-device\.so\.0' <<<"$INITRD_LISTING" \
  || die "libtss2-tcti-device.so.0 missing from $INITRD"
if grep -Eq '(^|[[:space:]])etc/hostname([[:space:]]|$)' <<<"$INITRD_LISTING"; then
  die "builder hostname embedded in $INITRD"
fi

# 4. UKI on the ESP: kernel + initrd + cmdline (root by UUID, shirudo params).
ESP="$(findmnt -n -o TARGET /boot/efi || true)"
[[ "$ESP" == "/boot/efi" ]] || die "EFI system partition is not mounted at /boot/efi"
ESP_UUID="$(grub-probe --target=fs_uuid /boot/efi)"
ROOT_UUID="$(blkid -s UUID -o value "$(findmnt -n -o SOURCE /)")"
[[ -n "$ROOT_UUID" ]] || die "could not determine root filesystem UUID"

CMDLINE="ro console=tty1 console=ttyS0 root=UUID=${ROOT_UUID} bpf.keyring_unsealed=1 dm_verity.keyring_unsealed=1"
install -d -o root -g root -m 0755 "$UKI_DIR"
ukify build \
  --linux="$KERNEL_IMAGE" \
  --initrd="$INITRD" \
  --cmdline="$CMDLINE" \
  --output="$UKI"
ukify inspect "$UKI" >/dev/null

# 5. GRUB entry that chainloads the UKI and make it the default.
cat > /etc/grub.d/41_shirudo_uki <<EOF
#!/bin/sh
cat <<'GRUB_EOF'
menuentry 'Shirudo UKI (${KREL})' {
    insmod part_gpt
    insmod fat
    search --no-floppy --fs-uuid --set=root ${ESP_UUID}
    chainloader /EFI/Linux/shirudo-${KREL}.efi
}
GRUB_EOF
EOF
chmod 0755 /etc/grub.d/41_shirudo_uki
# Boot the UKI by default. GRUB_DEFAULT=0 ignores saved_entry, so switch to "saved"
# before update-grub; grub-set-default then stores the entry in grubenv.
sed -i -E 's/^#?GRUB_DEFAULT=.*/GRUB_DEFAULT=saved/' /etc/default/grub
grep -qx 'GRUB_DEFAULT=saved' /etc/default/grub || die "could not set GRUB_DEFAULT=saved"
update-grub
grub-set-default "Shirudo UKI (${KREL})" || die "could not set GRUB default to the Shirudo UKI entry"
grub-editenv list | grep -Fxq "saved_entry=Shirudo UKI (${KREL})" || die "GRUB saved_entry is not the Shirudo UKI entry"
grep -Fq 'set default="${saved_entry}"' /boot/grub/grub.cfg || die "grub.cfg does not honour saved_entry"

# 6. Keyless hygiene for everything we staged.
find /etc/shirudo /var/lib/shirudo /usr/local/lib/shirudo /etc/shirudo-initrd-bootstrap.conf \
  -name '*.pem' -delete 2>/dev/null || true
if find /etc/shirudo /var/lib/shirudo /usr/local/lib/shirudo /usr/bin /usr/local/bin -name '*.pem' 2>/dev/null | grep -q .; then
  die "private key material found after staging"
fi

rm -rf "$STAGE"
log "Shirudo UKI: ${UKI}"
log "Done."
