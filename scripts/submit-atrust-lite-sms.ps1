param(
  [Parameter(Mandatory = $true)]
  [ValidatePattern("^[0-9]{4,8}$")]
  [string]$SmsCode,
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

echo "== submit-response =="
atrust_helper_request POST /submit-sms '{"smsCode":"$SmsCode"}' 120

echo "== status-after =="
atrust_helper_request GET /status

echo "== runtime-mode =="
atrust_runtime_mode

echo "== tunnel =="
atrust_runtime_cmd 'ip -4 addr show dev utun7 2>/dev/null || true; ip -4 route show dev utun7 2>/dev/null | sed -n "1,40p" || true'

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

$submit = Read-JsonSection -Output $output -Start "submit-response" -End "status-after"
$status = Read-JsonSection -Output $output -Start "status-after" -End "runtime-mode"
$tunnelSection = Read-TextSection -Output $output -Start "tunnel" -End "processes"
$processSection = Read-TextSection -Output $output -Start "processes" -End "embedded-socks"
$socksGate = Read-TextSection -Output $output -Start "socks-gate" -End "stats"

if ($submit.status -eq "failed" -and $submit.error -eq "sms-login-failed") {
  if ($submit.pendingSms -and $submit.pendingSmsExpiresIn -gt 0) {
    throw "SMS code was rejected by aTrust (sdkCode=$($submit.sdkCode)); pending session can still be retried within $($submit.pendingSmsExpiresIn)s"
  }
  throw "SMS code was rejected by aTrust (sdkCode=$($submit.sdkCode)); request a new SMS code"
}

Assert-Text ($submit.status -eq "connected" -or $status.connected) "SMS submission did not produce connected status"
Assert-Text ($status.connected) "helper status after SMS submission is not connected"
Assert-Text ($tunnelSection.Contains("inet ")) "utun7 does not have an IPv4 address"
Assert-Text ($tunnelSection.Contains("utun7")) "utun7 routes were not found"
Assert-Text ($processSection.Contains("aTrustAgent --plugin plugins/aTrustCore")) "connected runtime must keep aTrustCore running"
Assert-Text ($processSection.Contains("aTrustXtunnel-64")) "connected runtime must keep aTrustXtunnel running"
Assert-Text (-not $processSection.Contains("microsocks")) "connected runtime must use the embedded SOCKS listener"
Assert-Text (Test-AtrustGateOpen $socksGate) "connected host SOCKS gate must be open: $socksGate"

Write-Host "aTrust SMS submit and connected validation passed"
