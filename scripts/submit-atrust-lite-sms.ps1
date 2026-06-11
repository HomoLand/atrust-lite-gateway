param(
  [Parameter(Mandatory = $true)]
  [ValidatePattern("^[0-9]{4,8}$")]
  [string]$SmsCode,
  [string]$HostName = "",
  [string]$User = "",
  [string]$IdentityFile = ""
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

if ([string]::IsNullOrWhiteSpace($IdentityFile)) {
  $IdentityFile = First-NonEmpty @($env:ATRUST_LITE_SSH_IDENTITY, $env:HOMOSHELL_ATRUST_SSH_IDENTITY)
}

$sshArgs = @("-o", "BatchMode=yes", "-o", "ConnectTimeout=10")
if (-not [string]::IsNullOrWhiteSpace($IdentityFile)) {
  $sshArgs += @("-i", $IdentityFile, "-o", "IdentitiesOnly=yes")
}
$remote = "$User@$HostName"

function Quote-ProcessArgument {
  param([Parameter(Mandatory = $true)][string]$Value)
  '"' + $Value.Replace('"', '\"') + '"'
}

function Invoke-RemoteBash {
  param([Parameter(Mandatory = $true)][string]$Script)

  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = "ssh"
  $psi.Arguments = (($sshArgs + @($remote, "sudo", "-n", "bash")) | ForEach-Object { Quote-ProcessArgument $_ }) -join " "
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.UseShellExecute = $false

  $process = [System.Diagnostics.Process]::new()
  $process.StartInfo = $psi
  if (-not $process.Start()) {
    throw "failed to start ssh"
  }
  $process.StandardInput.NewLine = "`n"
  $process.StandardInput.Write($Script.Replace("`r`n", "`n"))
  $process.StandardInput.Close()
  $stdout = $process.StandardOutput.ReadToEnd()
  $stderr = $process.StandardError.ReadToEnd()
  $process.WaitForExit()

  if ($process.ExitCode -ne 0) {
    throw "remote bash failed with exit code $($process.ExitCode): $stderr$stdout"
  }
  return $stdout
}

function Assert-Text {
  param(
    [Parameter(Mandatory = $true)][bool]$Condition,
    [Parameter(Mandatory = $true)][string]$Message
  )
  if (-not $Condition) {
    throw $Message
  }
}

$escapedSms = $SmsCode.Replace("'", "'\''")
$remoteScript = @"
set -euo pipefail

container="`${ATRUST_CONTAINER_NAME:-atrust-vpn}"
helper_env="`${ATRUST_HELPER_ENV_FILE:-/srv/atrust-vpn/root/.atrust-lite/helper.env}"
export ATRUST_SMS_CODE='$escapedSms'

token="`$(awk -F= '/^ATRUST_HELPER_TOKEN=/{print `$2}' "`${helper_env}")"
export ATRUST_HELPER_TOKEN="`${token}"
export ATRUST_HELPER_PATH="/submit-sms"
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

echo "== tunnel =="
docker exec "`${container}" sh -lc 'ip -4 addr show dev utun7; ip -4 route show dev utun7 | sed -n "1,40p"'

echo "== processes =="
docker exec "`${container}" ps -eo pid,ppid,rss,comm,args --sort=-rss | sed -n '1,25p'

echo "== socks-processes =="
docker exec "`${container}" pgrep -fa '/opt/atrust-lite/microsocks' || true

echo "== socks-gate =="
atrust-socks-gate-sync >/dev/null
atrust-socks-gate-sync status

echo "== stats =="
docker stats --no-stream --format '{{.Name}} {{.CPUPerc}} {{.MemUsage}} {{.PIDs}}' "`${container}"
"@

$output = Invoke-RemoteBash $remoteScript
Write-Output $output

$submitMatch = [regex]::Match($output, '(?s)== submit-response ==\s*(\{.*?\})\s*== status-after ==')
Assert-Text $submitMatch.Success "could not parse submit-sms response"
$submit = $submitMatch.Groups[1].Value | ConvertFrom-Json

$statusMatch = [regex]::Match($output, '(?s)== status-after ==\s*(\{.*?\})\s*== tunnel ==')
Assert-Text $statusMatch.Success "could not parse helper status after SMS submission"
$status = $statusMatch.Groups[1].Value | ConvertFrom-Json

$tunnelSection = [regex]::Match($output, '(?s)== tunnel ==\s*(.*?)== processes ==').Groups[1].Value
$processSection = [regex]::Match($output, '(?s)== processes ==\s*(.*?)== socks-processes ==').Groups[1].Value
$socksProcesses = [regex]::Match($output, '(?s)== socks-processes ==\s*(.*?)== socks-gate ==').Groups[1].Value.Trim()
$socksGate = [regex]::Match($output, '(?s)== socks-gate ==\s*(.*?)== stats ==').Groups[1].Value.Trim()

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
Assert-Text ($processSection.Contains("/opt/atrust-lite/microsocks")) "connected runtime must keep SOCKS proxy running"
Assert-Text (-not [string]::IsNullOrWhiteSpace($socksProcesses)) "connected runtime must have a SOCKS process"
Assert-Text ($socksGate.Contains("state=open") -and $socksGate.Contains("rule=absent") -and $socksGate.Contains("nat=present") -and $socksGate.Contains("forward=present")) "connected host SOCKS gate must be open with DNAT and forward present: $socksGate"

Write-Host "aTrust SMS submit and connected validation passed"
