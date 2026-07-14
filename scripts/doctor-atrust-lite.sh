#!/bin/bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage:
  doctor-atrust-lite.sh [options]

Options:
  --atrust-deb <path>       Official aTrust Linux .deb to validate.
  --atrust-url <https-url>  Official HTTPS aTrust .deb URL to validate.
  --sha256 <hex>            Expected upstream deb SHA-256.
  --host-root <dir>         Existing host-native runtime root. Default: /opt/atrust-lite-host-root.
  --supervisor-bin <path>   Prebuilt atrust-lite-supervisor binary to validate.
  --runtime-env <path>      Host runtime env file. Default: /etc/atrust-vpn/runtime.env.
  --strict                  Treat warnings as failures.

The doctor does not download or extract aTrust. It only checks whether this
machine is ready for the local image build or host-native install path.
USAGE
}

HOST_ROOT="/opt/atrust-lite-host-root"
RUNTIME_ENV_FILE="/etc/atrust-vpn/runtime.env"
ATRUST_DEB=""
ATRUST_URL=""
SHA256=""
SUPERVISOR_BIN=""
STRICT=0
failures=0
warnings=0

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --atrust-deb)
      [[ $# -ge 2 ]] || { echo "doctor: --atrust-deb requires a path" >&2; exit 2; }
      ATRUST_DEB="$2"
      shift 2
      ;;
    --atrust-url)
      [[ $# -ge 2 ]] || { echo "doctor: --atrust-url requires a URL" >&2; exit 2; }
      ATRUST_URL="$2"
      shift 2
      ;;
    --sha256)
      [[ $# -ge 2 ]] || { echo "doctor: --sha256 requires a hex digest" >&2; exit 2; }
      SHA256="$2"
      shift 2
      ;;
    --host-root)
      [[ $# -ge 2 ]] || { echo "doctor: --host-root requires a directory" >&2; exit 2; }
      HOST_ROOT="$2"
      shift 2
      ;;
    --runtime-env)
      [[ $# -ge 2 ]] || { echo "doctor: --runtime-env requires a path" >&2; exit 2; }
      RUNTIME_ENV_FILE="$2"
      shift 2
      ;;
    --supervisor-bin)
      [[ $# -ge 2 ]] || { echo "doctor: --supervisor-bin requires a path" >&2; exit 2; }
      SUPERVISOR_BIN="$2"
      shift 2
      ;;
    --strict)
      STRICT=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "doctor: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

ok() {
  printf 'ok: %s\n' "$*"
}

warn() {
  warnings=$((warnings + 1))
  printf 'warn: %s\n' "$*" >&2
}

fail() {
  failures=$((failures + 1))
  printf 'fail: %s\n' "$*" >&2
}

have_cmd() {
  command -v "$1" >/dev/null 2>&1
}

validate_sha256_arg() {
  [[ "$1" =~ ^[0-9a-fA-F]{64}$ ]] || fail "--sha256 must be a 64-character hex digest"
}

verify_deb_sha256() {
  local deb="$1"
  local actual
  if [[ -z "${SHA256}" ]]; then
    warn "no --sha256 supplied; package identity is not pinned"
    return
  fi
  if ! have_cmd sha256sum; then
    fail "sha256sum is required for --sha256"
    return
  fi
  actual="$(sha256sum "${deb}" | awk '{print $1}')"
  if [[ "${actual,,}" == "${SHA256,,}" ]]; then
    ok "aTrust deb SHA-256 matches"
  else
    fail "aTrust deb SHA-256 mismatch: expected ${SHA256}, got ${actual}"
  fi
}

require_deb_path() {
  local listing="$1"
  local path="$2"
  local label="$3"
  if grep -Fq ".${path}" <<<"${listing}" || grep -Fq " ${path}" <<<"${listing}"; then
    ok "aTrust deb contains ${label}"
  else
    fail "aTrust deb missing ${path}"
  fi
}

inspect_atrust_deb() {
  local deb="$1"
  local listing
  if have_cmd dpkg-deb; then
    if ! listing="$(dpkg-deb -c "${deb}" 2>/dev/null)"; then
      fail "aTrust deb is not a readable Debian package"
      return
    fi
    ok "aTrust deb is a readable Debian package"
    require_deb_path "${listing}" "/usr/share/sangfor/aTrust/resources/bin/aTrustAgent" "aTrustAgent"
    require_deb_path "${listing}" "/usr/share/sangfor/aTrust/resources/bin/aTrustXtunnel-64" "aTrustXtunnel-64"
    require_deb_path "${listing}" "/usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so" "libaTrustSDK.so"
    require_deb_path "${listing}" "/usr/share/sangfor/aTrust/resources/bin/plugins/aTrustCore/libaTrustCore.so" "aTrustCore plugin"
  elif have_cmd ar; then
    if ar t "${deb}" 2>/dev/null | grep -Eq '^data[.]tar[.]'; then
      ok "aTrust deb contains a data archive"
      warn "dpkg-deb is missing; doctor cannot inspect aTrust payload paths before install"
    else
      fail "aTrust deb is not a readable Debian archive"
    fi
  else
    fail "dpkg-deb or ar is required to inspect --atrust-deb"
  fi
}

glibc_max() {
  strings "$1" 2>/dev/null |
    sed -n 's/^GLIBC_//p' |
    grep -E '^[0-9]+([.][0-9]+)*$' |
    sort -V |
    tail -1 || true
}

compare_versions_le() {
  local left="$1" right="$2"
  if have_cmd dpkg; then
    dpkg --compare-versions "$left" le "$right"
  else
    [[ "$(printf '%s\n%s\n' "$left" "$right" | sort -V | tail -1)" == "$right" ]]
  fi
}

case "$(uname -s 2>/dev/null || true)" in
  Linux) ok "running on Linux" ;;
  *) fail "this runtime is intended for Linux gateways" ;;
esac

case "$(uname -m 2>/dev/null || true)" in
  x86_64|amd64) ok "architecture is x86_64" ;;
  *) fail "aTrust Linux client extraction currently expects x86_64/amd64" ;;
esac

for cmd in bash install ldd readlink sed awk grep sort strings; do
  if have_cmd "$cmd"; then
    ok "found ${cmd}"
  else
    fail "missing required command: ${cmd}"
  fi
done

if [[ -n "${SHA256}" ]]; then
  validate_sha256_arg "${SHA256}"
fi

if have_cmd systemctl && [[ -d /run/systemd/system || -d /etc/systemd/system ]]; then
  ok "systemd is available"
else
  fail "systemd is required for host-native install"
fi

if [[ -c /dev/net/tun ]]; then
  ok "/dev/net/tun is present"
else
  fail "/dev/net/tun is missing"
fi

if have_cmd iptables; then
  ok "iptables is available"
else
  fail "iptables is required for the host SOCKS gate"
fi

if [[ -n "${ATRUST_DEB}" && -n "${ATRUST_URL}" ]]; then
  fail "use only one of --atrust-deb or --atrust-url"
elif [[ -n "${ATRUST_DEB}" ]]; then
  if [[ -f "${ATRUST_DEB}" ]]; then
    ok "aTrust deb exists: ${ATRUST_DEB}"
    verify_deb_sha256 "${ATRUST_DEB}"
    inspect_atrust_deb "${ATRUST_DEB}"
  else
    fail "aTrust deb not found: ${ATRUST_DEB}"
  fi
elif [[ -n "${ATRUST_URL}" ]]; then
  case "${ATRUST_URL}" in
    https://*) ok "aTrust URL uses HTTPS" ;;
    *) fail "--atrust-url must use HTTPS" ;;
  esac
  if have_cmd curl || have_cmd wget; then
    ok "found downloader for --atrust-url"
  else
    fail "curl or wget is required for --atrust-url"
  fi
  if [[ -n "${SHA256}" ]]; then
    ok "expected SHA-256 supplied for install-time URL verification"
  else
    warn "no --sha256 supplied; URL package identity is not pinned"
  fi
else
  warn "no aTrust package input supplied; pass --atrust-deb or --atrust-url before install"
fi

if [[ -n "${SUPERVISOR_BIN}" ]]; then
  if [[ -x "${SUPERVISOR_BIN}" ]]; then
    ok "prebuilt supervisor is executable"
  else
    fail "prebuilt supervisor is not executable: ${SUPERVISOR_BIN}"
  fi
elif have_cmd rustc; then
  ok "rustc is available: $(rustc --version 2>/dev/null || true)"
else
  warn "rustc is missing; install Rust or pass --supervisor-bin"
fi

if [[ -d "${HOST_ROOT}" ]]; then
  ok "host root exists: ${HOST_ROOT}"
  root_libc=""
  for libc in \
    "${HOST_ROOT}/usr/lib/x86_64-linux-gnu/libc.so.6" \
    "${HOST_ROOT}/lib/x86_64-linux-gnu/libc.so.6"; do
    if [[ -f "${libc}" ]]; then
      root_libc="${libc}"
      break
    fi
  done
  if [[ -n "${root_libc}" ]]; then
    root_glibc="$(glibc_max "${root_libc}")"
    ok "runtime root glibc max is ${root_glibc:-unknown}"
    check_bin="${SUPERVISOR_BIN:-${HOST_ROOT}/opt/atrust-lite/atrust-lite-supervisor}"
    if [[ -x "${check_bin}" ]]; then
      bin_glibc="$(glibc_max "${check_bin}")"
      if [[ -n "${bin_glibc}" && -n "${root_glibc}" ]]; then
        if compare_versions_le "${bin_glibc}" "${root_glibc}"; then
          ok "supervisor GLIBC_${bin_glibc} fits runtime root"
        else
          fail "supervisor requires GLIBC_${bin_glibc}, runtime root provides GLIBC_${root_glibc}"
        fi
      fi
    fi
  else
    warn "runtime root exists but libc.so.6 was not found"
  fi
  runtime_loader=""
  for loader in \
    /lib64/ld-linux-x86-64.so.2 \
    /lib/x86_64-linux-gnu/ld-linux-x86-64.so.2; do
    if [[ -x "${HOST_ROOT}${loader}" ]]; then
      runtime_loader="${loader}"
      break
    fi
  done
  if [[ -z "${runtime_loader}" ]]; then
    warn "runtime dynamic loader was not found"
  elif [[ "${EUID}" -ne 0 ]]; then
    warn "cannot verify runtime ELF dependencies without root"
  else
    for runtime_elf in \
      /opt/atrust-lite/atrust-lite-supervisor \
      /usr/share/sangfor/aTrust/resources/bin/aTrustAgent \
      /usr/share/sangfor/aTrust/resources/bin/aTrustXtunnel-64 \
      /usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so \
      /usr/share/sangfor/aTrust/resources/bin/plugins/aTrustCore/libaTrustCore.so; do
      [[ -f "${HOST_ROOT}${runtime_elf}" ]] || continue
      loader_output="$(chroot "${HOST_ROOT}" "${runtime_loader}" --list "${runtime_elf}" 2>&1 || true)"
      loader_error="$(printf '%s\n' "${loader_output}" | grep -E 'not found|required by' | head -n 1 || true)"
      if [[ -n "${loader_error}" ]]; then
        fail "runtime dependency check failed for ${runtime_elf}: ${loader_error}"
      fi
      ok "runtime dependencies resolve: ${runtime_elf}"
    done
  fi
  if [[ -x "${HOST_ROOT}/usr/bin/curl" ]]; then
    warn "legacy runtime curl is present; Rust keepalive no longer requires it"
  fi
else
  warn "host root does not exist yet: ${HOST_ROOT}"
fi

if [[ -f "${RUNTIME_ENV_FILE}" ]]; then
  ok "runtime env exists: ${RUNTIME_ENV_FILE}"
  if [[ ! -r "${RUNTIME_ENV_FILE}" ]]; then
    warn "runtime env is not readable; run doctor with sudo to inspect keepalive"
  elif grep -q '^ATRUST_KEEPALIVE_URLS=' "${RUNTIME_ENV_FILE}"; then
    ok "keepalive URL is configured"
  else
    warn "keepalive is not configured in ${RUNTIME_ENV_FILE}"
  fi
else
  warn "runtime env does not exist yet: ${RUNTIME_ENV_FILE}"
fi

if systemctl is-active --quiet docker.socket 2>/dev/null; then
  warn "docker.socket is active; host-native steady state should normally keep it inactive"
fi
if systemctl is-active --quiet atrust-openclash-route-sync.timer 2>/dev/null ||
  systemctl is-active --quiet atrust-openclash-route-sync.path 2>/dev/null; then
  warn "legacy atrust-openclash-route-sync unit is active and may wake Docker"
fi

if [[ "${failures}" -gt 0 ]]; then
  printf 'doctor: %d failure(s), %d warning(s)\n' "${failures}" "${warnings}" >&2
  exit 1
fi
if [[ "${warnings}" -gt 0 && "${STRICT}" == "1" ]]; then
  printf 'doctor: 0 failure(s), %d warning(s); strict mode fails\n' "${warnings}" >&2
  exit 1
fi
printf 'doctor: 0 failure(s), %d warning(s)\n' "${warnings}"
