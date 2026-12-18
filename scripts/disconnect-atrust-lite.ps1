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

echo "== disconnect-response =="
atrust_helper_request POST /disconnect '{}' 90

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

echo "== runtime-package =="
atrust_no_external_socks_binary
"@

$output = Invoke-AtrustLiteRemoteBash -Ssh $ssh -Script $remoteScript
Write-Output $output

$disconnect = Read-JsonSection -Output $output -Start "disconnect-response" -End "status-after"
$status = Read-JsonSection -Output $output -Start "status-after" -End "runtime-mode"
$processSection = Read-TextSection -Output $output -Start "processes" -End "embedded-socks"
$socksGate = Read-TextSection -Output $output -Start "socks-gate" -End "stats"

Assert-Text ($disconnect.status -eq "disconnected") "disconnect did not return disconnected status"
Assert-Text (-not $status.connected) "helper status after disconnect is still connected"
Assert-Text (-not $status.pendingSms) "helper status after disconnect is still pending SMS"
Assert-Text (-not $processSection.Contains("aTrustAgent --plugin plugins/aTrustCore")) "disconnect must stop aTrustCore"
Assert-Text (-not $processSection.Contains("aTrustXtunnel-64")) "disconnect must stop aTrustXtunnel"
Assert-Text (-not $processSection.Contains("microsocks")) "disconnect must not leave an external SOCKS process"
Assert-Text (Test-AtrustGateClosed $socksGate) "disconnect must close the host SOCKS gate: $socksGate"
Assert-Text ($output.Contains("no-external-socks-binary")) "runtime must use the embedded SOCKS listener"

Write-Host "aTrust disconnected and idle validation passed"
