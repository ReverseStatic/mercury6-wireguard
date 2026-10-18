#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="${ROOT}/build"
DIST="${BUILD}/dist"
CROSS_COMPILE="${CROSS_COMPILE:-${ROOT}/toolchain/bin/arm-linux-gnueabihf-}"

KERNEL_VERSION=4.9.227
KERNEL_SHA256=38c485b411a14e825f8a66a5c2e64f1480397325a5f692b4929f68d228070c5f
VERMAGIC="vermagic=${KERNEL_VERSION} SMP preempt mod_unload ARMv7 thumb2 p2v8"
COMPAT_VERSION=1.0.20220627
COMPAT_SHA256=19b181e5c7d2260c23ecad4ad324425fd8e88200d97a885a2c7d4bd26cd61461
TOOLS_VERSION=1.0.20250521
TOOLS_SHA256=61f520e7c1664ae9301fa36a2b8e90cf4680887a71f456c290d5d8b879f1e2e6
BUSYBOX_VERSION=1.36.1
BUSYBOX_SHA256=b8cc24c9574d809e7279c3be349795c5d5ceb6fdf19ca709f80cde50e47de314

KERNEL_SOURCE="${BUILD}/linux-${KERNEL_VERSION}"
KERNEL_OUTPUT="${BUILD}/kernel-out"
# Keeps the build directory out of __FILE__ strings in the modules.
PATH_MAP="-fmacro-prefix-map=${BUILD}/="

usage() {
  cat <<'EOF'
Usage: ./scripts/build.sh

Builds everything the device needs into build/dist/:

  wireguard.ko   WireGuard (wireguard-linux-compat) for the vendor 4.9.227 kernel
  tun.ko         TUN/TAP driver, optional, for userspace VPNs
  wg             wireguard-tools wg
  busybox        static BusyBox with only `ip`; the vendor 1.20.2 cannot
                 create WireGuard links
  libconfine.so  LD_PRELOAD shim that binds vendor listeners to loopback

Set CROSS_COMPILE to the toolchain prefix (default: toolchain/bin/arm-linux-gnueabihf-).
EOF
}

fetch() {
  local name="$1" url="$2" sha256="$3"
  if [[ ! -f "${BUILD}/${name}" ]]; then
    curl --fail --location --proto '=https' --output "${BUILD}/${name}.part" "${url}"
    mv "${BUILD}/${name}.part" "${BUILD}/${name}"
  fi
  echo "${sha256}  ${BUILD}/${name}" | sha256sum --check --quiet
}

build_kernel() {
  rm -rf "${KERNEL_SOURCE}" "${KERNEL_OUTPUT}"
  tar -xJf "${BUILD}/linux-${KERNEL_VERSION}.tar.xz" -C "${BUILD}"
  patch -d "${KERNEL_SOURCE}" -p1 --forward --quiet <"${ROOT}/kernel/vendor-memset.patch"
  cp "${ROOT}/kernel/mercury6_defconfig" "${KERNEL_SOURCE}/arch/arm/configs/mercury6_defconfig"

  local make_args=(-C "${KERNEL_SOURCE}" O="${KERNEL_OUTPUT}" ARCH=arm CROSS_COMPILE="${CROSS_COMPILE}"
    KCFLAGS="${PATH_MAP}")
  make -s "${make_args[@]}" mercury6_defconfig
  grep -qx 'CONFIG_TUN=m' "${KERNEL_OUTPUT}/.config"
  # vmlinux is built so modpost resolves every symbol against this exact configuration.
  nice make -s "${make_args[@]}" -j"$(nproc)" vmlinux modules

  check_module "${KERNEL_OUTPUT}/drivers/net/tun.ko"
  "${CROSS_COMPILE}strip" --strip-debug -o "${DIST}/tun.ko" "${KERNEL_OUTPUT}/drivers/net/tun.ko"
}

build_wireguard() {
  local compat="wireguard-linux-compat-${COMPAT_VERSION}"
  local module_source="${BUILD}/${compat}/src"
  rm -rf "${BUILD:?}/${compat}"
  tar -xJf "${BUILD}/${compat}.tar.xz" -C "${BUILD}"

  # The vendor kernel was built without udp_tunnel and dst_cache. Compile the
  # 4.9.227 udp_tunnel and the compat dst_cache into the module without
  # re-exporting them.
  mkdir -p "${module_source}/vendor"
  sed -e '/^EXPORT_SYMBOL/d' -e '/^MODULE_LICENSE/d' \
    "${KERNEL_SOURCE}/net/ipv4/udp_tunnel.c" >"${module_source}/vendor/udp_tunnel.c"
  sed -i '/^EXPORT_SYMBOL/d' "${module_source}/compat/dst_cache/dst_cache.c"
  printf '%s\n' 'wireguard-y += vendor/udp_tunnel.o compat/dst_cache/dst_cache.o' >>"${module_source}/Kbuild"

  nice make -s -C "${KERNEL_SOURCE}" O="${KERNEL_OUTPUT}" ARCH=arm CROSS_COMPILE="${CROSS_COMPILE}" \
    KCFLAGS="${PATH_MAP}" M="${module_source}" WIREGUARD_VERSION="${COMPAT_VERSION}" modules
  check_module "${module_source}/wireguard.ko"
  "${CROSS_COMPILE}strip" --strip-debug -o "${DIST}/wireguard.ko" "${module_source}/wireguard.ko"
}

