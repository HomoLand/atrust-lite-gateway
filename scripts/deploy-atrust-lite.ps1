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
  $HostName = First-NonEmpty @($env:ATRUST_LITE_HOST, $env:HOMOSHELL_ATRUST_HOST)
}
if ([string]::IsNullOrWhiteSpace($HostName)) {
  throw "HostName is required. Pass -HostName or set ATRUST_LITE_HOST."
}
if ([string]::IsNullOrWhiteSpace($User)) {
  $User = First-NonEmpty @($env:ATRUST_LITE_SSH_USER, $env:HOMOSHELL_ATRUST_SSH_USER)
}
if ([string]::IsNullOrWhiteSpace($User)) {
  $User = "root"
}

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot "..")
$scriptDir = Join-Path $repoRoot "scripts"
$remote = "$User@$HostName"
if ([string]::IsNullOrWhiteSpace($IdentityFile)) {
  $IdentityFile = First-NonEmpty @($env:ATRUST_LITE_SSH_IDENTITY, $env:HOMOSHELL_ATRUST_SSH_IDENTITY)
}
$sshOptions = @("-o", "BatchMode=yes", "-o", "ConnectTimeout=10")
if (-not [string]::IsNullOrWhiteSpace($IdentityFile)) {
  $sshOptions += @("-i", $IdentityFile, "-o", "IdentitiesOnly=yes")
}

$files = @(
  "atrust-lite-runtime.sh",
  "atrust-start-helper.sh",
  "atrust-sdk-helper.c",
  "atrust-vpn-run.sh",
  "atrust-socks-gate-sync.sh",
  "atrust-session-watchdog.py"
) | ForEach-Object { Join-Path $scriptDir $_ }

& scp @sshOptions @files "${remote}:/tmp/"

$remoteFiles = @(
  "/tmp/atrust-lite-runtime.sh",
  "/tmp/atrust-start-helper.sh",
  "/tmp/atrust-vpn-run.sh",
  "/tmp/atrust-socks-gate-sync.sh",
  "/tmp/atrust-session-watchdog.py",
  "/tmp/atrust-sdk-helper.c"
) -join " "

