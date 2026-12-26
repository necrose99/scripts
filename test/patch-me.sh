#/usr/local/bin/patch-me.sh
#!/usr/bin/env bash
set -euo pipefail

TARGET="/usr/local/bin/mk-rv64-twk-stages.sh"
[[ -f "${TARGET}" ]] || { echo "Missing ${TARGET}" >&2; exit 1; }

cp -av "${TARGET}" "${TARGET}.bak.$(date +%Y%m%d%H%M%S)"

cat > "${TARGET}" <<'SCRIPT_EOF'
#!/usr/bin/env bash
set -euo pipefail

OVERLAY="/usr/local/gentoo-local"
GENTOO_PROFILES="/var/db/repos/gentoo/profiles"
GURU_REPO="/var/db/repos/guru"
RELENG="/usr/src/releng"
SPEC_OUT="/var/tmp/catalyst/specs"
PORTAGE_CONF="/var/tmp/catalyst/config/portage/rv64-twk"
OVERLAY_FILES="/var/tmp/catalyst/overlay-xfce"

mkdir -p "${OVERLAY}"/{metadata,profiles} "${SPEC_OUT}" \
         "${PORTAGE_CONF}"/{package.use,package.accept_keywords,env,package.env} \
         "${OVERLAY_FILES}/etc/greetd" \
         "${OVERLAY_FILES}/etc/dracut.conf.d"

# 1. Seed Portage config from /usr/src/releng/
if [[ -d "${RELENG}/releases/portage/stages" ]]; then
    cp -a "${RELENG}/releases/portage/stages/." "${PORTAGE_CONF}/"
fi

# 2. Repo metadata & symlink bridge (including GURU if present)
if [[ -d "${GURU_REPO}" ]]; then
    cat > "${OVERLAY}/metadata/layout.conf" <<'EOF'
masters = gentoo guru
thin-manifests = true
EOF
    EXTRA_REPOS="${OVERLAY} ${GURU_REPO}"
else
    cat > "${OVERLAY}/metadata/layout.conf" <<'EOF'
masters = gentoo
thin-manifests = true
EOF
    EXTRA_REPOS="${OVERLAY}"
fi

echo "gentoo-local" > "${OVERLAY}/profiles/repo_name"
ln -sfn "${GENTOO_PROFILES}" "${OVERLAY}/profiles/gentoo"

# 3. Clone non-arch files from arm64/23.0/hardened into RV64 hardened + CET mixin
ARM64_HARDENED="${GENTOO_PROFILES}/default/linux/arm64/23.0/hardened"
MIXIN_DIR="${OVERLAY}/profiles/features/rv64-hardened-cet"
mkdir -p "${MIXIN_DIR}"
echo "8" > "${MIXIN_DIR}/eapi"
echo "../../gentoo/features/hardened" > "${MIXIN_DIR}/parent"

