#!/bin/bash
set -euo pipefail

log() {
  printf '%s %s\n' "$(date -Iseconds)" "$*" >&2
}

ATRUST_STATE_DIR="${ATRUST_STATE_DIR:-/root/.atrust-lite}"
ATRUST_HELPER_ROOT="${ATRUST_HELPER_ROOT:-/opt/atrust-lite}"
LEGACY_STATE_DIR="/root/.homoshell-atrust"

mkdir -p "${ATRUST_STATE_DIR}" /run
if [[ ! -f "${ATRUST_STATE_DIR}/helper.env" && -f "${LEGACY_STATE_DIR}/helper.env" ]]; then
  cp "${LEGACY_STATE_DIR}/helper.env" "${ATRUST_STATE_DIR}/helper.env"
fi

ATRUST_BOOTSTRAP_DNS_PRIMARY="${ATRUST_BOOTSTRAP_DNS_PRIMARY:-223.5.5.5}"
ATRUST_BOOTSTRAP_DNS_SECONDARY="${ATRUST_BOOTSTRAP_DNS_SECONDARY:-119.29.29.29}"
ATRUST_BOOTSTRAP_HOSTS="${ATRUST_BOOTSTRAP_HOSTS:-}"
ATRUST_STATIC_HOSTS="${ATRUST_STATIC_HOSTS:-}"
cat >/etc/resolv.conf <<EOF
nameserver ${ATRUST_BOOTSTRAP_DNS_PRIMARY}
nameserver ${ATRUST_BOOTSTRAP_DNS_SECONDARY}
options ndots:1 timeout:1 attempts:1
EOF

replace_hosts_block() {
  local begin="$1"
  local end="$2"
  local content="$3"
  if grep -q "${begin}" /etc/hosts; then
    awk -v begin="${begin}" -v end="${end}" '
      index($0, begin) { skip = 1; next }
      index($0, end) { skip = 0; next }
      !skip { print }
    ' /etc/hosts > /tmp/atrust-lite-hosts
    cat /tmp/atrust-lite-hosts > /etc/hosts || true
    rm -f /tmp/atrust-lite-hosts
  fi
  [[ -n "${content}" ]] || return 0
  {
    echo "${begin}"
    echo "${content}" | tr ',' '\n' | sed '/^[[:space:]]*$/d'
    echo "${end}"
  } >>/etc/hosts
}

replace_hosts_block "# atrust-lite-static-hosts begin" "# atrust-lite-static-hosts end" "${ATRUST_STATIC_HOSTS}"
replace_hosts_block "# atrust-lite-bootstrap begin" "# atrust-lite-bootstrap end" "${ATRUST_BOOTSTRAP_HOSTS}"
replace_hosts_block "# homoshell-atrust-static-hosts begin" "# homoshell-atrust-static-hosts end" ""
replace_hosts_block "# homoshell-atrust-bootstrap begin" "# homoshell-atrust-bootstrap end" ""
replace_hosts_block "# homoshell-atrust-bootstrap-begin" "# homoshell-atrust-bootstrap-end" ""

export SANGFOR_ROOT=/usr/share/sangfor
export VPN_ROOT="${SANGFOR_ROOT}/aTrust"
export VPN_RESOURCES="${VPN_ROOT}/resources"
export VPN_BIN="${VPN_RESOURCES}/bin"
export VPN_CONF="${VPN_RESOURCES}/conf"
export VPN_TUN="${VPN_TUN:-utun7}"
export LD_LIBRARY_PATH="${VPN_ROOT}:${VPN_BIN}:${LD_LIBRARY_PATH:-}"

iptables_hooks="$(/usr/local/bin/detect-iptables.sh || true)"
[[ -n "${iptables_hooks}" ]] && eval "${iptables_hooks}"

open_port() { true; }
close_port() { true; }
route_hooks="$(/usr/local/bin/detect-route.sh || true)"
[[ -n "${route_hooks}" ]] && eval "${route_hooks}"

configure_vpn_iptables() {
  iptables -t nat -C POSTROUTING -o "${VPN_TUN}" -j MASQUERADE >/dev/null 2>&1 || \
    iptables -t nat -A POSTROUTING -o "${VPN_TUN}" -j MASQUERADE || true
  open_port 4440 || true
  iptables -t nat -N SANGFOR_OUTPUT >/dev/null 2>&1 || true
  iptables -t nat -C PREROUTING -j SANGFOR_OUTPUT >/dev/null 2>&1 || \
    iptables -t nat -A PREROUTING -j SANGFOR_OUTPUT || true
  iptables -C INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT >/dev/null 2>&1 || \
    iptables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT || true
  iptables -C INPUT -i "${VPN_TUN}" -p tcp -j DROP >/dev/null 2>&1 || \
    iptables -A INPUT -i "${VPN_TUN}" -p tcp -j DROP || true
}

start_helper() {
  "${ATRUST_HELPER_ROOT}/start-helper.sh" >>"${ATRUST_STATE_DIR}/helper.log" 2>&1 &
  echo $! >/run/atrust-lite-helper.pid
}

cleanup() {
  log "stopping atrust lite runtime"
  pkill -x atrust-sdk-helper >/dev/null 2>&1 || true
  pkill -x microsocks >/dev/null 2>&1 || true
  pkill -f 'aTrustAgent --plugin plugins/aTrustCore' >/dev/null 2>&1 || true
  pkill -f 'aTrustAgent --plugin plugin-daemon' >/dev/null 2>&1 || true
  pkill -f 'aTrustXtunnel-64' >/dev/null 2>&1 || true
}
trap 'cleanup; exit 0' SIGINT SIGTERM

restart_exited_processes() {
  if [[ -f /run/atrust-lite-helper.pid ]] && ! kill -0 "$(cat /run/atrust-lite-helper.pid)" >/dev/null 2>&1; then
    log "helper exited; restarting"
    start_helper
  fi
}

for f in /tmp/* /tmp/.*; do
  [[ "${f}" == "/tmp/." || "${f}" == "/tmp/.." || "${f}" == "/tmp/.X11-unix" ]] && continue
  rm -rf -- "${f}" 2>/dev/null || true
done

ulimit -n 1048576 || true
configure_vpn_iptables
start_helper

log "atrust lite runtime started; SOCKS proxy stays closed until aTrust is connected"

while true; do
  wait -n || true
  restart_exited_processes
done
