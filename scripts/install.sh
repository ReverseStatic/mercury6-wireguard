#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# A local build takes precedence over the committed binaries.
DIST="${ROOT}/build/dist"
[[ -f "${DIST}/wireguard.ko" ]] || DIST="${ROOT}/prebuilt"
HOST=""
ADDRESS=""
PEER_PUBLIC_KEY=""
PEER_ENDPOINT=""
PEER_ALLOWED_IPS=""
LISTEN_PORT=51820
KEEPALIVE=25
SSH_COMMAND=""
CONFINE_LAUNCHER=""
CONFINE_EXECUTABLES=""
MODE=install

usage() {
  cat <<'EOF'
Usage:
  ./scripts/install.sh --host root@DEVICE --address 10.99.0.2/24 \
      --peer-public-key KEY --peer-endpoint 192.168.1.10:51820 \
      --peer-allowed-ips 10.99.0.1/32 [options]
  ./scripts/install.sh --host root@DEVICE uninstall

Installs build/dist/ (or prebuilt/ when there is no local build) into
/config/wireguard on the device, generates the
device key on the device, writes /config/wireguard/wg0.conf, hooks boot into
/etc/init.d/rcS and starts the tunnel. Prints the device public key.

Options:
  --listen-port PORT     UDP port on the device (default 51820)
  --keepalive SECONDS    PersistentKeepalive (default 25)
  --ssh-command CMD      SSH daemon command without -p, for example
                         "/usr/sbin/dropbear -R -s -g". From the next boot SSH
                         listens only on the tunnel address, and on all
                         interfaces while 5 minutes pass without a handshake.
  --confine-launcher FILE
                         Script that starts the vendor application; the shim is
                         exported at its top from the next boot.
  --confine-executables LIST
                         Colon-separated absolute paths of the executables whose
                         0.0.0.0 listeners move to 127.0.0.1.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) HOST="$2"; shift 2 ;;
    --address) ADDRESS="$2"; shift 2 ;;
    --peer-public-key) PEER_PUBLIC_KEY="$2"; shift 2 ;;
    --peer-endpoint) PEER_ENDPOINT="$2"; shift 2 ;;
    --peer-allowed-ips) PEER_ALLOWED_IPS="$2"; shift 2 ;;
    --listen-port) LISTEN_PORT="$2"; shift 2 ;;
    --keepalive) KEEPALIVE="$2"; shift 2 ;;
    --ssh-command) SSH_COMMAND="$2"; shift 2 ;;
    --confine-launcher) CONFINE_LAUNCHER="$2"; shift 2 ;;
    --confine-executables) CONFINE_EXECUTABLES="$2"; shift 2 ;;
    uninstall) MODE=uninstall; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

fail() { echo "error: $*" >&2; exit 1; }

[[ -n "${HOST}" ]] || fail "--host is required"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10 "${HOST}")

uninstall() {
  "${SSH[@]}" 'set -e
    [ -x /config/wireguard/mercury6-wireguard ] && /config/wireguard/mercury6-wireguard unhook
    rmmod wireguard 2>/dev/null || true
    rm -rf /config/wireguard
    sync
    echo "mercury6-wireguard removed; vendor listeners return to all interfaces after reboot"'
}