$commands = @(
  "set -e",
  "perl -pi -e 's/\r$//' $remoteFiles",
  "bash -n /tmp/atrust-lite-runtime.sh /tmp/atrust-start-helper.sh /tmp/atrust-vpn-run.sh /tmp/atrust-socks-gate-sync.sh",
  "python3 -m py_compile /tmp/atrust-session-watchdog.py",
  "sudo -n install -m 0755 /tmp/atrust-lite-runtime.sh /srv/atrust-vpn/helper/atrust-lite-runtime.sh",
  "sudo -n install -m 0755 /tmp/atrust-start-helper.sh /srv/atrust-vpn/helper/start-helper.sh",
  "sudo -n install -m 0644 /tmp/atrust-sdk-helper.c /srv/atrust-vpn/helper/atrust-sdk-helper.c",
  "sudo -n docker run --rm -v /srv/atrust-vpn/helper:/work hagb/docker-atrust:latest /bin/bash -lc 'set -e; apt-get update >/dev/null; apt-get install -y --no-install-recommends gcc libc6-dev microsocks >/dev/null; gcc -O2 -Wall -Wextra -Werror -s -o /work/atrust-sdk-helper.new /work/atrust-sdk-helper.c -ldl; cp /usr/bin/microsocks /work/microsocks.new; chmod 0755 /work/atrust-sdk-helper.new /work/microsocks.new; mv -f /work/atrust-sdk-helper.new /work/atrust-sdk-helper; mv -f /work/microsocks.new /work/microsocks'",
  "sudo -n rm -f /srv/atrust-vpn/helper/atrust-sdk-helper.c /srv/atrust-vpn/helper/atrust-sdk-helper.py /srv/atrust-vpn/helper/atrust-socks-proxy.py /srv/atrust-vpn/helper/*.bak-*",
  "sudo -n install -m 0755 /tmp/atrust-vpn-run.sh /usr/local/sbin/atrust-vpn-run",
  "sudo -n install -m 0755 /tmp/atrust-socks-gate-sync.sh /usr/local/sbin/atrust-socks-gate-sync",
  "sudo -n install -m 0755 /tmp/atrust-session-watchdog.py /usr/local/sbin/atrust-session-watchdog",
  "sudo -n mkdir -p /etc/atrust-vpn",
  'sudo -n bash -lc ''test -f /etc/atrust-vpn/runtime.env || printf "# SDK-only aTrust runtime; optional non-secret bootstrap/proxy overrides go here\n" > /etc/atrust-vpn/runtime.env''',
  'sudo -n bash -lc ''test -f /etc/atrust-vpn/session-watchdog.env || printf "# aTrust session watchdog; leave ATRUST_KEEPALIVE_URLS empty until a keepalive probe is validated\nATRUST_WATCHDOG_INTERVAL_SECONDS=30\nATRUST_KEEPALIVE_INTERVAL_SECONDS=300\nATRUST_KEEPALIVE_URLS=\n" > /etc/atrust-vpn/session-watchdog.env''',
  "sudo -n mkdir -p /srv/atrust-vpn/root/.atrust-lite",
  'sudo -n bash -lc ''test -f /srv/atrust-vpn/root/.atrust-lite/helper.env || test ! -f /srv/atrust-vpn/root/.homoshell-atrust/helper.env || cp /srv/atrust-vpn/root/.homoshell-atrust/helper.env /srv/atrust-vpn/root/.atrust-lite/helper.env''',
  'sudo -n bash -lc ''test -f /srv/atrust-vpn/root/.atrust-lite/socks-gate.state || printf "closed\n" > /srv/atrust-vpn/root/.atrust-lite/socks-gate.state''',
  "printf '%s\n' '[Unit]' 'Description=Synchronize aTrust SOCKS host gate' '' '[Service]' 'Type=oneshot' 'ExecStart=/usr/local/sbin/atrust-socks-gate-sync' | sudo -n tee /etc/systemd/system/atrust-socks-gate-sync.service >/dev/null",
  "printf '%s\n' '[Unit]' 'Description=Run aTrust SOCKS host gate when the SDK helper changes state' '' '[Path]' 'PathChanged=/srv/atrust-vpn/root/.atrust-lite/socks-gate.state' 'Unit=atrust-socks-gate-sync.service' '' '[Install]' 'WantedBy=multi-user.target' | sudo -n tee /etc/systemd/system/atrust-socks-gate-sync.path >/dev/null",
  "printf '%s\n' '[Unit]' 'Description=Watch aTrust session state and keep host SOCKS gate converged' 'After=network-online.target docker.service atrust-vpn.service' 'Wants=network-online.target' '' '[Service]' 'Type=simple' 'EnvironmentFile=-/etc/atrust-vpn/session-watchdog.env' 'Environment=ATRUST_HELPER_ENV_FILE=/srv/atrust-vpn/root/.atrust-lite/helper.env' 'Environment=ATRUST_SOCKS_GATE_STATE_FILE=/srv/atrust-vpn/root/.atrust-lite/socks-gate.state' 'ExecStart=/usr/local/sbin/atrust-session-watchdog' 'Restart=always' 'RestartSec=5' '' '[Install]' 'WantedBy=multi-user.target' | sudo -n tee /etc/systemd/system/atrust-session-watchdog.service >/dev/null",
  "sudo -n systemctl daemon-reload",
  "sudo -n systemctl enable --now atrust-socks-gate-sync.path >/dev/null",
  "sudo -n systemctl enable --now atrust-session-watchdog.service >/dev/null",
  "sudo -n systemctl start atrust-socks-gate-sync.service"
)

if ($Recreate) {
  $commands += "sudo -n docker rm -f atrust-vpn >/dev/null 2>&1 || true"
  $commands += "printf 'closed\n' | sudo -n tee /srv/atrust-vpn/root/.atrust-lite/socks-gate.state >/dev/null"
}

$commands += "sudo -n /usr/local/sbin/atrust-vpn-run"
$commands += "sudo -n /usr/local/sbin/atrust-socks-gate-sync >/dev/null"

& ssh @sshOptions $remote ($commands -join " && ")
