$ErrorActionPreference = "Stop"

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot "..")

function Read-RepoText {
  param([Parameter(Mandatory = $true)][string]$Path)
  Get-Content -Raw -LiteralPath (Join-Path $repoRoot $Path)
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

$runtime = Read-RepoText "scripts\atrust-lite-runtime.sh"
$helper = Read-RepoText "scripts\atrust-sdk-helper.c"
$deploy = Read-RepoText "scripts\deploy-atrust-lite.ps1"
$vpnRun = Read-RepoText "scripts\atrust-vpn-run.sh"
$socksGateSync = Read-RepoText "scripts\atrust-socks-gate-sync.sh"
$sessionWatchdog = Read-RepoText "scripts\atrust-session-watchdog.py"
$liveCheck = Read-RepoText "scripts\check-atrust-lite-live.ps1"
$connectLite = Read-RepoText "scripts\connect-atrust-lite.ps1"
$disconnect = Read-RepoText "scripts\disconnect-atrust-lite.ps1"
$requestSms = Read-RepoText "scripts\request-atrust-lite-sms.ps1"
$submitSms = Read-RepoText "scripts\submit-atrust-lite-sms.ps1"
$package = Read-RepoText "package.json"

if (Test-Path (Join-Path $repoRoot "scripts\atrust-auto-login.ps1")) {
  throw "legacy browser/CDP aTrust auto-login helper must not be packaged"
}
Assert-NotContains $package 'atrust-auto-login' `
  "package scripts must not expose the legacy browser/CDP aTrust helper"

Assert-NotContains $runtime 'ATRUST_LITE_START_PLUGIN_DAEMON' `
  "lite runtime must not keep a plugin-daemon pre-start override"
Assert-NotContains $runtime 'ATRUST_LITE_START_CORE' `
  "lite runtime must not keep an aTrustCore pre-start override"
Assert-NotContains $runtime 'ATRUST_LITE_START_XTUNNEL' `
  "lite runtime must not keep an aTrustXtunnel pre-start override"
Assert-NotContains $runtime 'start_plugin_daemon' `
  "lite runtime must not own plugin-daemon startup"
Assert-NotContains $runtime 'start_core_agent' `
  "lite runtime must not own aTrustCore startup"
Assert-NotContains $runtime 'start_xtunnel' `
  "lite runtime must not own aTrustXtunnel startup"
Assert-NotContains $runtime 'ATRUST_LITE_FORCE_OPEN_PORTS' `
  "lite runtime must not keep legacy force-open port shims"
Assert-Contains $runtime 'wait -n || true' `
  "lite runtime must use event-driven wait -n supervision"
Assert-NotContains $runtime 'ATRUST_LITE_SUPERVISE_SECONDS' `
  "lite runtime must not reintroduce polling supervision"
Assert-NotContains $runtime 'apt-get install' `
  "lite runtime must not install packages at container startup"
Assert-NotContains $runtime 'start_socks' `
  "lite runtime must not keep the SOCKS proxy open while disconnected"
Assert-Contains $runtime 'SOCKS proxy stays closed until aTrust is connected' `
  "lite runtime must document that SOCKS is connection-gated"

Assert-Contains $helper 'static const char *ensure_core_started(void)' `
  "SDK helper must own on-demand aTrustCore startup"
Assert-Contains $helper 'static const char *stop_core(void)' `
  "SDK helper must own aTrustCore shutdown"
Assert-Contains $helper 'static const char *ensure_socks_proxy(void)' `
  "SDK helper must own on-demand SOCKS startup after tunnel connection"
Assert-Contains $helper 'static const char *reset_socks_proxy(void)' `
  "SDK helper must reset the SOCKS proxy when returning to idle"
Assert-Contains $helper 'ATRUST_SOCKS_GATE_STATE_FILE' `
  "SDK helper must signal host SOCKS gate state"
Assert-Contains $helper 'write_socks_gate_state("open")' `
  "SDK helper must open the host SOCKS gate after starting SOCKS"
Assert-Contains $helper 'write_socks_gate_state("closed")' `
  "SDK helper must close the host SOCKS gate when SOCKS is unavailable"
Assert-Contains $helper 'ATRUST_PENDING_SMS_TTL_SECONDS' `
  "SDK helper must support pending SMS TTL configuration"
Assert-Contains $helper 'pending_sms_time_remaining()' `
  "SDK helper must compute pending SMS time remaining"
Assert-Contains $helper 'pendingSmsExpiresIn' `
  "SDK helper must expose pending SMS TTL in JSON responses"
Assert-Contains $helper 'select(server_fd + 1' `
  "SDK helper must wake accept for pending SMS expiry without a polling process"
Assert-Contains $helper 'static int atrust_runtime_active(void)' `
  "SDK helper must gate idle status on runtime process state"
Assert-Matches $helper '(?s)static Status sdk_status\(void\).*?!atrust_runtime_active\(\).*?return status;' `
  "idle status must avoid SDK initialization when no aTrust runtime is active"
Assert-Matches $helper '(?s)static void connect_json\(.*?ensure_core_started\(\)' `
  "connect must start aTrustCore on demand"
Assert-Matches $helper '(?s)static void connect_json\(.*?connected\.connected.*?ensure_socks_proxy\(\).*?signal_connected_hook\(\)' `
  "connect must expose SOCKS before firing the optional connected hook after password-only connection"
Assert-Matches $helper '(?s)static void connect_json\(.*?SMS verification code already pending.*?login_pwd' `
  "connect must return an existing pending SMS session before requesting another code"
Assert-Matches $helper '(?s)static void submit_sms_json\(.*?ensure_core_started\(\)' `
  "submit-sms must start aTrustCore on demand"
Assert-Matches $helper '(?s)static void submit_sms_json\(.*?connected\.connected.*?ensure_socks_proxy\(\).*?signal_connected_hook\(\)' `
  "submit-sms must expose SOCKS before firing the optional connected hook after SMS connection"
Assert-Matches $helper '(?s)sms-login-failed.*?pendingSms.*?pendingSmsExpiresIn' `
  "SMS verification failures must report whether the pending session can still be retried"
Assert-Matches $helper '(?s)static void submit_sms_json\(.*?sms-session-expired.*?ensure_core_started\(\)' `
  "submit-sms must reject expired SMS sessions before starting aTrustCore"
Assert-Matches $helper '(?s)static void disconnect_json\(.*?stop_core\(\)' `
  "disconnect must stop aTrustCore after logout verification"
Assert-Matches $helper '(?s)expire_pending_sms_if_needed\(void\).*?reset_socks_proxy\(\)' `
  "expired SMS sessions must reset the SOCKS proxy back to a clean idle process"
Assert-Matches $helper '(?s)static void disconnect_json\(.*?reset_socks_proxy\(\)' `
  "disconnect must reset the SOCKS proxy back to a clean idle process"
Assert-Contains $helper 'Your verification code is still valid' `
  "SDK helper must treat still-valid SMS codes as sms_required"
Assert-Contains $helper 'strstr(buffer, "\"code\":75500401")' `
  "SDK helper must recognize Sangfor still-valid SMS code 75500401"

Assert-Contains $deploy '-Werror' `
  "deploy must compile the C helper with warnings as errors"
Assert-Contains $deploy '/work/atrust-sdk-helper.new' `
  "deploy must build helper into a temporary binary before replacing it"
Assert-Contains $deploy '/work/microsocks.new' `
  "deploy must stage microsocks before replacing the live binary"
Assert-Contains $deploy 'atrust-socks-gate-sync.sh' `
  "deploy must copy the host SOCKS gate sync script"
Assert-Contains $deploy 'atrust-session-watchdog.py' `
  "deploy must copy the host session watchdog script"
Assert-Contains $deploy 'atrust-session-watchdog.service' `
  "deploy must install the host session watchdog service"
Assert-Contains $deploy 'session-watchdog.env' `
  "deploy must use a separate non-secret watchdog env file"
Assert-NotContains $deploy 'atrust-openclash-route-sync.py' `
  "core aTrust lite deploy must not install OpenClash route-sync code"
Assert-NotContains $deploy 'atrust-dns-proxy.py' `
  "core aTrust lite deploy must not install DNS facade code"
Assert-NotContains $deploy 'atrust-openclash-route-sync.path' `
  "core aTrust lite deploy must stop at SOCKS and not manage route-sync units"
Assert-Contains $deploy 'atrust-socks-gate-sync.path' `
  "deploy must install the host SOCKS gate path unit"
Assert-Contains $deploy '/srv/atrust-vpn/root/.atrust-lite/socks-gate.state' `
  "deploy must use the component-owned aTrust lite state directory"
Assert-Contains $deploy '/srv/atrust-vpn/root/.atrust-lite/helper.env' `
  "deploy must support the component-owned helper env path"
Assert-NotContains $deploy 'PathExists=/srv/atrust-vpn/root/.atrust-lite/socks-gate.state' `
  "host SOCKS gate path unit must not use PathExists because it loops oneshot starts into start-limit-hit"
Assert-Contains $deploy 'socks-gate.state' `
  "deploy must initialize the host SOCKS gate state file"
Assert-Contains $deploy 'rm -f /srv/atrust-vpn/helper/atrust-sdk-helper.c' `
  "deploy must remove C source from the runtime helper directory"
Assert-Contains $deploy '[string]$IdentityFile = ""' `
  "deploy must support explicit SSH identity selection"
Assert-Contains $deploy 'IdentitiesOnly=yes' `
  "deploy must support bypassing a broken SSH agent"
Assert-NotContains $deploy 'ATRUST_LITE_* overrides' `
  "deploy must not advertise removed ATRUST_LITE pre-start overrides"

Assert-NotContains $vpnRun '-p 1080:1080' `
  "container must not publish SOCKS directly through docker-proxy while disconnected"
Assert-Contains $vpnRun '-p 54680:54680' `
  "container must still publish the local SDK helper endpoint"
Assert-Contains $vpnRun 'container_has_legacy_socks_port' `
  "runner must recreate older containers that still publish SOCKS directly"
Assert-Contains $vpnRun 'ATRUST_CONTAINER_HELPER_ROOT:-/opt/atrust-lite' `
  "runner must mount helper files under the component-owned /opt/atrust-lite path"

Assert-Contains $socksGateSync 'DOCKER-USER' `
  "host SOCKS gate must control forwarded traffic to the container"
Assert-Contains $socksGateSync 'INPUT_CHAIN="${ATRUST_SOCKS_GATE_INPUT_CHAIN:-INPUT}"' `
  "host SOCKS gate must apply on INPUT while disconnected"
Assert-Contains $socksGateSync 'input=${input_rule}' `
  "host SOCKS gate status must expose the INPUT chain rule"
Assert-Contains $socksGateSync 'ATRUST-SOCKS-GATE' `
  "host SOCKS gate must use a dedicated NAT chain"
Assert-Contains $socksGateSync 'DNAT --to-destination' `
  "host SOCKS gate must expose SOCKS with dynamic DNAT only when connected"
Assert-Contains $socksGateSync '--dst-type LOCAL' `
  "host SOCKS gate NAT jumps must only match local host destinations"
Assert-Contains $socksGateSync 'nat=${nat_rule}' `
  "host SOCKS gate status must expose dynamic NAT state"
Assert-Contains $socksGateSync 'forward=${forward_rule}' `
  "host SOCKS gate status must expose forwarded traffic state"
Assert-Contains $socksGateSync '--reject-with tcp-reset' `
  "host SOCKS gate must fail closed quickly instead of timing out"
Assert-Contains $socksGateSync 'open|connected) state="open"' `
  "host SOCKS gate must normalize open state"
Assert-Contains $socksGateSync '*) state="closed"' `
  "host SOCKS gate must fail closed for unknown state"
Assert-Contains $socksGateSync 'echo "state=${state} rule=' `
  "host SOCKS gate status must expose state and rule"

Assert-Contains $sessionWatchdog 'helper_request("/status")' `
  "session watchdog must observe helper status"
Assert-Contains $sessionWatchdog 'close_stale_session' `
  "session watchdog must fail closed when the SDK reports disconnected"
Assert-Contains $sessionWatchdog 'helper_request("/disconnect", method="POST", body={})' `
  "session watchdog must ask the helper to clean stale runtime processes"
Assert-Contains $sessionWatchdog 'write_gate_state("closed")' `
  "session watchdog must close the host SOCKS gate on stale state"
Assert-Contains $sessionWatchdog 'write_gate_state("open")' `
  "session watchdog must keep the host SOCKS gate open while connected"
Assert-Contains $sessionWatchdog 'ATRUST_KEEPALIVE_URLS' `
  "session watchdog must support configurable keepalive URLs"
Assert-Contains $sessionWatchdog 'ATRUST_WATCHDOG_SOCKS_URL", "auto"' `
  "session watchdog must default to the dynamic host SOCKS gate target"
Assert-Contains $sessionWatchdog 'resolve_socks_endpoint' `
  "session watchdog must resolve the keepalive SOCKS endpoint at runtime"
Assert-Contains $sessionWatchdog 'parse_status_fields' `
  "session watchdog must parse host SOCKS gate status"
Assert-Contains $sessionWatchdog 'curl' `
  "session watchdog must use the resolved SOCKS endpoint for optional keepalive probes"
Assert-NotContains $sessionWatchdog 'operator.example.internal' `
  "session watchdog must not hard-code operator-specific keepalive URLs"

Assert-Contains $liveCheck '[ValidateSet("Any", "Idle", "PendingSms", "Connected")]' `
  "live check must support explicit runtime state expectations"
Assert-Contains $liveCheck 'no-runtime-package' `
  "live check must verify no runtime-installed microsocks package"
Assert-Contains $liveCheck 'mounted-microsocks-only' `
  "live check must verify the mounted microsocks binary"
Assert-Contains $liveCheck 'pending SMS status must report a positive TTL' `
  "live check must verify pending SMS TTL"
Assert-Contains $liveCheck 'idle runtime must stay at or below 32 docker PIDs' `
  "live check must enforce a low idle PID ceiling"
Assert-Contains $liveCheck 'idle runtime must stay at or below 32MiB' `
  "live check must enforce a low idle memory ceiling"
Assert-Contains $liveCheck 'idle runtime must keep SOCKS closed' `
  "live check must verify disconnected idle does not expose SOCKS"
Assert-Contains $liveCheck 'socks-processes' `
  "live check must use explicit SOCKS process discovery"
Assert-Contains $liveCheck 'idle runtime must not have a SOCKS process' `
  "live check must fail idle when microsocks is present outside the top ps rows"
Assert-Contains $liveCheck 'idle host SOCKS gate must be closed with reject rule present' `
  "live check must verify the host SOCKS gate is fail-closed while idle"
Assert-Contains $liveCheck 'connected runtime should expose the SOCKS proxy' `
  "live check must verify connected runtime exposes SOCKS"
Assert-Contains $liveCheck 'connected runtime should have a SOCKS process' `
  "live check must verify connected SOCKS through pgrep"
Assert-Contains $liveCheck 'connected host SOCKS gate must be open with DNAT and forward present' `
  "live check must verify the host SOCKS gate exposes DNAT only when connected"
Assert-Contains $liveCheck 'processes-settled' `
  "live check must allow one settle window after pending SMS cleanup"
Assert-Contains $liveCheck 'settled idle runtime must not run aTrustCore' `
  "live check must verify settled idle process state after cleanup"

Assert-Contains $disconnect '/disconnect' `
  "disconnect script must call the helper disconnect endpoint"
Assert-Contains $disconnect 'disconnect must stop aTrustCore' `
  "disconnect script must verify aTrustCore is stopped"
Assert-Contains $disconnect 'disconnect must stop aTrustXtunnel' `
  "disconnect script must verify aTrustXtunnel is stopped"
Assert-Contains $disconnect 'disconnect must stop the SOCKS proxy' `
  "disconnect script must verify SOCKS is stopped"
Assert-Contains $disconnect 'disconnect must not leave a SOCKS process' `
  "disconnect script must verify SOCKS is stopped through pgrep"
Assert-Contains $disconnect 'disconnect must close the host SOCKS gate' `
  "disconnect script must verify the host SOCKS gate is closed"
Assert-Contains $disconnect 'aTrust disconnected and idle validation passed' `
  "disconnect script must report idle validation success"

Assert-Contains $connectLite 'choose only one of -RequestSms, -SmsCode, or -Disconnect' `
  "single-entry connect script must prevent ambiguous operations"
Assert-Contains $connectLite 'ATRUST_LITE_HOST' `
  "single-entry connect script must accept the generic aTrust lite gateway host env"
Assert-Contains $connectLite 'HOMOSHELL_ATRUST_HOST' `
  "single-entry connect script must preserve HomoShell env compatibility"
Assert-Contains $connectLite 'check-atrust-lite-live.ps1' `
  "single-entry connect script must default to status-only live checks"
Assert-Contains $connectLite 'request-atrust-lite-sms.ps1' `
  "single-entry connect script must expose explicit SMS requests"
Assert-Contains $connectLite 'submit-atrust-lite-sms.ps1' `
  "single-entry connect script must expose SMS submission validation"
Assert-Contains $connectLite 'disconnect-atrust-lite.ps1' `
  "single-entry connect script must expose disconnect validation"

Assert-Contains $requestSms '/connect' `
  "SMS request script must call the helper connect endpoint"
Assert-Contains $requestSms 'connect did not request SMS verification' `
  "SMS request script must verify sms_required when not already connected"
Assert-Contains $requestSms 'aTrust SMS already pending' `
  "SMS request script must distinguish a reused pending SMS session"
Assert-Contains $requestSms 'pending SMS should keep aTrustCore running' `
  "SMS request script must verify aTrustCore during pending SMS"
Assert-Contains $requestSms 'helper status did not report a positive pending SMS TTL' `
  "SMS request script must verify pending SMS TTL"
Assert-Contains $requestSms 'pending SMS should not start aTrustXtunnel before SMS succeeds' `
  "SMS request script must verify aTrustXtunnel stays stopped before SMS succeeds"
Assert-Contains $requestSms 'pending SMS should keep SOCKS closed before tunnel connection' `
  "SMS request script must verify SOCKS stays closed before SMS succeeds"
Assert-Contains $requestSms 'pending SMS should not have a SOCKS process' `
  "SMS request script must verify SOCKS stays closed through pgrep"
Assert-Contains $requestSms 'pending SMS host SOCKS gate should be closed' `
  "SMS request script must verify host SOCKS gate stays closed before SMS succeeds"

Assert-Contains $submitSms '/submit-sms' `
  "SMS submit script must call the helper submit-sms endpoint"
Assert-Contains $submitSms 'utun7 does not have an IPv4 address' `
  "SMS submit script must verify utun7 after connection"
Assert-Contains $submitSms 'connected runtime must keep aTrustXtunnel running' `
  "SMS submit script must verify aTrustXtunnel after connection"
Assert-Contains $submitSms 'connected runtime must keep SOCKS proxy running' `
  "SMS submit script must verify SOCKS after connection"
Assert-Contains $submitSms 'connected runtime must have a SOCKS process' `
  "SMS submit script must verify connected SOCKS through pgrep"
Assert-Contains $submitSms 'connected host SOCKS gate must be open' `
  "SMS submit script must verify host SOCKS gate opens after SMS succeeds"
Assert-Contains $submitSms 'SMS code was rejected by aTrust' `
  "SMS submit script must report rejected codes with the remaining pending window"
Assert-NotContains $submitSms 'route-sync' `
  "SMS submit script must stop at tunnel and SOCKS validation"
Assert-NotContains $submitSms 'PageProbe' `
  "SMS submit script must not ship operator-specific page probes"
Assert-NotContains $connectLite 'SkipPageChecks' `
  "single-entry connect script must not expose page-probe toggles in the core SOCKS gateway"

Assert-Contains $package '"live"' `
  "package scripts must expose the live lite check"
Assert-Contains $package '"connect"' `
  "package scripts must expose the single-entry lite connect flow"
Assert-Contains $package '"disconnect"' `
  "package scripts must expose the disconnect and idle validation flow"
Assert-Contains $package '"request-sms"' `
  "package scripts must expose the SMS request flow"
Assert-Contains $package '"submit-sms"' `
  "package scripts must expose the SMS submit validation flow"
Assert-NotContains $package 'atrust-openclash' `
  "package scripts must not expose operator route-sync helpers"
Assert-NotContains $package 'atrust-dns' `
  "package scripts must not expose operator DNS facade helpers"

Write-Host "aTrust lite runtime invariants passed"
