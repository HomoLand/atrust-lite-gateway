$ErrorActionPreference = "Stop"

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot "..")

function Read-RepoText {
  param([Parameter(Mandatory = $true)][string]$Path)
  Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $repoRoot $Path)
}

function Assert-Contains {
  param(
    [Parameter(Mandatory = $true)][string]$Text,
    [Parameter(Mandatory = $true)][string]$Needle,
    [Parameter(Mandatory = $true)][string]$Message
  )
  if (-not $Text.Contains($Needle)) {
    throw $Message
  }
}

function Assert-NotContains {
  param(
    [Parameter(Mandatory = $true)][string]$Text,
    [Parameter(Mandatory = $true)][string]$Needle,
    [Parameter(Mandatory = $true)][string]$Message
  )
  if ($Text.Contains($Needle)) {
    throw $Message
  }
}

function Assert-Matches {
  param(
    [Parameter(Mandatory = $true)][string]$Text,
    [Parameter(Mandatory = $true)][string]$Pattern,
    [Parameter(Mandatory = $true)][string]$Message
  )
  if (-not [regex]::IsMatch($Text, $Pattern)) {
    throw $Message
  }
}

$supervisor = Read-RepoText "scripts\atrust-lite-supervisor.rs"
$deploy = Read-RepoText "scripts\deploy-atrust-lite.ps1"
$buildImage = Read-RepoText "scripts\build-atrust-lite-image.ps1"
$slimDockerfile = Read-RepoText "scripts\Dockerfile.slim"
$scratchDockerfile = Read-RepoText "scripts\Dockerfile.scratch"
$vpnRun = Read-RepoText "scripts\atrust-vpn-run.sh"
$socksGateSync = Read-RepoText "scripts\atrust-socks-gate-sync.sh"
$liveCheck = Read-RepoText "scripts\check-atrust-lite-live.ps1"
$connectLite = Read-RepoText "scripts\connect-atrust-lite.ps1"
$disconnect = Read-RepoText "scripts\disconnect-atrust-lite.ps1"
$requestSms = Read-RepoText "scripts\request-atrust-lite-sms.ps1"
$submitSms = Read-RepoText "scripts\submit-atrust-lite-sms.ps1"
$package = Read-RepoText "package.json"
$readme = Read-RepoText "README.md"
$readmeZh = Read-RepoText "README.zh-CN.md"
$design = Read-RepoText "docs\design.md"
$publicText = @(
  $supervisor,
  $deploy,
  $buildImage,
  $vpnRun,
  $socksGateSync,
  $liveCheck,
  $connectLite,
  $disconnect,
  $requestSms,
  $submitSms,
  $package,
  $readme,
  $readmeZh,
  $design
) -join "`n"
$legacyAlias = "HOMO" + "SHELL_ATRUST"
$legacyState = ".homo" + "shell-atrust"
$legacyMarker = "homo" + "shell-atrust"

if (Test-Path (Join-Path $repoRoot "scripts\atrust-auto-login.ps1")) {
  throw "legacy browser/CDP aTrust auto-login helper must not be packaged"
}
if (Test-Path (Join-Path $repoRoot "scripts\atrust-sdk-helper.c")) {
  throw "C SDK helper fallback must not be packaged"
}
if (Test-Path (Join-Path $repoRoot "scripts\atrust-session-watchdog.py")) {
  throw "Python session watchdog must not be packaged"
}
if (Test-Path (Join-Path $repoRoot "scripts\atrust-lite-runtime.sh")) {
  throw "legacy shell runtime shim must not be packaged"
}
if (Test-Path (Join-Path $repoRoot "scripts\atrust-start-helper.sh")) {
  throw "legacy helper launcher shim must not be packaged"
}

Assert-NotContains $publicText $legacyAlias `
  "public runtime must not expose local legacy environment aliases"
Assert-NotContains $publicText $legacyState `
  "public runtime must not migrate from local legacy state"
Assert-NotContains $publicText $legacyMarker `
  "public runtime must not carry local legacy host markers"

Assert-Contains $package '"build-image"' `
  "package scripts must expose optional image construction"
Assert-NotContains $package 'atrust-auto-login' `
  "package scripts must not expose browser automation"
Assert-NotContains $package 'atrust-dns' `
  "package scripts must not expose local DNS facade automation"

Assert-Contains $readme 'Minimal SDK-only Sangfor aTrust runtime' `
  "README must position the project as a minimal aTrust runtime"
Assert-Contains $readme 'Rust supervisor' `
  "README must document the Rust supervisor"
