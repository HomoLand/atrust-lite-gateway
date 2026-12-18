param(
  [string]$HostName = "",
  [string]$User = "",
  [string]$IdentityFile = "",
  [ValidateSet("Any", "Idle", "PendingSms", "Connected")]
  [string]$Expect = "Any",
  [string]$PveHost = "",
  [string]$Ctid = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "atrust-lite-ops-common.ps1")

$ssh = Resolve-AtrustLiteSsh -HostName $HostName -User $User -IdentityFile $IdentityFile -PveHost $PveHost -Ctid $Ctid
$prelude = Get-AtrustLiteRemotePrelude -Ssh $ssh
$statusRequest = if ($Expect -eq "Connected") {
  "atrust_helper_request GET /status?refresh=1"
} else {
  "atrust_helper_request GET /status"
}

$remoteScript = @"
set -euo pipefail
$prelude

echo "== helper-status =="
$statusRequest

echo "== runtime-mode =="
atrust_runtime_mode

echo "== processes =="
atrust_runtime_ps

echo "== stats =="
atrust_runtime_stats

echo "== runtime-package =="
atrust_no_external_socks_binary

echo "== helper-files =="
if [[ -n "`$pve_ctid" ]]; then
  atrust_runtime_cmd 'echo /opt/atrust-lite/*'
else
  ls -1 /srv/atrust-vpn/helper 2>/dev/null || true
fi

echo "== forbidden-processes =="
atrust_forbidden_processes

echo "== embedded-socks =="
echo embedded-socks

echo "== socks-gate =="
atrust_socks_gate_status

echo "== network =="
atrust_no_external_socks_binary
"@

$output = Invoke-AtrustLiteRemoteBash -Ssh $ssh -Script $remoteScript
Write-Output $output

$status = Read-JsonSection -Output $output -Start "helper-status" -End "runtime-mode"
$runtimeMode = Read-TextSection -Output $output -Start "runtime-mode" -End "processes"
$processSection = Read-TextSection -Output $output -Start "processes" -End "stats"
$statsSection = Read-TextSection -Output $output -Start "stats" -End "runtime-package"
$helperFiles = Read-TextSection -Output $output -Start "helper-files" -End "forbidden-processes"
$forbiddenProcesses = Read-TextSection -Output $output -Start "forbidden-processes" -End "embedded-socks"
$socksGate = Read-TextSection -Output $output -Start "socks-gate" -End "network"

Assert-Text ($runtimeMode -in @("host", "docker", "pve-oci")) "unsupported runtime mode: $runtimeMode"
Assert-Text ($output.Contains("no-external-socks-binary")) "runtime must use the embedded Rust SOCKS listener"
Assert-Text (-not $helperFiles.Contains("atrust-sdk-helper")) "runtime helper directory must not contain C helper binaries or source"
Assert-Text (-not $helperFiles.Contains("atrust-sdk-helper.py")) "runtime helper directory must not contain the legacy Python helper"
Assert-Text (-not $helperFiles.Contains("atrust-socks-proxy.py")) "runtime helper directory must not contain the legacy Python SOCKS proxy"
Assert-Text ([string]::IsNullOrWhiteSpace($forbiddenProcesses)) "forbidden legacy processes are running: $forbiddenProcesses"
Assert-Text (-not $socksGate.Contains("missing")) "host SOCKS gate sync script is not installed"

switch ($Expect) {
  "Idle" {
    Assert-Text (-not $status.connected) "expected disconnected idle status"
    Assert-Text (-not $status.pendingSms) "idle status must not be pending SMS"
    Assert-Text ($status.sdkCode -eq 0) "idle status must not initialize the SDK"
    Assert-Text (-not $processSection.Contains("aTrustAgent --plugin plugins/aTrustCore")) "idle runtime must not run aTrustCore"
    Assert-Text (-not $processSection.Contains("aTrustXtunnel-64")) "idle runtime must not run aTrustXtunnel"
    Assert-Text (-not $processSection.Contains("microsocks")) "idle runtime must not run an external SOCKS process"
    Assert-Text (Test-AtrustGateClosed $socksGate) "idle host SOCKS gate must be closed: $socksGate"
    if ($runtimeMode -in @("host", "pve-oci")) {
      $rssMatch = [regex]::Match($statsSection, 'rss_kib=(\d+)')
      Assert-Text $rssMatch.Success "could not parse host RSS stats"
      Assert-Text (([int]$rssMatch.Groups[1].Value) -le 32768) "idle host supervisor RSS must stay at or below 32MiB"
    }
  }
  "PendingSms" {
    Assert-Text (-not $status.connected) "pending SMS status must not report connected"
    Assert-Text ($status.pendingSms) "expected pendingSms=true"
    Assert-Text ($status.pendingSmsExpiresIn -gt 0) "pending SMS status must report a positive TTL"
    Assert-Text ($processSection.Contains("aTrustAgent --plugin plugins/aTrustCore")) "pending SMS should keep aTrustCore running"
    Assert-Text (-not $processSection.Contains("aTrustXtunnel-64")) "pending SMS should not start aTrustXtunnel before SMS succeeds"
    Assert-Text (-not $processSection.Contains("microsocks")) "pending SMS should not run an external SOCKS process"
    Assert-Text (Test-AtrustGateClosed $socksGate) "pending SMS host SOCKS gate must stay closed: $socksGate"
  }
  "Connected" {
    Assert-Text ($status.connected) "expected connected=true"
    if ($status.PSObject.Properties.Name -contains "dataPlane" -and $status.dataPlane.enabled) {
      Assert-Text ($status.dataPlane.status -eq "healthy") "expected healthy data plane, got $($status.dataPlane.status): $($status.dataPlane.lastError)"
      Assert-Text ($status.dataPlane.lastOk -gt 0) "connected data plane must report lastOk"
    }
    Assert-Text ($processSection.Contains("aTrustAgent --plugin plugins/aTrustCore")) "connected runtime should have aTrustCore running"
    Assert-Text ($processSection.Contains("aTrustXtunnel-64")) "connected runtime should have aTrustXtunnel running"
    Assert-Text (-not $processSection.Contains("microsocks")) "connected runtime should use the embedded SOCKS listener, not an external SOCKS process"
    Assert-Text (Test-AtrustGateOpen $socksGate) "connected host SOCKS gate must be open: $socksGate"
  }
}

Write-Host "aTrust live lite check passed ($Expect, $runtimeMode)"