check_module() {
  local module="$1" missing
  "${CROSS_COMPILE}strings" "${module}" | sed 's/ *$//' | grep -cxF "${VERMAGIC}" >/dev/null || {
    echo "error: ${module} vermagic does not match the vendor 4.9.227 kernel" >&2
    exit 1
  }
  missing="$("${CROSS_COMPILE}nm" -u "${module}" | awk '{ print $2 }' | LC_ALL=C sort -u |
    LC_ALL=C comm -23 - "${ROOT}/kernel/vendor-exports.txt")"
  if [[ -n "${missing}" ]]; then
    echo "error: ${module} needs symbols the vendor kernel does not export:" >&2
    echo "${missing}" >&2
    exit 1
  fi
}

build_wg() {
  local tools="wireguard-tools-${TOOLS_VERSION}"
  rm -rf "${BUILD:?}/${tools}"
  tar -xJf "${BUILD}/${tools}.tar.xz" -C "${BUILD}"
  nice make -s -C "${BUILD}/${tools}/src" CC="${CROSS_COMPILE}gcc" wg
  "${CROSS_COMPILE}strip" -o "${DIST}/wg" "${BUILD}/${tools}/src/wg"
}

build_busybox() {
  local busybox="busybox-${BUSYBOX_VERSION}"
  rm -rf "${BUILD:?}/${busybox}"
  tar -xjf "${BUILD}/${busybox}.tar.bz2" -C "${BUILD}"
  make -s -C "${BUILD}/${busybox}" allnoconfig >/dev/null
  local option
  for option in STATIC IP FEATURE_IP_ADDRESS FEATURE_IP_LINK FEATURE_IP_ROUTE; do
    sed -i "s/^# CONFIG_${option} is not set$/CONFIG_${option}=y/" "${BUILD}/${busybox}/.config"
  done
  { yes '' || true; } | make -s -C "${BUILD}/${busybox}" oldconfig >/dev/null
  grep -qx 'CONFIG_FEATURE_IP_LINK=y' "${BUILD}/${busybox}/.config"
  nice make -s -C "${BUILD}/${busybox}" CROSS_COMPILE="${CROSS_COMPILE}" -j"$(nproc)" >/dev/null
  cp "${BUILD}/${busybox}/busybox" "${DIST}/busybox"
}

build_confine() {
  "${CROSS_COMPILE}gcc" \
    -std=c11 -O2 -shared -fPIC -fvisibility=hidden -fstack-protector-strong -D_FORTIFY_SOURCE=2 \
    -Wall -Wextra -Wconversion -Werror -Wl,-z,relro,-z,now -Wl,--no-undefined \
    -o "${DIST}/libconfine.so" "${ROOT}/confine/confine.c" -ldl
  "${CROSS_COMPILE}strip" "${DIST}/libconfine.so"
}

main() {
  [[ $# -eq 0 ]] || { usage; [[ "$1" == -h || "$1" == --help ]] && exit 0; exit 2; }
  [[ -x "${CROSS_COMPILE}gcc" ]] || { echo "error: compiler not found at ${CROSS_COMPILE}gcc" >&2; exit 1; }
  mkdir -p "${BUILD}" "${DIST}"

  fetch "linux-${KERNEL_VERSION}.tar.xz" \
    "https://cdn.kernel.org/pub/linux/kernel/v4.x/linux-${KERNEL_VERSION}.tar.xz" "${KERNEL_SHA256}"
  fetch "wireguard-linux-compat-${COMPAT_VERSION}.tar.xz" \
    "https://git.zx2c4.com/wireguard-linux-compat/snapshot/wireguard-linux-compat-${COMPAT_VERSION}.tar.xz" \
    "${COMPAT_SHA256}"
  fetch "wireguard-tools-${TOOLS_VERSION}.tar.xz" \
    "https://git.zx2c4.com/wireguard-tools/snapshot/wireguard-tools-${TOOLS_VERSION}.tar.xz" "${TOOLS_SHA256}"
  fetch "busybox-${BUSYBOX_VERSION}.tar.bz2" \
    "https://busybox.net/downloads/busybox-${BUSYBOX_VERSION}.tar.bz2" "${BUSYBOX_SHA256}"

  build_kernel
  build_wireguard
  build_wg
  build_busybox
  build_confine
  (cd "${DIST}" && sha256sum wireguard.ko tun.ko wg busybox libconfine.so | tee SHA256SUMS)
  echo "build passed: ${DIST}"
}

main "$@"
