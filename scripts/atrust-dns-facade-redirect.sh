#!/bin/bash
set -euo pipefail

RUNTIME_ENV_FILE="${ATRUST_RUNTIME_ENV_FILE:-/etc/atrust-vpn/runtime.env}"
CHAIN="ATRUST_DNS_FACADE"

if [[ -r "${RUNTIME_ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  . "${RUNTIME_ENV_FILE}"
  set +a
fi

dns_host="${ATRUST_BOOTSTRAP_DNS_PRIMARY:-}"
dns_port="${ATRUST_DNS_FACADE_PORT:-}"
self_redirect="${ATRUST_DNS_FACADE_SELF_REDIRECT:-0}"

iptables -t nat -N "${CHAIN}" >/dev/null 2>&1 || true
while rule_number="$(
  iptables -t nat -L OUTPUT --line-numbers -n |
    awk -v chain="${CHAIN}" '$2 == chain { print $1; exit }'
)" && [[ -n "${rule_number}" ]]; do
  iptables -t nat -D OUTPUT "${rule_number}"
done
iptables -t nat -F "${CHAIN}"

case "${self_redirect,,}" in
  1|true|yes|on) ;;
  *) exit 0 ;;
esac

if [[ -z "${dns_port}" ]]; then
  exit 0
fi

awk -F. '
  NF != 4 { exit 1 }
  { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/ || $i > 255) exit 1 }
' <<<"${dns_host}" || {
  echo "atrust-dns-facade-redirect: invalid ATRUST_BOOTSTRAP_DNS_PRIMARY" >&2
  exit 1
}
[[ "${dns_port}" =~ ^[0-9]+$ ]] && ((dns_port >= 1 && dns_port <= 65535)) || {
  echo "atrust-dns-facade-redirect: invalid ATRUST_DNS_FACADE_PORT" >&2
  exit 1
}

for protocol in udp tcp; do
  iptables -t nat -A "${CHAIN}" \
    -p "${protocol}" --dport 53 \
    -j DNAT --to-destination "${dns_host}:${dns_port}"
done
iptables -t nat -I OUTPUT 1 -d "${dns_host}/32" -j "${CHAIN}"
