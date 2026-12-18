param(
  [string]$HostName = "",
  [string]$User = "",
  [string]$IdentityFile = "",
  [string]$PveHost = "",
  [string]$Ctid = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "atrust-lite-ops-common.ps1")

$ssh = Resolve-AtrustLiteSsh -HostName $HostName -User $User -IdentityFile $IdentityFile -PveHost $PveHost -Ctid $Ctid
$prelude = Get-AtrustLiteRemotePrelude -Ssh $ssh

$remoteScript = @"
set -euo pipefail
$prelude

echo "== connect-response =="
atrust_helper_request POST /connect '{}' 120

echo "== status-after =="
atrust_helper_request GET /status

echo "== runtime-mode =="
atrust_runtime_mode

echo "== processes =="
atrust_runtime_ps

echo "== embedded-socks =="
echo embedded SOCKS listener

echo "== socks-gate =="
atrust_socks_gate_status

echo "== stats =="
atrust_runtime_stats
"@

$output = Invoke-AtrustLiteRemoteBash -Ssh $ssh -Script $remoteScript
Write-Output $output

$connect = Read-JsonSection -Output $output -Start "connect-response" -End "status-after"
$status = Read-JsonSection -Output $output -Start "status-after" -End "runtime-mode"
$processSection = Read-TextSection -Output $output -Start "processes" -End "embedded-socks"
$socksGate = Read-TextSection -Output $output -Start "socks-gate" -End "stats"

if ($connect.status -eq "connected" -or $status.connected) {
  Assert-Text ($processSection.Contains("aTrustAgent --plugin plugins/aTrustCore")) "connected runtime should have aTrustCore running"
  Assert-Text (-not $processSection.Contains("microsocks")) "connected runtime should use the embedded SOCKS listener"
  Assert-Text (Test-AtrustGateOpen $socksGate) "connected host SOCKS gate should be open: $socksGate"
  Write-Host "aTrust already connected"
  exit 0
}

Assert-Text ($connect.status -eq "sms_required") "connect did not request SMS verification"
Assert-Text ($status.pendingSms) "helper status did not enter pendingSms after connect"
Assert-Text ($status.pendingSmsExpiresIn -gt 0) "helper status did not report a positive pending SMS TTL"
Assert-Text ($processSection.Contains("aTrustAgent --plugin plugins/aTrustCore")) "pending SMS should keep aTrustCore running"
Assert-Text (-not $processSection.Contains("aTrustXtunnel-64")) "pending SMS should not start aTrustXtunnel before SMS succeeds"
Assert-Text (-not $processSection.Contains("microsocks")) "pending SMS should not run an external SOCKS process"
Assert-Text (Test-AtrustGateClosed $socksGate) "pending SMS host SOCKS gate should be closed: $socksGate"

if ($connect.message -eq "SMS verification code already pending") {
  Write-Host "aTrust SMS already pending; submit the received code within $($status.pendingSmsExpiresIn)s"
} else {
  Write-Host "aTrust SMS requested; submit the received code within $($status.pendingSmsExpiresIn)s"
}