Assert-Contains $readme 'embedded SOCKS5' `
  "README must document embedded SOCKS5"
Assert-Contains $readme 'Docker is only one deployment option' `
  "README must describe Docker as optional"
Assert-Contains $readmeZh 'Rust supervisor' `
  "Chinese README must document the Rust supervisor"
Assert-Contains $readmeZh 'embedded SOCKS5' `
  "Chinese README must document embedded SOCKS5"
Assert-Contains $design 'embedded SOCKS5' `
  "design doc must describe the embedded SOCKS5 data path"
Assert-NotContains $readme 'atrust-sdk-helper.c' `
  "README must not document the removed C helper"
Assert-NotContains $readme 'microsocks' `
  "README must not document the removed microsocks dependency"

Assert-Contains $supervisor 'fn dlopen' `
  "Rust supervisor must load the aTrust SDK dynamically"
Assert-Contains $supervisor 'struct SocksServer' `
  "Rust supervisor must own the SOCKS server lifecycle"
Assert-Contains $supervisor 'fn handle_socks_client' `
  "Rust supervisor must implement SOCKS5 request handling"
Assert-Contains $supervisor 'fn relay_tcp' `
  "Rust supervisor must implement TCP relay without an external SOCKS binary"
Assert-Contains $supervisor 'write_socks_gate_state("open")' `
  "Rust supervisor must open the host SOCKS gate after SOCKS is ready"
Assert-Contains $supervisor 'write_socks_gate_state("closed")' `
  "Rust supervisor must close the host SOCKS gate when SOCKS is unavailable"
Assert-Contains $supervisor 'kill_matching_processes("/opt/atrust-lite/microsocks")' `
  "Rust supervisor must clean up legacy microsocks during upgrades"
Assert-Contains $supervisor 'for field in ["smsCode", "code"]' `
  "Rust supervisor must accept both SMS field names"
Assert-Contains $supervisor 'dedupe_atrust_dns_rule' `
  "Rust supervisor must keep aTrust DNS guard rules deduped"
Assert-Contains $supervisor 'status.tunnel_status == 2 || self.tunnel_device_ready()' `
  "Rust supervisor must treat a live tunnel device as connected when the SDK lags"
Assert-Contains $supervisor 'ATRUST_SOCKS_CONNECT_TIMEOUT_SECONDS' `
  "Rust SOCKS connect timeout must be configurable"
Assert-Contains $supervisor 'ATRUST_WATCHDOG_INTERVAL_SECONDS' `
  "Rust supervisor must own stale-session watchdog configuration"
Assert-Contains $supervisor 'ATRUST_PENDING_SMS_TTL_SECONDS", "300"' `
  "Rust supervisor default SMS pending window must match the five-minute aTrust code lifetime"
Assert-Contains $supervisor 'fn watchdog_tick_if_due(&mut self)' `
  "Rust supervisor must keep stale-session convergence in-process"
Assert-NotContains $supervisor 'python3' `
  "Rust supervisor must not depend on Python"
Assert-NotContains $supervisor 'busybox' `
  "Rust supervisor must not depend on BusyBox"
Assert-NotContains $supervisor 'DEFAULT_MICROSOCKS_BIN' `
  "Rust supervisor must not depend on microsocks"

Assert-Contains $deploy 'rustc --edition=2021' `
  "deploy must compile the Rust supervisor"
Assert-Contains $deploy '/work/atrust-lite-supervisor.new' `
  "deploy must build the Rust supervisor into a temporary binary"
Assert-Contains $deploy 'curl --proto =https --tlsv1.2 -sSf https://sh.rustup.rs' `
  "deploy must install the latest Rust toolchain inside the source-image build container"
Assert-Contains $deploy '/srv/atrust-vpn/helper/atrust-sdk-helper ' `
  "deploy must remove legacy C helper binaries"
Assert-Contains $deploy '/srv/atrust-vpn/helper/atrust-lite-runtime.sh' `
  "deploy must remove legacy shell runtime shim"
Assert-Contains $deploy '/srv/atrust-vpn/helper/start-helper.sh' `
  "deploy must remove legacy helper launcher shim"
Assert-Contains $deploy '/srv/atrust-vpn/helper/atrust-sdk-helper.c' `
  "deploy must remove C source from the runtime helper directory"
Assert-Contains $deploy '/srv/atrust-vpn/helper/microsocks' `
  "deploy must remove legacy microsocks binaries"
Assert-NotContains $deploy '-Werror' `
  "deploy must not compile the removed C helper"
Assert-NotContains $deploy 'microsocks >/dev/null' `
  "deploy must not install microsocks"
