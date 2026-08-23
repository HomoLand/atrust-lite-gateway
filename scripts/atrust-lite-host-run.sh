#!/bin/bash
set -euo pipefail

ROOT="${ATRUST_HOST_ROOT:-/opt/atrust-lite-host-root}"
STATE_ROOT="${ATRUST_HOST_STATE_ROOT:-/srv/atrust-vpn/root}"
RUNTIME_ENV_FILE="${ATRUST_RUNTIME_ENV_FILE:-/etc/atrust-vpn/runtime.env}"

mount_once() {
  local src="$1"
  local dst="$2"
  local type="${3:-bind}"
  mkdir -p "${dst}"
  if mountpoint -q "${dst}"; then
    return 0
  fi
  case "${type}" in
    proc)
      mount -t proc proc "${dst}"
      ;;
    rbind)
      mount --rbind "${src}" "${dst}"
      mount --make-rslave "${dst}" >/dev/null 2>&1 || true
      ;;
    bind)
      mount --bind "${src}" "${dst}"
      ;;
    *)
      echo "unknown mount type: ${type}" >&2
      exit 2
      ;;
  esac
}

mount_all() {
  test -x "${ROOT}/opt/atrust-lite/atrust-lite-supervisor"
  mkdir -p "${STATE_ROOT}"
  mount_once /dev "${ROOT}/dev" rbind
  mount_once proc "${ROOT}/proc" proc
  mount_once /sys "${ROOT}/sys" rbind
  mount_once "${STATE_ROOT}" "${ROOT}/root" bind
}

umount_all() {
  for dst in "${ROOT}/root" "${ROOT}/proc" "${ROOT}/sys" "${ROOT}/dev"; do
    if mountpoint -q "${dst}"; then
      umount -R "${dst}" >/dev/null 2>&1 || true
    fi
  done
}

cmd="${1:-run}"
if [[ "${cmd}" == "umount" ]]; then
  umount_all
  exit 0
fi

if [[ -f "${RUNTIME_ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${RUNTIME_ENV_FILE}"
  set +a
fi

mount_all

PATH_VALUE="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
LD_LIBRARY_PATH_VALUE="/usr/share/sangfor/aTrust:/usr/share/sangfor/aTrust/resources/bin:/usr/share/sangfor/aTrust/resources/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"

env_args=(
  "PATH=${PATH_VALUE}"
  "HOME=/root"
  "USER=root"
  "LOGNAME=root"
  "LD_LIBRARY_PATH=${LD_LIBRARY_PATH_VALUE}"
  "SANGFOR_ROOT=/usr/share/sangfor"
  "VPN_ROOT=/usr/share/sangfor/aTrust"
  "VPN_RESOURCES=/usr/share/sangfor/aTrust/resources"
  "VPN_BIN=/usr/share/sangfor/aTrust/resources/bin"
  "VPN_CONF=/usr/share/sangfor/aTrust/resources/conf"
  "ATRUST_STATE_DIR=${ATRUST_STATE_DIR:-/root/.atrust-lite}"
)

for name in \
  ATRUST_BOOTSTRAP_DNS_PRIMARY \
  ATRUST_BOOTSTRAP_DNS_SECONDARY \
  ATRUST_BOOTSTRAP_HOSTS \
  ATRUST_STATIC_HOSTS \
  ATRUST_HELPER_BIND \
  ATRUST_HELPER_PORT \
  ATRUST_SOCKS_BIND \
  ATRUST_SOCKS_PORT \
  ATRUST_SOCKS_GATE_STATE_FILE \
  ATRUST_SOCKS_MAX_CLIENTS \
  ATRUST_SOCKS_HANDSHAKE_TIMEOUT_SECONDS \
  ATRUST_SOCKS_IO_TIMEOUT_SECONDS \
  ATRUST_SOCKS_FALLBACK_DNS \
  ATRUST_SOCKS_FALLBACK_TLS_NAME \
  ATRUST_SOCKS_FALLBACK_DOMAINS \
  ATRUST_PENDING_SMS_TTL_SECONDS \
  ATRUST_WATCHDOG_INTERVAL_SECONDS \
  ATRUST_SOCKS_CONNECT_TIMEOUT_SECONDS \
  ATRUST_HEALTH_FAILURE_THRESHOLD \
  ATRUST_HEALTH_PROBE_TIMEOUT_SECONDS \
  ATRUST_HEALTH_DNS_PROBE_HOST \
  ATRUST_HEALTH_DNS_QUERY_BIN \
  ATRUST_HEALTH_DNS_UPSTREAM_HOST \
  ATRUST_HEALTH_DNS_UPSTREAM_PORT \
  ATRUST_HEALTH_SOCKS_PROBE_HOST \
  ATRUST_HEALTH_SOCKS_PROBE_PORT \
  ATRUST_HEALTH_SOCKS_PROXY_HOST \
  ATRUST_KEEPALIVE_URLS \
  ATRUST_KEEPALIVE_INTERVAL_SECONDS \
  ATRUST_KEEPALIVE_TIMEOUT_SECONDS \
  ATRUST_ENABLE_SOCKS_PROXY \
  ATRUST_ON_DEMAND_CORE \
  ATRUST_ON_DEMAND_XTUNNEL \
  ATRUST_STOP_CORE_ON_DISCONNECT \
  ATRUST_STOP_XTUNNEL_ON_DISCONNECT \
  VPN_TUN; do
  if [[ -n "${!name:-}" ]]; then
    env_args+=("${name}=${!name}")
  fi
done

exec chroot "${ROOT}" /usr/bin/env "${env_args[@]}" /opt/atrust-lite/atrust-lite-supervisor "$@"
