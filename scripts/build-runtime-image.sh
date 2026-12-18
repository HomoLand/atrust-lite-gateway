#!/bin/bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage:
  build-runtime-image.sh --atrust-deb <aTrustInstaller.deb> --accept-upstream-license [options]
  build-runtime-image.sh --atrust-url <https-url> --accept-upstream-license [options]

Options:
  --flavor scratch|slim        Image recipe to use. Default: scratch.
  --tag <image:tag>            Output image tag. Default: atrust-lite-runtime:local.
  --sha256 <hex>               Expected upstream deb SHA-256.
  --supervisor-bin <path>      Use an existing atrust-lite-supervisor binary.
  --no-verify                  Skip post-build image checks.

The aTrust deb is downloaded or copied only on this local build host.
USAGE
}

fail() {
  echo "build-runtime-image: $*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "missing required command: $1"
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

FLAVOR="scratch"
TAG="atrust-lite-runtime:local"
ATRUST_DEB=""
ATRUST_URL=""
SHA256=""
ACCEPT_ARGS=()
SUPERVISOR_BIN=""
VERIFY=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --flavor)
      [[ $# -ge 2 ]] || fail "--flavor requires a value"
      FLAVOR="$2"
      shift 2
      ;;
    --tag)
      [[ $# -ge 2 ]] || fail "--tag requires a value"
      TAG="$2"
      shift 2
      ;;
    --atrust-deb)
      [[ $# -ge 2 ]] || fail "--atrust-deb requires a path"
      ATRUST_DEB="$2"
      shift 2
      ;;
    --atrust-url)
      [[ $# -ge 2 ]] || fail "--atrust-url requires a URL"
      ATRUST_URL="$2"
      shift 2
      ;;
    --sha256)
      [[ $# -ge 2 ]] || fail "--sha256 requires a hex digest"
      SHA256="$2"
      shift 2
      ;;
    --accept-upstream-license)
      ACCEPT_ARGS+=(--accept-upstream-license)
      shift
      ;;
    --supervisor-bin)
      [[ $# -ge 2 ]] || fail "--supervisor-bin requires a path"
      SUPERVISOR_BIN="$2"
      shift 2
      ;;
    --no-verify)
      VERIFY=0
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      fail "unknown argument: $1"
      ;;
  esac
done

case "${FLAVOR}" in
  scratch|slim) ;;
  *) fail "--flavor must be scratch or slim" ;;
esac

need_cmd docker
need_cmd install
need_cmd ldd
need_cmd readlink
need_cmd curl

BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "${BUILD_DIR}"' EXIT
ROOT_DIR="${BUILD_DIR}/atrust-lite-root"

init_args=(--output-root "${ROOT_DIR}")
if [[ -n "${ATRUST_DEB}" ]]; then
  init_args+=(--atrust-deb "${ATRUST_DEB}")
fi
if [[ -n "${ATRUST_URL}" ]]; then
  init_args+=(--atrust-url "${ATRUST_URL}")
fi
if [[ -n "${SHA256}" ]]; then
  init_args+=(--sha256 "${SHA256}")
fi
if [[ "${FLAVOR}" == "slim" ]]; then
  init_args+=(--skip-dependency-check)
fi
init_args+=("${ACCEPT_ARGS[@]}")

bash "${SCRIPT_DIR}/init-atrust-runtime.sh" "${init_args[@]}"

copy_dep_to_root() {
  local dep="$1"
  [[ -n "${dep}" && -e "${dep}" ]] || return 0
  case "$(basename "${dep}")" in
    libc.so.*|ld-linux*|libm.so.*|libpthread.so.*|libdl.so.*|librt.so.*|libresolv.so.*|libnss_*.so.*|libutil.so.*)
      return 0
      ;;
  esac
  install -d -m 0755 "${ROOT_DIR}$(dirname "${dep}")"
  rm -f "${ROOT_DIR}${dep}"
  cp -aL "${dep}" "${ROOT_DIR}${dep}"
  if [[ -L "${dep}" ]]; then
    local target
    target="$(readlink -f "${dep}" 2>/dev/null || true)"
    [[ -n "${target}" ]] && copy_dep_to_root "${target}"
  fi
}

copy_elf_deps_to_root() {
  local elf="$1"
  ldd "${elf}" 2>/dev/null | awk '/=> \// { print $3 } /^\// { print $1 }' | sort -u | while IFS= read -r dep; do
    copy_dep_to_root "${dep}"
  done
}

install -d -m 0755 "${ROOT_DIR}/opt/atrust-lite"
if [[ -n "${SUPERVISOR_BIN}" ]]; then
  [[ -x "${SUPERVISOR_BIN}" ]] || fail "supervisor binary is not executable: ${SUPERVISOR_BIN}"
  install -m 0755 "${SUPERVISOR_BIN}" "${ROOT_DIR}/opt/atrust-lite/atrust-lite-supervisor"
else
  need_cmd rustc
  [[ -f "${REPO_ROOT}/scripts/build-atrust-lite-supervisor.sh" ]] || fail "missing supervisor builder script: ${REPO_ROOT}/scripts/build-atrust-lite-supervisor.sh"
  [[ -f "${REPO_ROOT}/scripts/atrust-lite-supervisor.rs" ]] || fail "missing supervisor source: ${REPO_ROOT}/scripts/atrust-lite-supervisor.rs"
  [[ -d "${REPO_ROOT}/scripts/supervisor" ]] || fail "missing supervisor module directory: ${REPO_ROOT}/scripts/supervisor"
  bash "${REPO_ROOT}/scripts/build-atrust-lite-supervisor.sh" \
    --source "${REPO_ROOT}/scripts/atrust-lite-supervisor.rs" \
    --runtime-root "${ROOT_DIR}" \
    --output "${ROOT_DIR}/opt/atrust-lite/atrust-lite-supervisor"
fi
copy_elf_deps_to_root "${ROOT_DIR}/opt/atrust-lite/atrust-lite-supervisor"

cp "${REPO_ROOT}/scripts/Dockerfile.${FLAVOR}" "${BUILD_DIR}/Dockerfile"
docker build --pull=false -t "${TAG}" -f "${BUILD_DIR}/Dockerfile" "${BUILD_DIR}"

if [[ "${VERIFY}" == "1" ]]; then
  if [[ "${FLAVOR}" == "scratch" ]]; then
    docker run --rm --entrypoint /bin/sh "${TAG}" -c '
      set -eu
      test -x /opt/atrust-lite/atrust-lite-supervisor
      test -x /usr/share/sangfor/aTrust/resources/bin/aTrustAgent
      test -x /usr/share/sangfor/aTrust/resources/bin/aTrustXtunnel-64
      test -f /usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so
      test -d /usr/share/sangfor/aTrust/resources/bin/plugins/aTrustCore
      test ! -e /usr/bin/python3
      test ! -e /usr/bin/busybox
      test ! -e /usr/local/share/novnc
      test ! -e /usr/share/sangfor/aTrust/resources/app
      test ! -e /usr/share/sangfor/aTrust/resources/shell
      /usr/sbin/iptables -V >/dev/null
      /usr/sbin/sysctl -n kernel.ostype >/dev/null
    '
  else
    docker run --rm --entrypoint /bin/bash "${TAG}" -lc '
      set -euo pipefail
      test -x /opt/atrust-lite/atrust-lite-supervisor
      test -x /usr/share/sangfor/aTrust/resources/bin/aTrustAgent
      test -x /usr/share/sangfor/aTrust/resources/bin/aTrustXtunnel-64
      test -f /usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so
      test -d /usr/share/sangfor/aTrust/resources/bin/plugins/aTrustCore
      test ! -e /usr/local/share/novnc
      test ! -e /usr/share/sangfor/aTrust/resources/app
      test ! -e /usr/share/sangfor/aTrust/resources/shell
      ldd /opt/atrust-lite/atrust-lite-supervisor >/tmp/atrust-lite-ldd
      ldd /usr/share/sangfor/aTrust/resources/bin/aTrustAgent >>/tmp/atrust-lite-ldd
      ldd /usr/share/sangfor/aTrust/resources/bin/aTrustXtunnel-64 >>/tmp/atrust-lite-ldd
      ldd /usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so >>/tmp/atrust-lite-ldd
      ldd /usr/share/sangfor/aTrust/resources/bin/plugins/aTrustCore/libaTrustCore.so >>/tmp/atrust-lite-ldd
      ! grep -q "not found" /tmp/atrust-lite-ldd
    '
  fi
fi

docker image ls "${TAG}" --format 'table {{.Repository}}\t{{.Tag}}\t{{.Size}}'
