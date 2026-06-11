#!/bin/bash
set -euo pipefail

CONTAINER="${ATRUST_CONTAINER_NAME:-atrust-vpn}"
IMAGE="${ATRUST_IMAGE:-hagb/docker-atrust:latest}"
ROOT_DIR="${ATRUST_ROOT_DIR:-/srv/atrust-vpn/root}"
HELPER_DIR="${ATRUST_HELPER_DIR:-/srv/atrust-vpn/helper}"
RUNTIME_ENV_FILE="${ATRUST_RUNTIME_ENV_FILE:-/etc/atrust-vpn/runtime.env}"
CONTAINER_HELPER_ROOT="${ATRUST_CONTAINER_HELPER_ROOT:-/opt/atrust-lite}"

if [[ -f "${RUNTIME_ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${RUNTIME_ENV_FILE}"
  set +a
fi

ATRUST_FORCE_RECREATE="${ATRUST_FORCE_RECREATE:-0}"

mkdir -p "${ROOT_DIR}" "${HELPER_DIR}"

docker_env_args=()
if [[ -f "${RUNTIME_ENV_FILE}" ]] && grep -Eq '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=' "${RUNTIME_ENV_FILE}"; then
  docker_env_args+=(--env-file "${RUNTIME_ENV_FILE}")
fi

container_exists() {
  docker inspect "${CONTAINER}" >/dev/null 2>&1
}

container_cmd() {
  docker inspect "${CONTAINER}" --format '{{json .Config.Cmd}}' 2>/dev/null || true
}

container_running() {
  [[ "$(docker inspect "${CONTAINER}" --format '{{.State.Running}}' 2>/dev/null || true)" == "true" ]]
}

container_has_legacy_socks_port() {
  docker inspect "${CONTAINER}" --format '{{json .HostConfig.PortBindings}}' 2>/dev/null | grep -q '"1080/tcp"'
}

docker_ports=(
  -p 54680:54680
)
docker_cmd=("${CONTAINER_HELPER_ROOT}/atrust-lite-runtime.sh")

desired_cmd_json="$(printf '%s\n' "${docker_cmd[@]}" | python3 -c 'import json,sys; print(json.dumps([line.rstrip("\n") for line in sys.stdin if line.rstrip("\n")]))')"

if container_exists; then
  if [[ "${ATRUST_FORCE_RECREATE}" == "1" ]] || [[ "$(container_cmd)" != "${desired_cmd_json}" ]] || container_has_legacy_socks_port; then
    docker rm -f "${CONTAINER}" >/dev/null
  elif ! container_running; then
    docker start "${CONTAINER}" >/dev/null
  fi
fi

if ! container_exists; then
  docker run -d --name "${CONTAINER}" \
    --restart unless-stopped \
    --privileged \
    --device /dev/net/tun \
    "${docker_env_args[@]}" \
    --dns 223.5.5.5 \
    --dns 119.29.29.29 \
    --dns-search . \
    "${docker_ports[@]}" \
    -v "${ROOT_DIR}":/root \
    -v "${HELPER_DIR}":"${CONTAINER_HELPER_ROOT}":ro \
    "${IMAGE}" \
    "${docker_cmd[@]}" >/dev/null
fi

docker exec "${CONTAINER}" /bin/sh -lc 'printf "%s\n" "nameserver 223.5.5.5" "nameserver 119.29.29.29" "options ndots:1 timeout:1 attempts:1" > /etc/resolv.conf' || true

docker ps --filter "name=^/${CONTAINER}$" --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'