install() {
  [[ "${ADDRESS}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || fail "--address must be an IPv4 CIDR"
  [[ "${PEER_PUBLIC_KEY}" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$ ]] || fail "--peer-public-key is not a WireGuard key"
  [[ "${PEER_ENDPOINT}" =~ ^[A-Za-z0-9.-]+:[0-9]{1,5}$ ]] || fail "--peer-endpoint must be HOST:PORT"
  [[ "${PEER_ALLOWED_IPS}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}(,([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2})*$ ]] ||
    fail "--peer-allowed-ips must be comma-separated IPv4 CIDRs"
  [[ "${LISTEN_PORT}" =~ ^[0-9]{1,5}$ && "${KEEPALIVE}" =~ ^[0-9]{1,5}$ ]] || fail "invalid port or keepalive"
  [[ "${SSH_COMMAND}" != *"'"* ]] || fail "--ssh-command must not contain single quotes"
  [[ -z "${CONFINE_LAUNCHER}" && -z "${CONFINE_EXECUTABLES}" ]] ||
    [[ "${CONFINE_LAUNCHER}" =~ ^/[A-Za-z0-9_./-]+$ && "${CONFINE_EXECUTABLES}" =~ ^/[A-Za-z0-9_./:-]+$ ]] ||
    fail "--confine-launcher and --confine-executables go together and need absolute paths"
  (cd "${DIST}" && sha256sum --check --quiet SHA256SUMS) || fail "checksum mismatch in ${DIST}"
  local file
  for file in wireguard.ko wg busybox libconfine.so mercury6-wireguard; do
    [[ "${file}" == mercury6-wireguard || -f "${DIST}/${file}" ]] || fail "missing ${DIST}/${file}"
  done

  "${SSH[@]}" 'set -e
    [ "$(uname -r)" = 4.9.227 ] && [ "$(uname -m)" = armv7l ] || { echo "error: not the vendor 4.9.227 kernel" >&2; exit 1; }
    mkdir -p /config/wireguard/backup && chmod 700 /config/wireguard'
  for file in wireguard.ko wg busybox libconfine.so; do
    "${SSH[@]}" "cat >/config/wireguard/${file}.new" <"${DIST}/${file}"
  done
  "${SSH[@]}" "cat >/config/wireguard/mercury6-wireguard.new" <"${ROOT}/device/mercury6-wireguard"

  local sums
  sums="$(cd "${DIST}" && sha256sum wireguard.ko wg busybox libconfine.so &&
    sha256sum "${ROOT}/device/mercury6-wireguard" | awk '{ print $1 "  mercury6-wireguard" }')"

  "${SSH[@]}" 'sh -s' <<REMOTE
set -eu
cd /config/wireguard
for file in wireguard.ko wg busybox libconfine.so mercury6-wireguard; do
  mv -f "\${file}.new" "\${file}"
done
cat >SHA256SUMS <<'SUMS'
${sums}
SUMS
sha256sum -c SHA256SUMS >/dev/null
chmod 755 wg busybox mercury6-wireguard
chmod 644 wireguard.ko libconfine.so
ln -sf busybox ip

umask 077
[ -s private.key ] || ./wg genkey >private.key
{
  echo "[Interface]"
  echo "PrivateKey = \$(cat private.key)"
  echo "ListenPort = ${LISTEN_PORT}"
  echo "Address = ${ADDRESS}"
  echo
  echo "[Peer]"
  echo "PublicKey = ${PEER_PUBLIC_KEY}"
  echo "Endpoint = ${PEER_ENDPOINT}"
  echo "AllowedIPs = ${PEER_ALLOWED_IPS}"
  echo "PersistentKeepalive = ${KEEPALIVE}"
} >wg0.conf
# Remove confinement configured by previous settings before replacing them.
./mercury6-wireguard unconfine
{
  echo "INTERFACE=wg0"
  echo "SSH_COMMAND='${SSH_COMMAND}'"
  echo "RECOVERY_SECONDS=300"
  echo "CONFINE_LAUNCHER='${CONFINE_LAUNCHER}'"
  echo "CONFINE_EXECUTABLES='${CONFINE_EXECUTABLES}'"
} >settings

./mercury6-wireguard hook
[ -z "${CONFINE_LAUNCHER}" ] || ./mercury6-wireguard confine
if ./ip link show wg0 >/dev/null 2>&1; then
  echo "updated; the running tunnel was left up, reboot to apply"
else
  ./mercury6-wireguard start
fi
echo "device public key: \$(./wg pubkey <private.key)"
REMOTE
  echo "Installed. Add the device as a peer on ${PEER_ENDPOINT%:*} with Endpoint set to the"
  echo "device's reserved LAN address and port ${LISTEN_PORT}, check the handshake,"
  echo "then reboot the device to apply SSH, listener and module changes."
}

case "${MODE}" in
  install) install ;;
  uninstall) uninstall ;;
esac
