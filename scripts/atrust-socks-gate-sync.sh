#!/bin/bash
set -euo pipefail

GATE_ENV_FILE="${ATRUST_SOCKS_GATE_ENV_FILE:-/etc/atrust-vpn/gate.env}"
if [[ -f "${GATE_ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${GATE_ENV_FILE}"
  set +a
fi

STATE_FILE="${ATRUST_SOCKS_GATE_STATE_FILE:-/srv/atrust-vpn/root/.atrust-lite/socks-gate.state}"
PORT="${ATRUST_SOCKS_GATE_PORT:-1080}"
MODE="${ATRUST_SOCKS_GATE_MODE:-docker}"
CONTAINER="${ATRUST_CONTAINER_NAME:-atrust-vpn}"
INPUT_CHAIN="${ATRUST_SOCKS_GATE_INPUT_CHAIN:-INPUT}"
DOCKER_USER_CHAIN="${ATRUST_SOCKS_GATE_DOCKER_USER_CHAIN:-DOCKER-USER}"
NAT_CHAIN="${ATRUST_SOCKS_GATE_NAT_CHAIN:-ATRUST-SOCKS-GATE}"
FILTER_CHAIN="${ATRUST_SOCKS_GATE_FILTER_CHAIN:-ATRUST-SOCKS-GATE-FWD}"

state="closed"
if [[ -f "${STATE_FILE}" ]]; then
  state="$(tr -d '\r\n\t ' < "${STATE_FILE}" | tr '[:upper:]' '[:lower:]')"
fi
case "${state}" in
  open|connected) state="open" ;;
  *) state="closed" ;;
esac

container_ip() {
  docker inspect "${CONTAINER}" --format '{{range $name, $net := .NetworkSettings.Networks}}{{if $net.IPAddress}}{{$net.IPAddress}}{{end}}{{end}}' 2>/dev/null || true
}

input_reject_present() {
  iptables -C "${INPUT_CHAIN}" ! -i lo -p tcp -m tcp --dport "${PORT}" -j REJECT --reject-with tcp-reset >/dev/null 2>&1
}

legacy_input_reject_present() {
  iptables -C "${INPUT_CHAIN}" -p tcp -m tcp --dport "${PORT}" -j REJECT --reject-with tcp-reset >/dev/null 2>&1
}

remove_input_reject() {
  while input_reject_present; do
    iptables -D "${INPUT_CHAIN}" ! -i lo -p tcp -m tcp --dport "${PORT}" -j REJECT --reject-with tcp-reset >/dev/null 2>&1 || break
  done
  while legacy_input_reject_present; do
    iptables -D "${INPUT_CHAIN}" -p tcp -m tcp --dport "${PORT}" -j REJECT --reject-with tcp-reset >/dev/null 2>&1 || break
  done
}

ensure_input_reject() {
  while legacy_input_reject_present; do
    iptables -D "${INPUT_CHAIN}" -p tcp -m tcp --dport "${PORT}" -j REJECT --reject-with tcp-reset >/dev/null 2>&1 || break
  done
  if ! input_reject_present; then
    iptables -I "${INPUT_CHAIN}" 1 ! -i lo -p tcp -m tcp --dport "${PORT}" -j REJECT --reject-with tcp-reset
  fi
}

legacy_forward_reject_present() {
  iptables -C "${DOCKER_USER_CHAIN}" -p tcp -m tcp --dport "${PORT}" -j REJECT --reject-with tcp-reset >/dev/null 2>&1
}

remove_legacy_forward_reject() {
  while legacy_forward_reject_present; do
    iptables -D "${DOCKER_USER_CHAIN}" -p tcp -m tcp --dport "${PORT}" -j REJECT --reject-with tcp-reset >/dev/null 2>&1 || break
  done
}

nat_prerouting_jump_present() {
  iptables -t nat -C PREROUTING -p tcp -m tcp --dport "${PORT}" -m addrtype --dst-type LOCAL -j "${NAT_CHAIN}" >/dev/null 2>&1
}

nat_output_jump_present() {
  iptables -t nat -C OUTPUT -p tcp -m tcp --dport "${PORT}" ! -d 127.0.0.0/8 -m addrtype --dst-type LOCAL -j "${NAT_CHAIN}" >/dev/null 2>&1
}

filter_jump_present() {
  iptables -C "${DOCKER_USER_CHAIN}" -p tcp -m tcp --dport "${PORT}" -j "${FILTER_CHAIN}" >/dev/null 2>&1
}

