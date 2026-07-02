param(
  [string]$HostName = "",
  [string]$User = "",
  [string]$IdentityFile = "",
  [ValidateSet("Host", "Docker")]
  [string]$Mode = "Host",
  [switch]$Recreate
)

$ErrorActionPreference = "Stop"

function First-NonEmpty {
  param([string[]]$Values)
  foreach ($value in $Values) {
    if (-not [string]::IsNullOrWhiteSpace($value)) {
      return $value
    }
  }
  return ""
}

if ([string]::IsNullOrWhiteSpace($HostName)) {
  $HostName = First-NonEmpty @($env:ATRUST_LITE_HOST)
}
if ([string]::IsNullOrWhiteSpace($HostName)) {
  throw "HostName is required. Pass -HostName or set ATRUST_LITE_HOST."
}
if ([string]::IsNullOrWhiteSpace($User)) {
  $User = First-NonEmpty @($env:ATRUST_LITE_SSH_USER)
}
if ([string]::IsNullOrWhiteSpace($User)) {
  $User = "root"
}

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot "..")
$scriptDir = Join-Path $repoRoot "scripts"
$remote = "$User@$HostName"
if ([string]::IsNullOrWhiteSpace($IdentityFile)) {
  $IdentityFile = First-NonEmpty @($env:ATRUST_LITE_SSH_IDENTITY)
}
$sshOptions = @("-o", "BatchMode=yes", "-o", "ConnectTimeout=10")
if (-not [string]::IsNullOrWhiteSpace($IdentityFile)) {
  $sshOptions += @("-o", "IdentityAgent=none", "-i", $IdentityFile, "-o", "IdentitiesOnly=yes")
}

$files = @(
  "atrust-lite-supervisor.rs",
  "atrust-lite-host-run.sh",
  "atrust-vpn-run.sh",
  "atrust-socks-gate-sync.sh"
) | ForEach-Object { Join-Path $scriptDir $_ }

& scp @sshOptions @files "${remote}:/tmp/"

$remoteFiles = @(
  "/tmp/atrust-lite-supervisor.rs",
  "/tmp/atrust-lite-host-run.sh",
  "/tmp/atrust-vpn-run.sh",
  "/tmp/atrust-socks-gate-sync.sh"
) -join " "

$commands = @(
  "set -e",
  "perl -pi -e 's/\r$//' $remoteFiles",
  "bash -n /tmp/atrust-lite-host-run.sh /tmp/atrust-vpn-run.sh /tmp/atrust-socks-gate-sync.sh",
  "sudo -n install -d -m 0755 /srv/atrust-vpn/helper",
  'bash -lc ''set -e; if ! command -v rustc >/dev/null 2>&1; then if [ -x "$HOME/.cargo/bin/rustc" ]; then export PATH="$HOME/.cargo/bin:$PATH"; else curl --proto =https --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --no-modify-path >/dev/null; . "$HOME/.cargo/env"; fi; fi; rustc --version; rustc --edition=2021 -C opt-level=z -C strip=symbols -o /tmp/atrust-lite-supervisor.new /tmp/atrust-lite-supervisor.rs''',
  'sudo -n bash -lc ''set -e; glibc_max() { strings "$1" 2>/dev/null | sed -n "s/^GLIBC_//p" | grep -E "^[0-9]+([.][0-9]+)*$" | sort -V | tail -1; }; if [ -d /opt/atrust-lite-host-root/opt/atrust-lite ]; then bin_req=$(glibc_max /tmp/atrust-lite-supervisor.new); root_max=$(glibc_max /opt/atrust-lite-host-root/usr/lib/x86_64-linux-gnu/libc.so.6); if [ -n "$bin_req" ] && [ -n "$root_max" ] && dpkg --compare-versions "$bin_req" gt "$root_max"; then echo "compiled supervisor requires GLIBC_${bin_req} but host runtime root provides GLIBC_${root_max}; rebuild with a compatible toolchain or pass a compatible binary to install-host-native.sh --supervisor-bin" >&2; exit 1; fi; install -m 0755 /tmp/atrust-lite-supervisor.new /opt/atrust-lite-host-root/opt/atrust-lite/atrust-lite-supervisor; fi; install -m 0755 /tmp/atrust-lite-supervisor.new /srv/atrust-vpn/helper/atrust-lite-supervisor''',
  'sudo -n bash -lc ''set -e; if [ -d /opt/atrust-lite-host-root ] && command -v curl >/dev/null 2>&1; then root=/opt/atrust-lite-host-root; curl_bin="$(command -v curl)"; copy_dep() { dep="$1"; [ -n "$dep" ] && [ -e "$dep" ] || return 0; case "$(basename "$dep")" in libc.so.*|ld-linux*|libm.so.*|libpthread.so.*|libdl.so.*|librt.so.*|libresolv.so.*|libnss_*.so.*|libutil.so.*) return 0 ;; esac; install -d -m 0755 "$root$(dirname "$dep")"; rm -f "$root$dep"; cp -aL "$dep" "$root$dep"; if [ -L "$dep" ]; then target="$(readlink -f "$dep" 2>/dev/null || true)"; [ -n "$target" ] && copy_dep "$target"; fi; }; install -d -m 0755 "$root$(dirname "$curl_bin")"; cp -a "$curl_bin" "$root$curl_bin"; install -d -m 0755 "$root/usr/bin"; install -m 0755 "$curl_bin" "$root/usr/bin/curl"; ldd "$curl_bin" 2>/dev/null | awk "/=> \// { print \$3 } /^\// { print \$1 }" | sort -u | while IFS= read -r dep; do copy_dep "$dep"; done; fi''',
  "sudo -n rm -f /srv/atrust-vpn/helper/atrust-lite-runtime.sh /srv/atrust-vpn/helper/start-helper.sh /srv/atrust-vpn/helper/atrust-sdk-helper /srv/atrust-vpn/helper/atrust-sdk-helper.new /srv/atrust-vpn/helper/atrust-sdk-helper.c /srv/atrust-vpn/helper/atrust-sdk-helper.py /srv/atrust-vpn/helper/atrust-socks-proxy.py /srv/atrust-vpn/helper/microsocks /srv/atrust-vpn/helper/microsocks.new /srv/atrust-vpn/helper/atrust-lite-supervisor.rs /srv/atrust-vpn/helper/*.bak-*",
  "sudo -n install -m 0755 /tmp/atrust-lite-host-run.sh /usr/local/sbin/atrust-lite-host-run",
  "sudo -n install -m 0755 /tmp/atrust-vpn-run.sh /usr/local/sbin/atrust-vpn-run",
  "sudo -n install -m 0755 /tmp/atrust-socks-gate-sync.sh /usr/local/sbin/atrust-socks-gate-sync",
  "sudo -n systemctl disable --now atrust-session-watchdog.service >/dev/null 2>&1 || true",
  "sudo -n rm -f /usr/local/sbin/atrust-session-watchdog /etc/systemd/system/atrust-session-watchdog.service",
  "sudo -n mkdir -p /etc/atrust-vpn",
  'sudo -n bash -lc ''test -f /etc/atrust-vpn/runtime.env || printf "# SDK-only aTrust runtime; optional non-secret bootstrap/proxy overrides go here\n" > /etc/atrust-vpn/runtime.env''',
  "sudo -n mkdir -p /etc/systemd/system/atrust-lite-host.service.d",
  "printf '%s\n' '[Service]' 'LimitNOFILE=65535' 'TasksMax=4096' | sudo -n tee /etc/systemd/system/atrust-lite-host.service.d/limits.conf >/dev/null",
  "sudo -n mkdir -p /srv/atrust-vpn/root/.atrust-lite",
  'sudo -n bash -lc ''test -f /srv/atrust-vpn/root/.atrust-lite/socks-gate.state || printf "closed\n" > /srv/atrust-vpn/root/.atrust-lite/socks-gate.state''',
  "printf '%s\n' '[Unit]' 'Description=Synchronize aTrust SOCKS host gate' '' '[Service]' 'Type=oneshot' 'ExecStart=/usr/local/sbin/atrust-socks-gate-sync' | sudo -n tee /etc/systemd/system/atrust-socks-gate-sync.service >/dev/null",
  "printf '%s\n' '[Unit]' 'Description=Run aTrust SOCKS host gate when the supervisor changes state' '' '[Path]' 'PathChanged=/srv/atrust-vpn/root/.atrust-lite/socks-gate.state' 'Unit=atrust-socks-gate-sync.service' '' '[Install]' 'WantedBy=multi-user.target' | sudo -n tee /etc/systemd/system/atrust-socks-gate-sync.path >/dev/null",
  "sudo -n systemctl daemon-reload",
  "sudo -n systemctl enable --now atrust-socks-gate-sync.path >/dev/null",
  "sudo -n systemctl start atrust-socks-gate-sync.service"
)

