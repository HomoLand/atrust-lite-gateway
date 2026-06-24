#!/bin/bash
set -euo pipefail

CONTAINER="${ATRUST_CONTAINER_NAME:-atrust-vpn}"
ROOT_DIR="${ATRUST_ROOT_DIR:-/srv/atrust-vpn/root}"
HELPER_DIR="${ATRUST_HELPER_DIR:-/srv/atrust-vpn/helper}"
RUNTIME_ENV_FILE="${ATRUST_RUNTIME_ENV_FILE:-/etc/atrust-vpn/runtime.env}"

if [[ -f "${RUNTIME_ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${RUNTIME_ENV_FILE}"
  set +a
fi

IMAGE="${ATRUST_IMAGE:-atrust-lite-runtime:local}"
CONTAINER_HELPER_ROOT="${ATRUST_CONTAINER_HELPER_ROOT:-/opt/atrust-lite}"
ATRUST_FORCE_RECREATE="${ATRUST_FORCE_RECREATE:-0}"

mkdir -p "${ROOT_DIR}" "${HELPER_DIR}"

docker_env_args=()
if [[ -f "${RUNTIME_ENV_FILE}" ]] && grep -Eq '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=' "${RUNTIME_ENV_FILE}"; then
  docker_env_args+=(--env-file "${RUNTIME_ENV_FILE}")
fi

for env_name in ATRUST_BOOTSTRAP_HOSTS ATRUST_STATIC_HOSTS; do
  if [[ -n "${!env_name:-}" ]]; then
    docker_env_args+=(-e "${env_name}")
  fi
done

container_exists() {
  docker inspect "${CONTAINER}" >/dev/null 2>&1
}

container_cmd() {
  docker inspect "${CONTAINER}" --format '{{json .Config.Cmd}}' 2>/dev/null || true
}

container_image() {
  docker inspect "${CONTAINER}" --format '{{.Config.Image}}' 2>/dev/null || true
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
if [[ -x "${HELPER_DIR}/atrust-lite-supervisor" ]]; then
  docker_cmd=("${CONTAINER_HELPER_ROOT}/atrust-lite-supervisor" "run")
else
  echo "atrust-lite-supervisor is required in ${HELPER_DIR}" >&2
  exit 127
fi

json_array_from_args() {
  local item escaped out="["
  for item in "$@"; do
    escaped="${item//\\/\\\\}"
    escaped="${escaped//\"/\\\"}"
    if [[ "${out}" != "[" ]]; then
      out+=","
    fi
    out+="\"${escaped}\""
  done
  out+="]"
  printf '%s' "${out}"
}

desired_cmd_json="$(json_array_from_args "${docker_cmd[@]}")"

if container_exists; then
  if [[ "${ATRUST_FORCE_RECREATE}" == "1" ]] || [[ "$(container_cmd)" != "${desired_cmd_json}" ]] || [[ "$(container_image)" != "${IMAGE}" ]] || container_has_legacy_socks_port; then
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