ensure_chains() {
  iptables -N "${DOCKER_USER_CHAIN}" >/dev/null 2>&1 || true
  iptables -N "${FILTER_CHAIN}" >/dev/null 2>&1 || true
  iptables -t nat -N "${NAT_CHAIN}" >/dev/null 2>&1 || true
  remove_legacy_forward_reject
  if ! nat_prerouting_jump_present; then
    iptables -t nat -I PREROUTING 1 -p tcp -m tcp --dport "${PORT}" -m addrtype --dst-type LOCAL -j "${NAT_CHAIN}"
  fi
  if ! nat_output_jump_present; then
    iptables -t nat -I OUTPUT 1 -p tcp -m tcp --dport "${PORT}" ! -d 127.0.0.0/8 -m addrtype --dst-type LOCAL -j "${NAT_CHAIN}"
  fi
  if ! filter_jump_present; then
    iptables -I "${DOCKER_USER_CHAIN}" 1 -p tcp -m tcp --dport "${PORT}" -j "${FILTER_CHAIN}"
  fi
}

nat_target_present() {
  local target_ip="$1"
  [[ -n "${target_ip}" ]] &&
    iptables -t nat -C "${NAT_CHAIN}" -p tcp -m tcp --dport "${PORT}" -j DNAT --to-destination "${target_ip}:${PORT}" >/dev/null 2>&1
}

forward_accept_present() {
  local target_ip="$1"
  [[ -n "${target_ip}" ]] &&
    iptables -C "${FILTER_CHAIN}" -d "${target_ip}/32" -p tcp -m tcp --dport "${PORT}" -j ACCEPT >/dev/null 2>&1
}

forward_reject_present() {
  iptables -C "${FILTER_CHAIN}" -p tcp -m tcp --dport "${PORT}" -j REJECT --reject-with tcp-reset >/dev/null 2>&1
}

status() {
  local target_ip input_rule nat_rule forward_rule jump_rule rule
  target_ip=""
  input_rule="absent"
  nat_rule="absent"
  forward_rule="absent"
  jump_rule="absent"
  rule="absent"

  input_reject_present && input_rule="present"
  if [[ "${MODE}" != "host" ]]; then
    target_ip="$(container_ip)"
    nat_target_present "${target_ip}" && nat_rule="present"
    if forward_accept_present "${target_ip}"; then
      forward_rule="present"
    elif forward_reject_present; then
      forward_rule="reject"
    fi
    filter_jump_present && jump_rule="present"
  fi
  [[ "${input_rule}" == "present" ]] && rule="present"

  echo "mode=${MODE} state=${state} rule=${rule} input=${input_rule} nat=${nat_rule} forward=${forward_rule} jump=${jump_rule} port=${PORT} target=${target_ip:-none}"
}

if [[ "${MODE}" == "host" ]]; then
  iptables -t nat -F "${NAT_CHAIN}" >/dev/null 2>&1 || true
  iptables -F "${FILTER_CHAIN}" >/dev/null 2>&1 || true

  if [[ "${1:-apply}" == "status" ]]; then
    status
    exit 0
  fi

  if [[ "${state}" == "open" ]]; then
    remove_input_reject
  else
    ensure_input_reject
  fi

  bash "${BASH_SOURCE[0]}" status
  exit 0
fi

ensure_chains

if [[ "${1:-apply}" == "status" ]]; then
  status
  exit 0
fi

iptables -t nat -F "${NAT_CHAIN}"
iptables -F "${FILTER_CHAIN}"

if [[ "${state}" == "open" ]]; then
  target_ip="$(container_ip)"
  if [[ -z "${target_ip}" ]]; then
    echo "mode=${MODE} state=open rule=partial input=unknown nat=absent forward=absent jump=present port=${PORT} target=none"
    exit 1
  fi
  remove_input_reject
  iptables -t nat -A "${NAT_CHAIN}" -p tcp -m tcp --dport "${PORT}" -j DNAT --to-destination "${target_ip}:${PORT}"
  iptables -A "${FILTER_CHAIN}" -d "${target_ip}/32" -p tcp -m tcp --dport "${PORT}" -j ACCEPT
else
  ensure_input_reject
  iptables -A "${FILTER_CHAIN}" -p tcp -m tcp --dport "${PORT}" -j REJECT --reject-with tcp-reset
fi

bash "${BASH_SOURCE[0]}" status