if ($Mode -eq "Docker") {
  if ($Recreate) {
    $commands += "sudo -n docker rm -f atrust-vpn >/dev/null 2>&1 || true"
    $commands += "printf 'closed\n' | sudo -n tee /srv/atrust-vpn/root/.atrust-lite/socks-gate.state >/dev/null"
  }
  $commands += "sudo -n /usr/local/sbin/atrust-vpn-run"
} else {
  if ($Recreate) {
    $commands += "sudo -n systemctl stop atrust-lite-host.service >/dev/null 2>&1 || true"
    $commands += "printf 'closed\n' | sudo -n tee /srv/atrust-vpn/root/.atrust-lite/socks-gate.state >/dev/null"
  }
  $commands += 'sudo -n bash -lc ''systemctl disable --now atrust-vpn.service >/dev/null 2>&1 || true; if [ -e /etc/systemd/system/atrust-vpn.service ] && [ ! -L /etc/systemd/system/atrust-vpn.service ]; then mv /etc/systemd/system/atrust-vpn.service "/etc/systemd/system/atrust-vpn.service.disabled-$(date +%Y%m%d%H%M%S)"; fi; ln -sfn /dev/null /etc/systemd/system/atrust-vpn.service; rm -f /etc/systemd/system/multi-user.target.wants/atrust-vpn.service; systemctl daemon-reload; systemctl reset-failed atrust-vpn.service >/dev/null 2>&1 || true'''
  $commands += "sudo -n systemctl disable --now atrust-openclash-route-sync.timer atrust-openclash-route-sync.path atrust-openclash-route-sync.service >/dev/null 2>&1 || true"
  $commands += "sudo -n systemctl reset-failed atrust-openclash-route-sync.timer atrust-openclash-route-sync.path atrust-openclash-route-sync.service >/dev/null 2>&1 || true"
  $commands += "sudo -n systemctl disable --now docker.socket >/dev/null 2>&1 || true"
  $commands += "sudo -n systemctl stop docker.service containerd.service >/dev/null 2>&1 || true"
  $commands += "sudo -n bash -lc 'systemctl list-unit-files atrust-lite-host.service >/dev/null 2>&1 || { echo ""host-native unit is not installed; run scripts/install-host-native.sh first"" >&2; exit 1; }; systemctl restart atrust-lite-host.service'"
}
$commands += "sudo -n /usr/local/sbin/atrust-socks-gate-sync >/dev/null"

& ssh @sshOptions $remote ($commands -join " && ")
