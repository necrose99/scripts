#!/usr/bin/env bash
#/usr/local/bin/mk-rv64-twk-stages.sh
set -euo pipefail

OVERLAY="/usr/local/gentoo-local"
GENTOO_PROFILES="/var/db/repos/gentoo/profiles"
RELENG="/usr/src/releng"
SPEC_OUT="/var/tmp/catalyst/specs"
PORTAGE_CONF="/var/tmp/catalyst/config/portage/rv64-twk"
OVERLAY_FILES="/var/tmp/catalyst/overlay-xfce"

mkdir -p "${OVERLAY}"/{metadata,profiles} "${SPEC_OUT}" \
         "${PORTAGE_CONF}"/{package.use,env,package.env} \
         "${OVERLAY_FILES}/etc/greetd"

# 1. Seed Portage config from /usr/src/releng/
if [[ -d "${RELENG}/releases/portage/stages" ]]; then
    cp -a "${RELENG}/releases/portage/stages/." "${PORTAGE_CONF}/"
fi

# 2. Repo metadata & symlink bridge for relative '..' profile traversal
cat > "${OVERLAY}/metadata/layout.conf" <<'EOF'
masters = gentoo
thin-manifests = true
EOF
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
dev-lang/luajit fortify2.conf
dev-libs/libffi fortify2.conf
EOF
cat > "${PORTAGE_CONF}/package.env/rv64-hardened-workarounds" <<'EOF'
dev-libs/libffi fortify2.conf
EOF
cat >> "${PORTAGE_CONF}/package.use/99-twk-extras" <<'EOF'
*/* LUA_TARGETS: -* lua5-4
*/* LUA_SINGLE_TARGET: -* lua5-4
EOF
# 6. Extra USE flags for avahi, distcc, xfce4, greetd/gtkgreet, and full LLVM toolchain
cat > "${PORTAGE_CONF}/package.use/99-twk-extras" <<'EOF'
net-dns/avahi mdnsresponder-compat dbus
sys-devel/distcc gtk zeroconf
xfce-base/xfce4-meta svg upower
gui-apps/greetd -qt5
sys-devel/clang default-compiler-rt default-lld default-libcxx llvm-libunwind
EOF

# 7. Root overlay for greetd + gtkgreet launching Xfce4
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

# 8. Emit Catalyst stage3 & stage4-xfce specs (RV64 custom + ARM64 upstream desktop/hardened)
write_spec_pair() {
    local tag="$1" subarch="$2" profile="$3" init_sys="$4" seed="$5" interp="$6"

    cat > "${SPEC_OUT}/${tag}-stage3.spec" <<EOF
subarch: ${subarch}
version_stamp: ${tag}-@TIMESTAMP@
target: stage3
rel_type: 23.0-hardened
profile: ${profile}
snapshot_treeish: stable
source_subpath: ${seed}
repos: ${OVERLAY}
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
repos: ${OVERLAY}
portage_confdir: ${PORTAGE_CONF}
interpreter: ${interp}
compression_mode: zstd
stage4/root_overlay: ${OVERLAY_FILES}

stage4/use:
	avahi
	cet
	distcc
	hardened
	pie
	ssp

stage4/packages:
	virtual/service-manager
	net-dns/avahi
	sys-devel/distcc
	xfce-base/xfce4-meta
	x11-terms/xfce4-terminal
	gui-apps/greetd
	gui-apps/gtkgreet
	gui-wm/cage
	sys-boot/grub
$( [[ "${init_sys}" == "openrc" ]] && printf "\tgui-libs/display-manager-init\n" )

stage4/rcadd:
$(if [[ "${init_sys}" == "systemd" ]]; then
    printf "\tavahi-daemon|default\n\tdistccd|default\n\tgreetd|default\n"
else
    printf "\tavahi-daemon|default\n\tdistccd|default\n\tgreetd|default\n"
fi)
EOF
}

