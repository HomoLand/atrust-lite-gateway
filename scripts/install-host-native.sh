#!/bin/bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage:
  sudo install-host-native.sh --atrust-deb <aTrustInstaller.deb> --accept-upstream-license [options]
  sudo install-host-native.sh --atrust-url <https-url> --accept-upstream-license [options]

Options:
  --host-root <dir>            Chroot runtime root. Default: /opt/atrust-lite-host-root.
  --state-root <dir>           Persistent state root bind-mounted to /root. Default: /srv/atrust-vpn/root.
  --sha256 <hex>               Expected upstream deb SHA-256.
  --supervisor-bin <path>      Use an existing atrust-lite-supervisor binary.
  --runtime-env <path>         Host runtime env file. Default: /etc/atrust-vpn/runtime.env.
  --skip-runtime-deps          Do not install common distro shared libraries.
  --no-start                   Install units but do not start them.

This installs only open aTrust Lite glue plus locally extracted licensed aTrust
files. The repository does not distribute the extracted runtime.
USAGE
}

fail() {
  echo "install-host-native: $*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "missing required command: $1"
}

[[ "${EUID}" -eq 0 ]] || fail "run as root, for example with sudo"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

HOST_ROOT="/opt/atrust-lite-host-root"
STATE_ROOT="/srv/atrust-vpn/root"
RUNTIME_ENV_FILE="/etc/atrust-vpn/runtime.env"
ATRUST_DEB=""
ATRUST_URL=""
SHA256=""
ACCEPT_ARGS=()
SUPERVISOR_BIN=""
INSTALL_RUNTIME_DEPS=1
START_UNITS=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host-root)
      [[ $# -ge 2 ]] || fail "--host-root requires a directory"
      HOST_ROOT="$2"
      shift 2
      ;;
    --state-root)
      [[ $# -ge 2 ]] || fail "--state-root requires a directory"
      STATE_ROOT="$2"
      shift 2
      ;;
    --runtime-env)
      [[ $# -ge 2 ]] || fail "--runtime-env requires a path"
      RUNTIME_ENV_FILE="$2"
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
    --skip-runtime-deps)
      INSTALL_RUNTIME_DEPS=0
      shift
      ;;
    --no-start)
      START_UNITS=0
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

need_cmd install
need_cmd ldd
need_cmd readlink
need_cmd systemctl

install_runtime_deps() {
  [[ "${INSTALL_RUNTIME_DEPS}" == "1" ]] || return 0
  if ! command -v apt-get >/dev/null 2>&1; then
    echo "install-host-native: apt-get not found; skipping runtime dependency install" >&2
    return 0
  fi
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends \
    curl \
    libgl1 \
    libharfbuzz0b \
    libproxy1v5 \
    psmisc \
    libx11-6 \
    libxtst6
}

init_args=(--output-root "${HOST_ROOT}")
if [[ -n "${ATRUST_DEB}" ]]; then
  init_args+=(--atrust-deb "${ATRUST_DEB}")
fi
if [[ -n "${ATRUST_URL}" ]]; then
  init_args+=(--atrust-url "${ATRUST_URL}")
fi
if [[ -n "${SHA256}" ]]; then
  init_args+=(--sha256 "${SHA256}")
fi
init_args+=("${ACCEPT_ARGS[@]}")

systemctl stop atrust-lite-host.service >/dev/null 2>&1 || true
install_runtime_deps
bash "${SCRIPT_DIR}/init-atrust-runtime.sh" "${init_args[@]}"

copy_dep_to_root() {
  local dep="$1"
  [[ -n "${dep}" && -e "${dep}" ]] || return 0
  case "$(basename "${dep}")" in
    libc.so.*|ld-linux*|libm.so.*|libpthread.so.*|libdl.so.*|librt.so.*|libresolv.so.*|libnss_*.so.*|libutil.so.*)
      return 0
      ;;
  esac
  install -d -m 0755 "${HOST_ROOT}$(dirname "${dep}")"
  rm -f "${HOST_ROOT}${dep}"
  cp -aL "${dep}" "${HOST_ROOT}${dep}"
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

install -d -m 0755 "${HOST_ROOT}/opt/atrust-lite"
if [[ -n "${SUPERVISOR_BIN}" ]]; then
  [[ -x "${SUPERVISOR_BIN}" ]] || fail "supervisor binary is not executable: ${SUPERVISOR_BIN}"
  install -m 0755 "${SUPERVISOR_BIN}" "${HOST_ROOT}/opt/atrust-lite/atrust-lite-supervisor"
else
  if ! command -v rustc >/dev/null 2>&1; then
    fail "rustc is required. Install the latest Rust toolchain with rustup, or pass --supervisor-bin."
  fi
  if ! command -v cc >/dev/null 2>&1; then
    fail "a C linker is required for source builds. Install the distro build toolchain, or pass --supervisor-bin."
  fi
  bash "${REPO_ROOT}/scripts/build-atrust-lite-supervisor.sh" \
    --runtime-root "${HOST_ROOT}" \
    --output "${HOST_ROOT}/opt/atrust-lite/atrust-lite-supervisor"
fi
copy_elf_deps_to_root "${HOST_ROOT}/opt/atrust-lite/atrust-lite-supervisor"

install -m 0755 "${REPO_ROOT}/scripts/atrust-lite-host-run.sh" /usr/local/sbin/atrust-lite-host-run
install -m 0755 "${REPO_ROOT}/scripts/atrust-dns-facade-redirect.sh" /usr/local/sbin/atrust-dns-facade-redirect
install -m 0755 "${REPO_ROOT}/scripts/atrust-socks-gate-sync.sh" /usr/local/sbin/atrust-socks-gate-sync
install -m 0755 "${REPO_ROOT}/scripts/atrust-lite-log-prune.sh" /usr/local/sbin/atrust-lite-log-prune

install -d -m 0755 /etc/atrust-vpn
if [[ ! -f "${RUNTIME_ENV_FILE}" ]]; then
  cat >"${RUNTIME_ENV_FILE}" <<'EOF'
# aTrust Lite runtime environment.
# Keep credentials in /srv/atrust-vpn/root/.atrust-lite/helper.env, not here.
#
# Optional examples:
# ATRUST_BOOTSTRAP_DNS_PRIMARY=223.5.5.5
# ATRUST_BOOTSTRAP_DNS_SECONDARY=119.29.29.29
# ATRUST_WATCHDOG_INTERVAL_SECONDS=30
# ATRUST_HEALTH_DNS_PROBE_HOST=internal.example.com
# ATRUST_HEALTH_SOCKS_PROBE_HOST=internal.example.com
# ATRUST_KEEPALIVE_URLS=https://internal.example.com/
# ATRUST_KEEPALIVE_INTERVAL_SECONDS=60
# ATRUST_SOCKS_MAX_CLIENTS=256
# ATRUST_SOCKS_HANDSHAKE_TIMEOUT_SECONDS=10
# ATRUST_SOCKS_IO_TIMEOUT_SECONDS=120
# ATRUST_SOCKS_FALLBACK_DNS=223.5.5.5:853
# ATRUST_SOCKS_FALLBACK_TLS_NAME=dns.alidns.com
# ATRUST_SOCKS_FALLBACK_DOMAINS=internal.example.com
# ATRUST_BOOTSTRAP_DNS_PRIMARY=192.0.2.10
# ATRUST_BOOTSTRAP_DNS_SECONDARY=192.0.2.10
# ATRUST_DNS_FACADE_PORT=5354
EOF
  chmod 0644 "${RUNTIME_ENV_FILE}"
fi

cat >/etc/atrust-vpn/gate.env <<EOF
ATRUST_SOCKS_GATE_MODE=host
ATRUST_SOCKS_GATE_STATE_FILE=${STATE_ROOT}/.atrust-lite/socks-gate.state
ATRUST_SOCKS_GATE_PORT=1080
EOF
chmod 0644 /etc/atrust-vpn/gate.env

install -d -m 0700 "${STATE_ROOT}/.atrust-lite"
if [[ ! -f "${STATE_ROOT}/.atrust-lite/helper.env" ]]; then
  cat >"${STATE_ROOT}/.atrust-lite/helper.env" <<'EOF'
# Fill this file on the gateway. It is read only by the local supervisor.
ATRUST_SERVER=https://connect.example:443
ATRUST_USERNAME=alice
ATRUST_PASSWORD=change-me
ATRUST_HELPER_TOKEN=change-me
EOF
  chmod 0600 "${STATE_ROOT}/.atrust-lite/helper.env"
fi
if [[ ! -f "${STATE_ROOT}/.atrust-lite/socks-gate.state" ]]; then
  printf 'closed\n' >"${STATE_ROOT}/.atrust-lite/socks-gate.state"
  chmod 0644 "${STATE_ROOT}/.atrust-lite/socks-gate.state"
fi

cat >/etc/systemd/system/atrust-lite-host.service <<EOF
[Unit]
Description=aTrust Lite Gateway host-native runtime
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
EnvironmentFile=-${RUNTIME_ENV_FILE}
ExecStartPre=/usr/local/sbin/atrust-dns-facade-redirect
ExecStart=/usr/local/sbin/atrust-lite-host-run run
ExecStopPost=/usr/local/sbin/atrust-lite-host-run umount
Restart=always
RestartSec=3
KillMode=control-group
TimeoutStopSec=20s
LimitNOFILE=65535
TasksMax=4096

[Install]
WantedBy=multi-user.target
EOF

cat >/etc/systemd/system/atrust-socks-gate-sync.service <<'EOF'
[Unit]
Description=Synchronize aTrust SOCKS host gate

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/atrust-socks-gate-sync
EOF

cat >/etc/systemd/system/atrust-socks-gate-sync.path <<EOF
[Unit]
Description=Run aTrust SOCKS host gate when the supervisor changes state

[Path]
PathChanged=${STATE_ROOT}/.atrust-lite/socks-gate.state
Unit=atrust-socks-gate-sync.service

[Install]
WantedBy=multi-user.target
EOF

cat >/etc/systemd/system/atrust-lite-log-prune.service <<EOF
[Unit]
Description=Prune aTrust Lite runtime logs

[Service]
Type=oneshot
EnvironmentFile=-${RUNTIME_ENV_FILE}
ExecStart=/usr/local/sbin/atrust-lite-log-prune
EOF

cat >/etc/systemd/system/atrust-lite-log-prune.timer <<'EOF'
[Unit]
Description=Prune aTrust Lite runtime logs hourly

[Timer]
OnBootSec=10m
OnUnitActiveSec=1h
RandomizedDelaySec=5m
Persistent=true
Unit=atrust-lite-log-prune.service

[Install]
WantedBy=timers.target
EOF

install -d -m 0755 /etc/systemd/journald.conf.d
cat >/etc/systemd/journald.conf.d/atrust-lite-retention.conf <<'EOF'
[Journal]
SystemMaxUse=64M
RuntimeMaxUse=16M
SystemKeepFree=1G
MaxRetentionSec=7day
MaxFileSec=1day
EOF

systemctl daemon-reload
systemctl disable --now atrust-vpn.service >/dev/null 2>&1 || true
if [[ -e /etc/systemd/system/atrust-vpn.service && ! -L /etc/systemd/system/atrust-vpn.service ]]; then
  mv /etc/systemd/system/atrust-vpn.service "/etc/systemd/system/atrust-vpn.service.disabled-$(date +%Y%m%d%H%M%S)"
fi
ln -sfn /dev/null /etc/systemd/system/atrust-vpn.service
rm -f /etc/systemd/system/multi-user.target.wants/atrust-vpn.service
systemctl daemon-reload
systemctl reset-failed atrust-vpn.service >/dev/null 2>&1 || true
systemctl disable --now docker.socket >/dev/null 2>&1 || true
systemctl stop docker.service containerd.service >/dev/null 2>&1 || true
systemctl enable atrust-lite-host.service atrust-socks-gate-sync.path atrust-lite-log-prune.timer >/dev/null

if [[ "${START_UNITS}" == "1" ]]; then
  systemctl restart systemd-journald.service
  systemctl restart atrust-lite-log-prune.timer
  systemctl restart atrust-socks-gate-sync.path
  systemctl restart atrust-lite-host.service
  systemctl start atrust-socks-gate-sync.service
fi

echo "installed host-native aTrust Lite runtime at ${HOST_ROOT}"