Assert-NotContains $deploy '/tmp/atrust-sdk-helper.c' `
  "deploy must not copy the removed C helper source"
Assert-NotContains $deploy 'atrust-openclash-route-sync.py' `
  "core deploy must not install local OpenClash route-sync code"
Assert-NotContains $deploy 'atrust-dns-proxy.py' `
  "core deploy must not install local DNS facade code"
Assert-Contains $deploy 'systemctl disable --now atrust-session-watchdog.service' `
  "deploy must stop the removed Python watchdog service"
Assert-NotContains $deploy 'atrust-session-watchdog.py' `
  "deploy must not install the removed Python watchdog"
Assert-Contains $deploy 'atrust-socks-gate-sync.path' `
  "deploy must install the host SOCKS gate path unit"

Assert-Contains $buildImage '[ValidateSet("scratch", "slim")]' `
  "image build script must support scratch and slim flavors"
Assert-Contains $buildImage '[string]$Flavor = "scratch"' `
  "image build script must default to scratch"
Assert-Contains $buildImage 'test ! -e /usr/bin/python3' `
  "scratch image verification must reject Python"
Assert-Contains $buildImage 'test ! -e /usr/bin/busybox' `
  "scratch image verification must reject BusyBox"
Assert-Contains $buildImage '/usr/sbin/iptables -V >/dev/null' `
  "scratch image verification must execute iptables"
Assert-Contains $buildImage '/usr/sbin/sysctl -n kernel.ostype >/dev/null' `
  "scratch image verification must execute sysctl"

Assert-Contains $scratchDockerfile 'FROM scratch' `
  "scratch Dockerfile must use an empty final base"
Assert-Contains $scratchDockerfile 'copy_path /usr/share/sangfor/aTrust/resources/bin' `
  "scratch Dockerfile must copy the aTrust runtime binaries"
Assert-Contains $scratchDockerfile 'copy_path /usr/share/sangfor/aTrust/resources/lib' `
  "scratch Dockerfile must copy the aTrust runtime libraries"
Assert-Contains $scratchDockerfile '/usr/sbin/sysctl.real' `
  "scratch Dockerfile must include sysctl.real for the source image wrapper"
Assert-Contains $scratchDockerfile 'printf ''legacy\n'' >/atrust-lite-root/etc/iptables-type' `
  "scratch Dockerfile must preseed iptables hook type"
Assert-NotContains $scratchDockerfile 'apt-get install' `
  "scratch Dockerfile final runtime must not install packages"
Assert-NotContains $scratchDockerfile 'FROM debian:bookworm-slim' `
  "scratch Dockerfile must not use a Debian final base"
Assert-NotContains $scratchDockerfile '/usr/local/share/novnc' `
  "scratch Dockerfile must not carry noVNC"

Assert-Contains $slimDockerfile 'FROM debian:bookworm-slim' `
  "slim Dockerfile must retain the debug-compatible final base"
Assert-Contains $slimDockerfile 'CMD ["/opt/atrust-lite/atrust-lite-supervisor", "run"]' `
  "slim Dockerfile must default to the Rust supervisor"
Assert-NotContains $slimDockerfile '/usr/local/share/novnc' `
  "slim Dockerfile must not carry noVNC"

Assert-Contains $vpnRun '-p 54680:54680' `
  "runner must publish only the helper API through Docker"
Assert-NotContains $vpnRun '-p 1080:1080' `
  "runner must not publish SOCKS directly through docker-proxy"
Assert-Contains $vpnRun 'atrust-lite-supervisor" "run"' `
  "runner must prefer the Rust supervisor"
Assert-Contains $socksGateSync 'ATRUST-SOCKS-GATE' `
  "host SOCKS gate must use a dedicated NAT chain"
Assert-Contains $socksGateSync 'forward=${forward_rule}' `
  "host SOCKS gate status must expose forwarded traffic state"
Assert-Contains $liveCheck 'embedded-socks' `
  "live check must verify embedded SOCKS"
Assert-Contains $liveCheck '[m]icrosocks' `
  "live check forbidden-process scan must not match its own pgrep command"
Assert-Contains $disconnect 'embedded SOCKS listener' `
  "disconnect script must verify embedded SOCKS shutdown"
Assert-Contains $requestSms 'pending SMS host SOCKS gate should be closed' `
  "SMS request script must verify SOCKS stays closed before SMS succeeds"
Assert-Contains $submitSms 'embedded SOCKS listener' `
  "SMS submit script must verify embedded SOCKS after connection"
Assert-NotContains $connectLite 'ATRUST_TEST_PAGE_URLS' `
  "single-entry connect script must not expose page-probe toggles"

Write-Host "aTrust lite runtime invariants passed"