if [[ -d "${ARM64_HARDENED}" ]]; then
    for f in "${ARM64_HARDENED}"/*; do
        base="$(basename "$f")"
        [[ "$base" == "parent" || "$base" == "eapi" || ! -f "$f" ]] && continue
        sed -E 's/-mbranch-protection=[^" ]+//g; s/\barm64\b/riscv/g' "$f" > "${MIXIN_DIR}/${base}"
    done
fi

grep -qxF -- '-cet' "${MIXIN_DIR}/use.mask" 2>/dev/null || echo "-cet" >> "${MIXIN_DIR}/use.mask"
for flag in cet pie ssp; do
    grep -qxF -- "${flag}" "${MIXIN_DIR}/use.force" 2>/dev/null || echo "${flag}" >> "${MIXIN_DIR}/use.force"
done

cat >> "${MIXIN_DIR}/package.use.force" <<'EOF'
sys-devel/binutils cet
sys-devel/gcc cet
sys-libs/glibc cet
EOF

cat >> "${MIXIN_DIR}/make.defaults" <<'EOF'
RV64_HARDENED_CFLAGS="-fstack-clash-protection -fstack-protector-strong -D_FORTIFY_SOURCE=3"
CFLAGS="${CFLAGS} ${RV64_HARDENED_CFLAGS}"
CXXFLAGS="${CXXFLAGS} ${RV64_HARDENED_CFLAGS}"
LDFLAGS="${LDFLAGS} -Wl,-z,relro -Wl,-z,now -Wl,-z,noexecstack"
GRUB_PLATFORMS="efi-64"

# Discrete PCIe GPUs (Milk-V Pioneer/Jupiter) + Embedded SoC/Laptop + QEMU GPUs
VIDEO_CARDS="amdgpu radeon radeonsi nouveau intel panfrost lima virgl fbdev"

# Enable all LLVM backend targets
LLVM_TARGETS="AArch64 AMDGPU ARM AVR BPF Hexagon Lanai LoongArch Mips MSP430 NVPTX PowerPC RISCV Sparc SystemZ VE WebAssembly X86 XCore"
EOF

# 4. Build RV64 desktop profile variants (OpenRC & systemd, nomultilib & multilib, GCC & LLVM)
RV64_BASE="default/linux/riscv/23.0/rv64"
create_rv64_profile() {
    local name="$1" upstream_rel="$2" use_llvm="$3"
    local pdir="${OVERLAY}/profiles/${RV64_BASE}/${name}"
    mkdir -p "${pdir}"
    echo "8" > "${pdir}/eapi"
    {
        echo "../../../../../../gentoo/${upstream_rel}"
        echo "../../../../../../features/rv64-hardened-cet"
        [[ "${use_llvm}" == "yes" ]] && echo "../../../../../../gentoo/features/llvm"
    } > "${pdir}/parent"
}

create_rv64_profile "hardened-nomultilib-desktop-openrc"       "${RV64_BASE}/lp64d/desktop"            "no"
create_rv64_profile "hardened-nomultilib-desktop-systemd"      "${RV64_BASE}/lp64d/desktop/systemd"    "no"
create_rv64_profile "hardened-multilib-desktop-openrc"         "${RV64_BASE}/multilib/desktop"         "no"
create_rv64_profile "hardened-multilib-desktop-systemd"        "${RV64_BASE}/multilib/desktop/systemd" "no"
create_rv64_profile "hardened-nomultilib-desktop-llvm-openrc"  "${RV64_BASE}/lp64d/desktop"            "yes"
create_rv64_profile "hardened-nomultilib-desktop-llvm-systemd" "${RV64_BASE}/lp64d/desktop/systemd"    "yes"
create_rv64_profile "hardened-multilib-desktop-llvm-openrc"    "${RV64_BASE}/multilib/desktop"         "yes"
create_rv64_profile "hardened-multilib-desktop-llvm-systemd"   "${RV64_BASE}/multilib/desktop/systemd" "yes"

# 5. RV64 hardened fallback env
cat > "${PORTAGE_CONF}/env/fortify2.conf" <<'EOF'
CFLAGS="${CFLAGS} -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=2"
CXXFLAGS="${CXXFLAGS} -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=2"
EOF
cat > "${PORTAGE_CONF}/package.env/rv64-hardened-workarounds" <<'EOF'
dev-libs/libffi fortify2.conf
EOF

# 6. Extra USE flags & keywords (init-specific cron, dracut+grub, Lua 5.4, Xfce4, greetd, LLVM)
cat > "${PORTAGE_CONF}/package.use/99-twk-extras" <<'EOF'
sys-kernel/installkernel dracut grub
sys-kernel/gentoo-kernel-bin initramfs
net-dns/avahi mdnsresponder-compat dbus
sys-devel/distcc gtk zeroconf
xfce-base/xfce4-meta svg upower
gui-apps/greetd -qt5
sys-process/systemd-cron cron-boot etc-crontab-systemd minutely runparts setgid yearly
sys-devel/clang default-compiler-rt default-lld default-libcxx llvm-libunwind
*/* LUA_TARGETS: -* lua5-4
*/* LUA_SINGLE_TARGET: -* lua5-4
EOF

cat > "${PORTAGE_CONF}/package.accept_keywords/99-twk-guru" <<'EOF'
app-portage/time64-prep ~riscv ~arm64 ~amd64
app-portage/gpkg ~riscv ~arm64 ~amd64
sys-process/systemd-cron ~riscv ~arm64 ~amd64
EOF

# 7. Root overlay: greetd + gtkgreet + dracut (with dmsquash-live for mk-iso_usb.sh)
cat > "${OVERLAY_FILES}/etc/greetd/config.toml" <<'EOF'
[terminal]
vt = 7

[default_session]
command = "cage -s -- gtkgreet -l -c startxfce4"
user = "greetd"
EOF

cat > "${OVERLAY_FILES}/etc/greetd/environments" <<'EOF'
startxfce4
/bin/bash
EOF

cat > "${OVERLAY_FILES}/etc/dracut.conf.d/rv64-hardware.conf" <<'EOF'
add_drivers+=" nvme mmc_block sdhci sdhci-pltfm virtio_blk virtio_pci virtio_gpu amdgpu radeon simpledrm "
add_dracutmodules+=" dmsquash-live "
hostonly="no"
EOF

# 8. Auto-detect gentoo-kernel-bin vs gentoo-kernel on RV64
RV64_KERNEL_PKG="sys-kernel/gentoo-kernel"
if grep -rq 'KEYWORDS=.*riscv' /var/db/repos/gentoo/sys-kernel/gentoo-kernel-bin/*.ebuild 2>/dev/null; then
    RV64_KERNEL_PKG="sys-kernel/gentoo-kernel-bin"
fi

# 9. Emit Catalyst stage3, stage4-xfce, and qcow2 diskimage specs
write_spec_suite() {
    local tag="$1" subarch="$2" profile="$3" init_sys="$4" seed="$5" interp="$6" kernel_pkg="$7"

    cat > "${SPEC_OUT}/${tag}-stage3.spec" <<EOF
subarch: ${subarch}
version_stamp: ${tag}-@TIMESTAMP@
target: stage3
rel_type: 23.0-hardened
profile: ${profile}
snapshot_treeish: stable
source_subpath: ${seed}
repos: ${EXTRA_REPOS}
portage_confdir: ${PORTAGE_CONF}
interpreter: ${interp}
update_seed: yes
update_seed_command: --update --deep --newuse @world
EOF

    cat > "${SPEC_OUT}/${tag}-stage4-xfce.spec" <<EOF
subarch: ${subarch}
version_stamp: ${tag}-xfce-@TIMESTAMP@
target: stage4
rel_type: 23.0-hardened
profile: ${profile}
snapshot_treeish: stable
source_subpath: 23.0-hardened/stage3-${subarch}-${tag}-@TIMESTAMP@
repos: ${EXTRA_REPOS}
portage_confdir: ${PORTAGE_CONF}
interpreter: ${interp}
compression_mode: zstd
stage4/root_overlay: ${OVERLAY_FILES}

stage4/use:
	avahi
	cet
	distcc
	dracut
	grub
	hardened
	pie
	ssp

stage4/packages:
	virtual/service-manager
	virtual/dbus
	virtual/cron
	virtual/ssh
	virtual/libusb
	virtual/libudev
	virtual/resolvconf
	virtual/tmpfiles
	virtual/rubygems
	app-eselect/eselect-repository
	app-portage/portage-utils
	app-portage/gpkg
	app-portage/time64-prep
	app-portage/mirrorselect
	app-portage/gentoolkit
	app-portage/conf-update
	app-portage/cpuid2cpuflags
	app-portage/elt-patches
	app-portage/eix
	app-portage/emerge-delta-webrsync
	app-portage/euses
	app-portage/flaggie
	sys-kernel/installkernel
	sys-kernel/dracut
	${kernel_pkg}
	sys-kernel/linux-firmware
	sys-boot/grub
	sys-boot/u-boot-tools
	dev-lang/lua
	net-dns/avahi
	sys-devel/distcc
	xfce-base/xfce4-meta
	x11-terms/xfce4-terminal
	gui-apps/greetd
	gui-apps/gtkgreet
	gui-wm/cage
$(if [[ "${init_sys}" == "openrc" ]]; then
    cat <<'OPENRC_PKGS'
	sys-process/fcron
	sys-apps/systemd-utils
	sys-auth/elogind
	sys-apps/openrc-settingsd
	gui-libs/display-manager-init
OPENRC_PKGS
elif [[ "${init_sys}" == "systemd" ]]; then
    cat <<'SYSD_PKGS'
	sys-process/systemd-cron
SYSD_PKGS
fi)

stage4/rcadd:
	avahi-daemon|default
	distccd|default
	greetd|default
$(if [[ "${init_sys}" == "openrc" ]]; then
    cat <<'OPENRC_RC'
	fcron|default
	elogind|default
	openrc-settingsd|default
OPENRC_RC
fi)
EOF

    cat > "${SPEC_OUT}/${tag}-diskimage-stage1.spec" <<EOF
subarch: ${subarch}
version_stamp: ${tag}-xfce-@TIMESTAMP@
target: diskimage-stage1
rel_type: 23.0-hardened
profile: ${profile}
snapshot_treeish: stable
source_subpath: 23.0-hardened/stage4-${subarch}-${tag}-xfce-@TIMESTAMP@
repos: ${EXTRA_REPOS}
portage_confdir: ${PORTAGE_CONF}
interpreter: ${interp}

diskimage/packages:
	sys-boot/grub
	sys-boot/u-boot-tools
	sys-fs/dosfstools
	sys-fs/e2fsprogs
EOF

    cat > "${SPEC_OUT}/${tag}-s4-xfce-desktop-qcow2.spec" <<EOF
subarch: ${subarch}
version_stamp: s4-xfce-desktop-@TIMESTAMP@
target: diskimage-stage2
rel_type: 23.0-hardened
profile: ${profile}
snapshot_treeish: stable
source_subpath: 23.0-hardened/diskimage-stage1-${subarch}-${tag}-xfce-@TIMESTAMP@
repos: ${EXTRA_REPOS}
portage_confdir: ${PORTAGE_CONF}
interpreter: ${interp}
diskimage/type: qcow2
diskimage/boot/kernel: gentoo
EOF
}

# RV64 specs
write_spec_suite "rv64-hardened-multilib-desktop-systemd"       "rv64_multilib" "gentoo-local:${RV64_BASE}/hardened-multilib-desktop-systemd"       "systemd" "23.0-hardened/stage3-rv64_multilib-seed"  "/usr/bin/qemu-riscv64" "${RV64_KERNEL_PKG}"

write_spec_suite "rv64-hardened-multilib-desktop-openrc"        "rv64_multilib" "gentoo-local:${RV64_BASE}/hardened-multilib-desktop-openrc"        "openrc"  "23.0-hardened/stage3-rv64_multilib-seed"  "/usr/bin/qemu-riscv64" "${RV64_KERNEL_PKG}"
write_spec_suite "rv64-hardened-multilib-desktop-llvm-systemd"  "rv64_multilib" "gentoo-local:${RV64_BASE}/hardened-multilib-desktop-llvm-systemd"  "systemd" "23.0-hardened/stage3-rv64_multilib-seed"  "/usr/bin/qemu-riscv64" "${RV64_KERNEL_PKG}"
write_spec_suite "rv64-hardened-nomultilib-desktop-systemd"     "rv64_lp64d"    "gentoo-local:${RV64_BASE}/hardened-nomultilib-desktop-systemd"     "systemd" "default/stage3-rv64_lp64d-systemd-latest" "/usr/bin/qemu-riscv64" "${RV64_KERNEL_PKG}"
write_spec_suite "rv64-hardened-nomultilib-desktop-openrc"      "rv64_lp64d"    "gentoo-local:${RV64_BASE}/hardened-nomultilib-desktop-openrc"      "openrc"  "default/stage3-rv64_lp64d-openrc-latest"  "/usr/bin/qemu-riscv64" "${RV64_KERNEL_PKG}"
write_spec_suite "rv64-hardened-nomultilib-desktop-llvm-openrc" "rv64_lp64d"    "gentoo-local:${RV64_BASE}/hardened-nomultilib-desktop-llvm-openrc" "openrc"  "default/stage3-rv64_lp64d-openrc-latest"  "/usr/bin/qemu-riscv64" "${RV64_KERNEL_PKG}"

ARM64 upstream desktop + hardened/llvm specs

write_spec_suite "arm64-hardened-desktop-openrc"  "arm64" "gentoo:default/linux/arm64/23.0/hardened/desktop"         "openrc"  "default/stage3-arm64-hardened-openrc-latest"  "/usr/bin/qemu-aarch64" "sys-kernel/gentoo-kernel-bin"
write_spec_suite "arm64-hardened-desktop-systemd" "arm64" "gentoo:default/linux/arm64/23.0/hardened/desktop/systemd" "systemd" "default/stage3-arm64-hardened-systemd-latest" "/usr/bin/qemu-aarch64" "sys-kernel/gentoo-kernel-bin"
write_spec_suite "arm64-llvm-desktop-openrc"      "arm64" "gentoo:default/linux/arm64/23.0/llvm/desktop"             "openrc"  "default/stage3-arm64-llvm-openrc-latest"      "/usr/bin/qemu-aarch64" "sys-kernel/gentoo-kernel-bin"
write_spec_suite "arm64-llvm-desktop-systemd"     "arm64" "gentoo:default/linux/arm64/23.0/llvm/desktop/systemd"     "systemd" "default/stage3-arm64-llvm-systemd-latest" "/usr/bin/qemu-aarch64" "sys-kernel/gentoo-kernel-bin"

10. Backup specs & portage configs to /usr/local/gentoo-local and auto-commit

bk-specs() {
mkdir -p "${OVERLAY}/specs" "${OVERLAY}/portage-conf"
cp -av "${SPEC_OUT}/"*.spec "${OVERLAY}/specs/"
cp -a "${PORTAGE_CONF}/." "${OVERLAY}/portage-conf/"
if [[ ! -d "${OVERLAY}/.git" ]]; then
git -C "${OVERLAY}" init -b main
git -C "${OVERLAY}" config user.name "Gentoo RV64 Builder"
git -C "${OVERLAY}" config user.email "demo@localhost.lan"
cat > "${OVERLAY}/.gitignore" <<'EOF'
profiles/gentoo
.tar.
*.qcow2
EOF
fi
git -C "${OVERLAY}" add -A
if ! git -C "${OVERLAY}" diff --cached --quiet; then
git -C "${OVERLAY}" commit -m "RELENG-PLZ-ADDME: sync rv64/arm64 hardened desktop specs, guru/portage tools & init-specific cron"
fi
}
bk-specs
echo "Patched and regenerated all RV64 & ARM64 specs successfully."
SCRIPT_EOF
chmod +x "${TARGET}"
exec "${TARGET}"