# RV64 specs
write_spec_pair "rv64-hardened-multilib-desktop-systemd"       "rv64_multilib" "gentoo-local:${RV64_BASE}/hardened-multilib-desktop-systemd"       "systemd" "23.0-hardened/stage3-rv64_multilib-seed"  "/usr/bin/qemu-riscv64"
write_spec_pair "rv64-hardened-multilib-desktop-openrc"        "rv64_multilib" "gentoo-local:${RV64_BASE}/hardened-multilib-desktop-openrc"        "openrc"  "23.0-hardened/stage3-rv64_multilib-seed"  "/usr/bin/qemu-riscv64"
write_spec_pair "rv64-hardened-multilib-desktop-llvm-systemd"  "rv64_multilib" "gentoo-local:${RV64_BASE}/hardened-multilib-desktop-llvm-systemd"  "systemd" "23.0-hardened/stage3-rv64_multilib-seed"  "/usr/bin/qemu-riscv64"
write_spec_pair "rv64-hardened-nomultilib-desktop-systemd"     "rv64_lp64d"    "gentoo-local:${RV64_BASE}/hardened-nomultilib-desktop-systemd"     "systemd" "default/stage3-rv64_lp64d-systemd-latest" "/usr/bin/qemu-riscv64"
write_spec_pair "rv64-hardened-nomultilib-desktop-openrc"      "rv64_lp64d"    "gentoo-local:${RV64_BASE}/hardened-nomultilib-desktop-openrc"      "openrc"  "default/stage3-rv64_lp64d-openrc-latest"  "/usr/bin/qemu-riscv64"
write_spec_pair "rv64-hardened-nomultilib-desktop-llvm-openrc" "rv64_lp64d"    "gentoo-local:${RV64_BASE}/hardened-nomultilib-desktop-llvm-openrc" "openrc"  "default/stage3-rv64_lp64d-openrc-latest"  "/usr/bin/qemu-riscv64"

# ARM64 upstream desktop + hardened/llvm specs
write_spec_pair "arm64-hardened-desktop-openrc"  "arm64" "gentoo:default/linux/arm64/23.0/hardened/desktop"         "openrc"  "default/stage3-arm64-hardened-openrc-latest"  "/usr/bin/qemu-aarch64"
write_spec_pair "arm64-hardened-desktop-systemd" "arm64" "gentoo:default/linux/arm64/23.0/hardened/desktop/systemd" "systemd" "default/stage3-arm64-hardened-systemd-latest" "/usr/bin/qemu-aarch64"
write_spec_pair "arm64-llvm-desktop-openrc"      "arm64" "gentoo:default/linux/arm64/23.0/llvm/desktop"             "openrc"  "default/stage3-arm64-llvm-openrc-latest"      "/usr/bin/qemu-aarch64"
write_spec_pair "arm64-llvm-desktop-systemd"     "arm64" "gentoo:default/linux/arm64/23.0/llvm/desktop/systemd"     "systemd" "default/stage3-arm64-llvm-systemd-latest" "/usr/bin/qemu-aarch64"

echo "Done: Desktop + hardened/CET + greetd/gtkgreet overlay and specs ready in ${SPEC_OUT}."

#### add means of backup of Generates specs... 
bk-specs() {
    local spec_out="${SPEC_OUT:-/var/tmp/catalyst/specs}"
    local overlay_dir="${OVERLAY:-/usr/local/gentoo-local}"
    local portage_conf="${PORTAGE_CONF:-/var/tmp/catalyst/config/portage/rv64-twk}"

    mkdir -p "${overlay_dir}/specs" "${overlay_dir}/portage-conf"
    cp -av "${spec_out}/"*.spec "${overlay_dir}/specs/"
    cp -a "${portage_conf}/." "${overlay_dir}/portage-conf/"

    if [[ ! -d "${overlay_dir}/.git" ]]; then
        git -C "${overlay_dir}" init -b main
        git -C "${overlay_dir}" config user.name "Gentoo RV64 Builder"
        git -C "${overlay_dir}" config user.email "demo@localhost.lan"
        cat > "${overlay_dir}/.gitignore" <<'EOF'
profiles/gentoo
*.tar.*
*.qcow2
EOF
    fi

    git -C "${overlay_dir}" add -A
    if ! git -C "${overlay_dir}" diff --cached --quiet; then
        git -C "${overlay_dir}" commit -m "RELENG-PLZ-ADDME: sync rv64/arm64 hardened desktop specs & profiles"
    fi
}

write_qcow2_specs() {
    local tag="$1" subarch="$2" profile="$3" interp="$4"

    cat > "${SPEC_OUT}/${tag}-diskimage-stage1.spec" <<EOF
subarch: ${subarch}
version_stamp: ${tag}-xfce-@TIMESTAMP@
target: diskimage-stage1
rel_type: 23.0-hardened
profile: ${profile}
snapshot_treeish: stable
source_subpath: 23.0-hardened/stage4-${subarch}-${tag}-xfce-@TIMESTAMP@
repos: ${OVERLAY}
portage_confdir: ${PORTAGE_CONF}
interpreter: ${interp}

diskimage/use:
	avahi
	cet
	distcc
	hardened
	pie
	ssp

diskimage/packages:
	sys-boot/grub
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
repos: ${OVERLAY}
portage_confdir: ${PORTAGE_CONF}
interpreter: ${interp}
diskimage/type: qcow2
diskimage/boot/kernel: gentoo
EOF
}

