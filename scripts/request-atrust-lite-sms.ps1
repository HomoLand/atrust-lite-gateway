param(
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

$remoteScript = @'
set -euo pipefail

container="${ATRUST_CONTAINER_NAME:-atrust-vpn}"
helper_env="${ATRUST_HELPER_ENV_FILE:-/srv/atrust-vpn/root/.atrust-lite/helper.env}"
token="$(awk -F= '/^ATRUST_HELPER_TOKEN=/{print $2}' "${helper_env}")"
export ATRUST_HELPER_TOKEN="${token}"

echo "== connect-response =="
python3 - <<'PY'
from urllib.request import Request, urlopen
import os
req = Request(
    "http://127.0.0.1:54680/connect",
    data=b"{}",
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

echo "== processes =="
docker exec "${container}" ps -eo pid,ppid,rss,comm,args --sort=-rss | sed -n '1,25p'

echo "== socks-processes =="
docker exec "${container}" pgrep -fa '/opt/atrust-lite/microsocks' || true

echo "== socks-gate =="
atrust-socks-gate-sync >/dev/null
atrust-socks-gate-sync status

echo "== stats =="
docker stats --no-stream --format '{{.Name}} {{.CPUPerc}} {{.MemUsage}} {{.PIDs}}' "${container}"
'@

$output = Invoke-RemoteBash $remoteScript
Write-Output $output

$connectMatch = [regex]::Match($output, '(?s)== connect-response ==\s*(\{.*?\})\s*== status-after ==')
Assert-Text $connectMatch.Success "could not parse connect response"
$connect = $connectMatch.Groups[1].Value | ConvertFrom-Json

$statusMatch = [regex]::Match($output, '(?s)== status-after ==\s*(\{.*?\})\s*== processes ==')
Assert-Text $statusMatch.Success "could not parse helper status after connect"
$status = $statusMatch.Groups[1].Value | ConvertFrom-Json

$processSection = [regex]::Match($output, '(?s)== processes ==\s*(.*?)== socks-processes ==').Groups[1].Value
$socksProcesses = [regex]::Match($output, '(?s)== socks-processes ==\s*(.*?)== socks-gate ==').Groups[1].Value.Trim()
$socksGate = [regex]::Match($output, '(?s)== socks-gate ==\s*(.*?)== stats ==').Groups[1].Value.Trim()

if ($connect.status -eq "connected" -or $status.connected) {
  Assert-Text ($processSection.Contains("aTrustAgent --plugin plugins/aTrustCore")) "connected runtime should have aTrustCore running"
  Assert-Text (-not [string]::IsNullOrWhiteSpace($socksProcesses)) "connected runtime should have a SOCKS process"
  Assert-Text ($socksGate.Contains("state=open") -and $socksGate.Contains("rule=absent") -and $socksGate.Contains("nat=present") -and $socksGate.Contains("forward=present")) "connected host SOCKS gate should be open: $socksGate"
  Write-Host "aTrust already connected"
  exit 0
}

Assert-Text ($connect.status -eq "sms_required") "connect did not request SMS verification"
Assert-Text ($status.pendingSms) "helper status did not enter pendingSms after connect"
Assert-Text ($status.pendingSmsExpiresIn -gt 0) "helper status did not report a positive pending SMS TTL"
Assert-Text ($processSection.Contains("aTrustAgent --plugin plugins/aTrustCore")) "pending SMS should keep aTrustCore running"
Assert-Text (-not $processSection.Contains("aTrustXtunnel-64")) "pending SMS should not start aTrustXtunnel before SMS succeeds"
Assert-Text (-not $processSection.Contains("/opt/atrust-lite/microsocks")) "pending SMS should keep SOCKS closed before tunnel connection"
Assert-Text ([string]::IsNullOrWhiteSpace($socksProcesses)) "pending SMS should not have a SOCKS process: $socksProcesses"
Assert-Text ($socksGate.Contains("state=closed") -and $socksGate.Contains("rule=present") -and $socksGate.Contains("nat=absent") -and $socksGate.Contains("forward=reject")) "pending SMS host SOCKS gate should be closed: $socksGate"

if ($connect.message -eq "SMS verification code already pending") {
  Write-Host "aTrust SMS already pending; submit the received code within $($status.pendingSmsExpiresIn)s"
} else {
  Write-Host "aTrust SMS requested; submit the received code within $($status.pendingSmsExpiresIn)s"
}
