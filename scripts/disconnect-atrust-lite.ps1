param(
  [string]$HostName = "",
  [string]$User = "",
  [string]$IdentityFile = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "atrust-lite-ops-common.ps1")

$ssh = Resolve-AtrustLiteSsh -HostName $HostName -User $User -IdentityFile $IdentityFile
$prelude = Get-AtrustLiteRemotePrelude

$remoteScript = @"
set -euo pipefail
$prelude

token="`$(atrust_helper_token)"
export ATRUST_HELPER_TOKEN="`${token}"

echo "== disconnect-response =="
python3 - <<'PY'
from urllib.request import Request, urlopen
import os
req = Request(
    "http://127.0.0.1:54680/disconnect",
    data=b"{}",
    method="POST",
    headers={
        "Authorization": "Bearer " + os.environ["ATRUST_HELPER_TOKEN"],
        "Content-Type": "application/json",
    },
)
with urlopen(req, timeout=90) as resp:
    print(resp.read().decode())
PY

echo "== status-after =="
python3 - <<'PY'
from urllib.request import Request, urlopen
import os
req = Request(
    "http://127.0.0.1:54680/status",
    headers={"Authorization": "Bearer " + os.environ["ATRUST_HELPER_TOKEN"]},
)
with urlopen(req, timeout=30) as resp:
    print(resp.read().decode())
PY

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
