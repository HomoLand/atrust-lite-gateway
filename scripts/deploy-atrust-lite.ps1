param(
  [string]$HostName = "",
  [string]$User = "",
  [string]$IdentityFile = "",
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
  $sshOptions += @("-i", $IdentityFile, "-o", "IdentitiesOnly=yes")
}

$files = @(
  "atrust-lite-supervisor.rs",
  "atrust-vpn-run.sh",
  "atrust-socks-gate-sync.sh"
) | ForEach-Object { Join-Path $scriptDir $_ }

& scp @sshOptions @files "${remote}:/tmp/"

$remoteFiles = @(
  "/tmp/atrust-lite-supervisor.rs",
  "/tmp/atrust-vpn-run.sh",
  "/tmp/atrust-socks-gate-sync.sh"
) -join " "

$commands = @(
  "set -e",
  "perl -pi -e 's/\r$//' $remoteFiles",
  "bash -n /tmp/atrust-vpn-run.sh /tmp/atrust-socks-gate-sync.sh",
  "sudo -n docker run --rm --user root -e HOME=/root -v /srv/atrust-vpn/helper:/work -v /tmp/atrust-lite-supervisor.rs:/tmp/atrust-lite-supervisor.rs:ro hagb/docker-atrust:latest /bin/bash -lc 'set -e; apt-get update >/dev/null; apt-get install -y --no-install-recommends gcc libc6-dev curl ca-certificates >/dev/null; curl --proto =https --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --no-modify-path >/dev/null; . /root/.cargo/env; rustc --version; rustc --edition=2021 -C opt-level=z -C strip=symbols -o /work/atrust-lite-supervisor.new /tmp/atrust-lite-supervisor.rs; install -m 0755 /work/atrust-lite-supervisor.new /work/atrust-lite-supervisor'",
  "sudo -n rm -f /srv/atrust-vpn/helper/atrust-lite-runtime.sh /srv/atrust-vpn/helper/start-helper.sh /srv/atrust-vpn/helper/atrust-sdk-helper /srv/atrust-vpn/helper/atrust-sdk-helper.new /srv/atrust-vpn/helper/atrust-sdk-helper.c /srv/atrust-vpn/helper/atrust-sdk-helper.py /srv/atrust-vpn/helper/atrust-socks-proxy.py /srv/atrust-vpn/helper/microsocks /srv/atrust-vpn/helper/microsocks.new /srv/atrust-vpn/helper/atrust-lite-supervisor.rs /srv/atrust-vpn/helper/*.bak-*",
  "sudo -n install -m 0755 /tmp/atrust-vpn-run.sh /usr/local/sbin/atrust-vpn-run",
  "sudo -n install -m 0755 /tmp/atrust-socks-gate-sync.sh /usr/local/sbin/atrust-socks-gate-sync",
  "sudo -n systemctl disable --now atrust-session-watchdog.service >/dev/null 2>&1 || true",
  "sudo -n rm -f /usr/local/sbin/atrust-session-watchdog /etc/systemd/system/atrust-session-watchdog.service",
  "sudo -n mkdir -p /etc/atrust-vpn",
  'sudo -n bash -lc ''test -f /etc/atrust-vpn/runtime.env || printf "# SDK-only aTrust runtime; optional non-secret bootstrap/proxy overrides go here\n" > /etc/atrust-vpn/runtime.env''',
  "sudo -n mkdir -p /srv/atrust-vpn/root/.atrust-lite",
  'sudo -n bash -lc ''test -f /srv/atrust-vpn/root/.atrust-lite/socks-gate.state || printf "closed\n" > /srv/atrust-vpn/root/.atrust-lite/socks-gate.state''',
  "printf '%s\n' '[Unit]' 'Description=Synchronize aTrust SOCKS host gate' '' '[Service]' 'Type=oneshot' 'ExecStart=/usr/local/sbin/atrust-socks-gate-sync' | sudo -n tee /etc/systemd/system/atrust-socks-gate-sync.service >/dev/null",
  "printf '%s\n' '[Unit]' 'Description=Run aTrust SOCKS host gate when the supervisor changes state' '' '[Path]' 'PathChanged=/srv/atrust-vpn/root/.atrust-lite/socks-gate.state' 'Unit=atrust-socks-gate-sync.service' '' '[Install]' 'WantedBy=multi-user.target' | sudo -n tee /etc/systemd/system/atrust-socks-gate-sync.path >/dev/null",
  "sudo -n systemctl daemon-reload",
  "sudo -n systemctl enable --now atrust-socks-gate-sync.path >/dev/null",
  "sudo -n systemctl start atrust-socks-gate-sync.service"
)

if ($Recreate) {
  $commands += "sudo -n docker rm -f atrust-vpn >/dev/null 2>&1 || true"
  $commands += "printf 'closed\n' | sudo -n tee /srv/atrust-vpn/root/.atrust-lite/socks-gate.state >/dev/null"
}

$commands += "sudo -n /usr/local/sbin/atrust-vpn-run"
$commands += "sudo -n /usr/local/sbin/atrust-socks-gate-sync >/dev/null"

& ssh @sshOptions $remote ($commands -join " && ")
