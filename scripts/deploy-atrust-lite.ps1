param(
  [string]$HostName = "",
  [string]$User = "",
  [string]$IdentityFile = "",
  [string]$SupervisorBin = "",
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

$supervisorDir = Join-Path $scriptDir "supervisor"
if ([string]::IsNullOrWhiteSpace($SupervisorBin) -and -not (Test-Path -LiteralPath $supervisorDir -PathType Container)) {
  throw "missing supervisor module directory: $supervisorDir"
}

$remoteBuildDir = "/tmp/atrust-lite-src-$PID"
$remoteScriptsDir = "$remoteBuildDir/scripts"
& ssh @sshOptions $remote "rm -rf '$remoteBuildDir' && mkdir -p '$remoteScriptsDir'"
if ($LASTEXITCODE -ne 0) {
  throw "failed to create remote staging directory on $remote"
}

$files = @(
  "atrust-lite-supervisor.rs",
  "build-atrust-lite-supervisor.sh",
  "atrust-lite-host-run.sh",
  "atrust-dns-facade-redirect.sh",
  "atrust-vpn-run.sh",
  "atrust-socks-gate-sync.sh",
  "atrust-lite-log-prune.sh"
) | ForEach-Object { Join-Path $scriptDir $_ }

& scp @sshOptions @files "${remote}:${remoteScriptsDir}/"
if ($LASTEXITCODE -ne 0) {
  throw "failed to upload aTrust Lite runtime files to $remote"
}
if (Test-Path -LiteralPath $supervisorDir -PathType Container) {
  & scp @sshOptions -r $supervisorDir "${remote}:${remoteScriptsDir}/supervisor"
  if ($LASTEXITCODE -ne 0) {
    throw "failed to upload aTrust Lite supervisor modules to $remote"
  }
}

$buildSupervisorCommand = ('bash -lc ''set -e; installed_rust=0; cleanup_rust() { if [ "$installed_rust" = 1 ] && [ -x "$HOME/.cargo/bin/rustup" ]; then "$HOME/.cargo/bin/rustup" self uninstall -y >/dev/null; fi; }; trap cleanup_rust EXIT; command -v cc >/dev/null 2>&1 || { echo "a C linker is required for source builds; install the distro build toolchain or pass -SupervisorBin" >&2; exit 1; }; if ! command -v rustc >/dev/null 2>&1; then if [ -x "$HOME/.cargo/bin/rustc" ]; then export PATH="$HOME/.cargo/bin:$PATH"; else curl --proto =https --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --no-modify-path >/dev/null; . "$HOME/.cargo/env"; installed_rust=1; fi; fi; rustc --version; build_args=(--source __REMOTE_SCRIPTS_DIR__/atrust-lite-supervisor.rs --output /tmp/atrust-lite-supervisor.new); if [ -d /opt/atrust-lite-host-root ]; then build_args+=(--runtime-root /opt/atrust-lite-host-root); fi; bash __REMOTE_SCRIPTS_DIR__/build-atrust-lite-supervisor.sh "${build_args[@]}"''').Replace('__REMOTE_SCRIPTS_DIR__', $remoteScriptsDir)
if (-not [string]::IsNullOrWhiteSpace($SupervisorBin)) {
  $resolvedSupervisor = Resolve-Path -LiteralPath $SupervisorBin
  & scp @sshOptions $resolvedSupervisor "${remote}:/tmp/atrust-lite-supervisor.prebuilt"
  if ($LASTEXITCODE -ne 0) {
    throw "failed to upload prebuilt supervisor to $remote"
  }
  $buildSupervisorCommand = "install -m 0755 /tmp/atrust-lite-supervisor.prebuilt /tmp/atrust-lite-supervisor.new"
}

$installSupervisorCommand = 'sudo -n bash -lc ''set -e; if [ -d /opt/atrust-lite-host-root/opt/atrust-lite ]; then install -m 0755 /tmp/atrust-lite-supervisor.new /opt/atrust-lite-host-root/opt/atrust-lite/atrust-lite-supervisor; fi; install -m 0755 /tmp/atrust-lite-supervisor.new /srv/atrust-vpn/helper/atrust-lite-supervisor'''
if ($Mode -eq "Host") {
  $installSupervisorCommand = 'sudo -n bash -lc ''set -e; test -d /opt/atrust-lite-host-root/opt/atrust-lite; install -m 0755 /tmp/atrust-lite-supervisor.new /opt/atrust-lite-host-root/opt/atrust-lite/atrust-lite-supervisor; rm -f /srv/atrust-vpn/helper/atrust-lite-supervisor /srv/atrust-vpn/helper/atrust-lite-supervisor.new'''
}

$remoteFiles = @(
  "$remoteScriptsDir/atrust-lite-supervisor.rs",
  "$remoteScriptsDir/build-atrust-lite-supervisor.sh",
  "$remoteScriptsDir/atrust-lite-host-run.sh",
  "$remoteScriptsDir/atrust-dns-facade-redirect.sh",
  "$remoteScriptsDir/atrust-vpn-run.sh",
  "$remoteScriptsDir/atrust-socks-gate-sync.sh",
  "$remoteScriptsDir/atrust-lite-log-prune.sh"
) -join " "

$commands = @(
  "set -e",
  "perl -pi -e 's/\r$//' $remoteFiles",
  "if [ -d '$remoteScriptsDir/supervisor' ]; then find '$remoteScriptsDir/supervisor' -type f \( -name '*.rs' -o -name '*.html' \) -exec perl -pi -e 's/\r$//' {} +; fi",
  "bash -n $remoteScriptsDir/build-atrust-lite-supervisor.sh $remoteScriptsDir/atrust-lite-host-run.sh $remoteScriptsDir/atrust-dns-facade-redirect.sh $remoteScriptsDir/atrust-vpn-run.sh $remoteScriptsDir/atrust-socks-gate-sync.sh $remoteScriptsDir/atrust-lite-log-prune.sh",
  "sudo -n install -d -m 0755 /srv/atrust-vpn/helper",
  'sudo -n rm -f /tmp/atrust-lite-supervisor.new',
  $buildSupervisorCommand,
  $installSupervisorCommand,
  "sudo -n rm -f /srv/atrust-vpn/helper/atrust-lite-runtime.sh /srv/atrust-vpn/helper/start-helper.sh /srv/atrust-vpn/helper/atrust-sdk-helper /srv/atrust-vpn/helper/atrust-sdk-helper.new /srv/atrust-vpn/helper/atrust-sdk-helper.c /srv/atrust-vpn/helper/atrust-sdk-helper.py /srv/atrust-vpn/helper/atrust-socks-proxy.py /srv/atrust-vpn/helper/microsocks /srv/atrust-vpn/helper/microsocks.new /srv/atrust-vpn/helper/atrust-lite-supervisor.rs /srv/atrust-vpn/helper/*.bak-*",
  "sudo -n install -m 0755 $remoteScriptsDir/atrust-lite-host-run.sh /usr/local/sbin/atrust-lite-host-run",
  "sudo -n install -m 0755 $remoteScriptsDir/atrust-dns-facade-redirect.sh /usr/local/sbin/atrust-dns-facade-redirect",
  "sudo -n install -m 0755 $remoteScriptsDir/atrust-socks-gate-sync.sh /usr/local/sbin/atrust-socks-gate-sync",
  "sudo -n install -m 0755 $remoteScriptsDir/atrust-lite-log-prune.sh /usr/local/sbin/atrust-lite-log-prune",
  "sudo -n systemctl disable --now atrust-session-watchdog.service >/dev/null 2>&1 || true",
  "sudo -n rm -f /usr/local/sbin/atrust-session-watchdog /etc/systemd/system/atrust-session-watchdog.service",
  "sudo -n mkdir -p /etc/atrust-vpn",
  'sudo -n bash -lc ''test -f /etc/atrust-vpn/runtime.env || printf "# SDK-only aTrust runtime; optional non-secret bootstrap/proxy overrides go here\n" > /etc/atrust-vpn/runtime.env''',
  "sudo -n mkdir -p /etc/systemd/system/atrust-lite-host.service.d",
  "printf '%s\n' '[Service]' 'LimitNOFILE=65535' 'TasksMax=4096' | sudo -n tee /etc/systemd/system/atrust-lite-host.service.d/limits.conf >/dev/null",
  "printf '%s\n' '[Service]' 'ExecStartPre=/usr/local/sbin/atrust-dns-facade-redirect' | sudo -n tee /etc/systemd/system/atrust-lite-host.service.d/dns-facade.conf >/dev/null",
  "sudo -n mkdir -p /srv/atrust-vpn/root/.atrust-lite",
  'sudo -n bash -lc ''test -f /srv/atrust-vpn/root/.atrust-lite/socks-gate.state || printf "closed\n" > /srv/atrust-vpn/root/.atrust-lite/socks-gate.state''',
  "printf '%s\n' '[Unit]' 'Description=Synchronize aTrust SOCKS host gate' '' '[Service]' 'Type=oneshot' 'ExecStart=/usr/local/sbin/atrust-socks-gate-sync' | sudo -n tee /etc/systemd/system/atrust-socks-gate-sync.service >/dev/null",
  "printf '%s\n' '[Unit]' 'Description=Run aTrust SOCKS host gate when the supervisor changes state' '' '[Path]' 'PathChanged=/srv/atrust-vpn/root/.atrust-lite/socks-gate.state' 'Unit=atrust-socks-gate-sync.service' '' '[Install]' 'WantedBy=multi-user.target' | sudo -n tee /etc/systemd/system/atrust-socks-gate-sync.path >/dev/null",
  "printf '%s\n' '[Unit]' 'Description=Prune aTrust Lite runtime logs' '' '[Service]' 'Type=oneshot' 'EnvironmentFile=-/etc/atrust-vpn/runtime.env' 'ExecStart=/usr/local/sbin/atrust-lite-log-prune' | sudo -n tee /etc/systemd/system/atrust-lite-log-prune.service >/dev/null",
  "printf '%s\n' '[Unit]' 'Description=Prune aTrust Lite runtime logs hourly' '' '[Timer]' 'OnBootSec=10m' 'OnUnitActiveSec=1h' 'RandomizedDelaySec=5m' 'Persistent=true' 'Unit=atrust-lite-log-prune.service' '' '[Install]' 'WantedBy=timers.target' | sudo -n tee /etc/systemd/system/atrust-lite-log-prune.timer >/dev/null",
  "sudo -n install -d -m 0755 /etc/systemd/journald.conf.d",
  "printf '%s\n' '[Journal]' 'SystemMaxUse=64M' 'RuntimeMaxUse=16M' 'SystemKeepFree=1G' 'MaxRetentionSec=7day' 'MaxFileSec=1day' | sudo -n tee /etc/systemd/journald.conf.d/atrust-lite-retention.conf >/dev/null",
  "sudo -n systemctl daemon-reload",
  "sudo -n systemctl enable --now atrust-socks-gate-sync.path >/dev/null",
  "sudo -n systemctl enable --now atrust-lite-log-prune.timer >/dev/null",
  "sudo -n systemctl restart systemd-journald.service",
  "sudo -n journalctl --vacuum-size=64M >/dev/null",
  "sudo -n systemctl start atrust-socks-gate-sync.service"
)

if ($Mode -eq "Docker") {
  $commands += "sudo -n install -m 0755 $remoteScriptsDir/atrust-vpn-run.sh /usr/local/sbin/atrust-vpn-run"
  if ($Recreate) {
    $commands += "sudo -n docker rm -f atrust-vpn >/dev/null 2>&1 || true"
    $commands += "printf 'closed\n' | sudo -n tee /srv/atrust-vpn/root/.atrust-lite/socks-gate.state >/dev/null"
  }
  $commands += "sudo -n /usr/local/sbin/atrust-vpn-run"
} else {
  $commands += "sudo -n rm -f /usr/local/sbin/atrust-vpn-run /usr/local/sbin/atrust-socks-gate-sync.docker-bak"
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

$remoteScript = ($commands -join "`n") + "`n"
$remoteScriptName = "atrust-lite-deploy-$PID.sh"
$remoteScriptPath = "/tmp/$remoteScriptName"
$localScriptPath = Join-Path ([IO.Path]::GetTempPath()) $remoteScriptName
$deployExitCode = 1
try {
  $utf8NoBom = New-Object Text.UTF8Encoding($false)
  [IO.File]::WriteAllText($localScriptPath, $remoteScript, $utf8NoBom)
  & scp @sshOptions $localScriptPath "${remote}:$remoteScriptPath"
  if ($LASTEXITCODE -ne 0) {
    throw "failed to upload deployment script to $remote"
  }
  & ssh @sshOptions $remote "bash $remoteScriptPath"
  $deployExitCode = $LASTEXITCODE
} finally {
  Remove-Item -LiteralPath $localScriptPath -Force -ErrorAction SilentlyContinue
  & ssh @sshOptions $remote "rm -rf '$remoteBuildDir' && rm -f $remoteScriptPath /tmp/atrust-lite-supervisor.prebuilt /tmp/atrust-lite-supervisor.new" 2>$null
}
if ($deployExitCode -ne 0) {
  throw "aTrust Lite deployment failed on $remote"
}
