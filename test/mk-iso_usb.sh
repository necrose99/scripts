#!/usr/bin/env bash
#/usr/local/bin/mk-iso_usb.sh

set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <input.qcow2> [output.iso]" >&2
    exit 1
fi

QCOW2_IN="$(realpath "$1")"
OUT_ISO="${2:-${QCOW2_IN%.qcow2}-usb.iso}"
WORK_DIR="$(mktemp -d /var/tmp/mk-iso-usb.XXXXXX)"
MNT_DIR="${WORK_DIR}/mnt"
ISO_ROOT="${WORK_DIR}/iso"
NBD_DEV="/dev/nbd0"

cleanup() {
    set +e
    mountpoint -q "${MNT_DIR}/boot/efi" && umount "${MNT_DIR}/boot/efi"
    mountpoint -q "${MNT_DIR}/boot" && umount "${MNT_DIR}/boot"
    mountpoint -q "${MNT_DIR}" && umount "${MNT_DIR}"
    qemu-nbd --disconnect "${NBD_DEV}" >/dev/null 2>&1
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

for tool in qemu-nbd partprobe mksquashfs xorriso mkfs.vfat mcopy grub-mkimage; do
    command -v "${tool}" >/dev/null 2>&1 || { echo "Missing required tool: ${tool}" >&2; exit 1; }
done

mkdir -p "${MNT_DIR}" "${ISO_ROOT}"/{boot/grub,EFI/BOOT,LiveOS}

# 1. Attach QCOW2 and mount root + boot/EFI partitions
modprobe nbd max_part=8
qemu-nbd --connect="${NBD_DEV}" --read-only "${QCOW2_IN}"
partprobe "${NBD_DEV}"
sleep 1

# Auto-detect root (largest partition) and EFI/boot (vfat or small ext4)
ROOT_PART="$(lsblk -lnpo NAME,SIZE,TYPE "${NBD_DEV}" | awk '$3=="part"{print $1}' | tail -n1)"
BOOT_PART="$(lsblk -lnpo NAME,FSTYPE,TYPE "${NBD_DEV}" | awk '$3=="part" && ($2=="vfat" || $2=="ext4"){print $1; exit}')"

mount -o ro "${ROOT_PART}" "${MNT_DIR}"
if [[ -n "${BOOT_PART}" && "${BOOT_PART}" != "${ROOT_PART}" ]]; then
    if [[ -d "${MNT_DIR}/boot/efi" ]] && blkid -o value -s TYPE "${BOOT_PART}" | grep -qx "vfat"; then
        mount -o ro "${BOOT_PART}" "${MNT_DIR}/boot/efi"
    else
        mount -o ro "${BOOT_PART}" "${MNT_DIR}/boot"
    fi
fi

# 2. Copy kernel & initramfs from QCOW2 /boot
VMLINUZ="$(find "${MNT_DIR}/boot" -maxdepth 1 -name 'vmlinuz-*' -o -name 'Image*' | sort -V | tail -n1)"
INITRD="$(find "${MNT_DIR}/boot" -maxdepth 1 -name 'initramfs-*' -o -name 'initrd*' | sort -V | tail -n1)"

[[ -n "${VMLINUZ}" ]] || { echo "No kernel found in ${MNT_DIR}/boot" >&2; exit 1; }
cp -v "${VMLINUZ}" "${ISO_ROOT}/boot/vmlinuz"
[[ -n "${INITRD}" ]] && cp -v "${INITRD}" "${ISO_ROOT}/boot/initrd.img"

# 3. Pack rootfs into SquashFS for USB/ISO live boot
mksquashfs "${MNT_DIR}" "${ISO_ROOT}/LiveOS/squashfs.img" \
    -comp zstd -Xcompression-level 15 -noappend \
    -e boot/* tmp/* var/tmp/* proc/* sys/* dev/* run/*

# 4. Build standalone RV64/ARM64 UEFI GRUB binary + FAT EFI boot image
ARCH_UNAME="$(file -b "${VMLINUZ}")"
if echo "${ARCH_UNAME}" | grep -qi "RISC-V"; then
    GRUB_FMT="riscv64-efi"
    EFI_BOOT_NAME="BOOTRISCV64.EFI"
else
    GRUB_FMT="arm64-efi"
    EFI_BOOT_NAME="BOOTAA64.EFI"
fi

cat > "${ISO_ROOT}/boot/grub/grub.cfg" <<'EOF'
set timeout=5
set default=0

menuentry "Gentoo RV64/ARM64 Hardened Xfce4 (Live USB/ISO)" {
    search --no-floppy --set=root --label GENTOO_RV64_USB
    linux /boot/vmlinuz root=live:CDLABEL=GENTOO_RV64_USB rd.live.image rd.live.squashimg=squashfs.img rw quiet
    initrd /boot/initrd.img
}

menuentry "Gentoo RV64/ARM64 Hardened Xfce4 (Console / Debug)" {
    search --no-floppy --set=root --label GENTOO_RV64_USB
    linux /boot/vmlinuz root=live:CDLABEL=GENTOO_RV64_USB rd.live.image rd.live.squashimg=squashfs.img rw systemd.unit=multi-user.target
    initrd /boot/initrd.img
}
EOF

# Build standalone EFI binary with embedded modules (works even without host cross-grub libs if copied from QCOW2)
EXISTING_EFI="$(find "${MNT_DIR}" -iname 'grubriscv64.efi' -o -iname 'grubaa64.efi' 2>/dev/null | head -n1)"
if [[ -n "${EXISTING_EFI}" ]]; then
    cp -v "${EXISTING_EFI}" "${ISO_ROOT}/EFI/BOOT/${EFI_BOOT_NAME}"
else
    grub-mkimage -O "${GRUB_FMT}" -o "${ISO_ROOT}/EFI/BOOT/${EFI_BOOT_NAME}" \
        -p /boot/grub part_gpt part_msdos fat iso9660 ext2 squash4 search search_label linux normal boot configfile
fi

# Create 32 MiB FAT16/32 efiboot.img for El Torito UEFI boot
dd if=/dev/zero of="${WORK_DIR}/efiboot.img" bs=1M count=32 status=none
mkfs.vfat -n "EFIBOOT" "${WORK_DIR}/efiboot.img" >/dev/null
mmd -i "${WORK_DIR}/efiboot.img" ::/EFI ::/EFI/BOOT
mcopy -i "${WORK_DIR}/efiboot.img" "${ISO_ROOT}/EFI/BOOT/${EFI_BOOT_NAME}" "::/EFI/BOOT/${EFI_BOOT_NAME}"
cp "${WORK_DIR}/efiboot.img" "${ISO_ROOT}/boot/grub/efiboot.img"

# 5. Generate hybrid UEFI + GPT ISO with 15 MiB (30720 * 512B) front offset for SBC SPL/OpenSBI headroom
xorriso -as mkisofs \
    -iso-level 3 \
    -full-iso9660-filenames \
    -volid "GENTOO_RV64_USB" \
    -partition_offset 16 \
    -eltorito-alt-boot \
    -e boot/grub/efiboot.img \
    -no-emul-boot \
    -isohybrid-gpt-basdat \
    -append_partition 2 0xef "${WORK_DIR}/efiboot.img" \
    -output "${OUT_ISO}" \
    "${ISO_ROOT}"

echo "Created hybrid USB/ISO image: ${OUT_ISO}"

# In the tool check:
for tool in qemu-nbd partprobe gensquashfs xorriso mkfs.vfat mcopy grub-mkimage; do
    command -v "${tool}" >/dev/null 2>&1 || { echo "Missing required tool: ${tool}" >&2; exit 1; }
done

# 3. Pack rootfs into Zstd SquashFS via sys-fs/squashfs-tools-ng (gensquashfs)
gensquashfs --pack-dir "${MNT_DIR}" \
    --compressor zstd \
    --comp-extra level=15 \
    --defaults "uid=0,gid=0" \
    --exclude-file <(printf "boot/*\ntmp/*\nvar/tmp/*\nproc/*\nsys/*\ndev/*\nrun/*\n") \
    "${ISO_ROOT}/LiveOS/squashfs.img"
