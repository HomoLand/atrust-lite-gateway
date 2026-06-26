param(
  [Parameter(Mandatory = $true)]
  [ValidatePattern("^[0-9]{4,8}$")]
  [string]$SmsCode,
  [string]$HostName = "",
  [string]$User = "",
  [string]$IdentityFile = ""
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "atrust-lite-ops-common.ps1")

$ssh = Resolve-AtrustLiteSsh -HostName $HostName -User $User -IdentityFile $IdentityFile
$prelude = Get-AtrustLiteRemotePrelude
$escapedSms = $SmsCode.Replace("'", "'\''")

$remoteScript = @"
set -euo pipefail
$prelude

export ATRUST_SMS_CODE='$escapedSms'
token="`$(atrust_helper_token)"
export ATRUST_HELPER_TOKEN="`${token}"
export ATRUST_HELPER_BODY="`$(python3 - <<'PY'
import json
import os
print(json.dumps({"smsCode": os.environ["ATRUST_SMS_CODE"]}))
PY
)"

echo "== submit-response =="
python3 - <<'PY'
from urllib.request import Request, urlopen
import os
req = Request(
    "http://127.0.0.1:54680/submit-sms",
    data=os.environ["ATRUST_HELPER_BODY"].encode(),
    method="POST",
    headers={
        "Authorization": "Bearer " + os.environ["ATRUST_HELPER_TOKEN"],
        "Content-Type": "application/json",
    },
)
with urlopen(req, timeout=120) as resp:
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
