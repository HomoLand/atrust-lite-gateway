param(
  [string]$HostName = "",
  [string]$User = "",
  [string]$IdentityFile = "",
  [ValidateSet("Any", "Idle", "PendingSms", "Connected")]
  [string]$Expect = "Any"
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
  $HostName = First-NonEmpty @($env:ATRUST_LITE_HOST)
}
if ([string]::IsNullOrWhiteSpace($HostName)) {
  throw "HostName is required. Pass -HostName or set ATRUST_LITE_HOST."
}
if ([string]::IsNullOrWhiteSpace($User)) {
  $User = First-NonEmpty @($env:ATRUST_LITE_SSH_USER)
}
if ([string]::IsNullOrWhiteSpace($User)) {
  $User = "root"
}

if ([string]::IsNullOrWhiteSpace($IdentityFile)) {
  $IdentityFile = First-NonEmpty @($env:ATRUST_LITE_SSH_IDENTITY)
}

$sshArgs = @("-o", "BatchMode=yes", "-o", "ConnectTimeout=10")
if (-not [string]::IsNullOrWhiteSpace($IdentityFile)) {
  $sshArgs += @("-i", $IdentityFile, "-o", "IdentitiesOnly=yes")
}
$remote = "$User@$HostName"

function Invoke-RemoteBash {
  param([Parameter(Mandatory = $true)][string]$Script)

  function Quote-ProcessArgument {
    param([Parameter(Mandatory = $true)][string]$Value)
    '"' + $Value.Replace('"', '\"') + '"'
  }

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

function Convert-StatsMemoryMiB {
  param(
    [Parameter(Mandatory = $true)][string]$Value,
    [Parameter(Mandatory = $true)][string]$Unit
  )
  $number = [double]$Value
  switch ($Unit) {
    "KiB" { return $number / 1024 }
    "MiB" { return $number }
    "GiB" { return $number * 1024 }
    default { throw "unsupported docker stats memory unit: $Unit" }
  }
}

function Read-StatsMeasurement {
  param([Parameter(Mandatory = $true)][string]$StatsSection)

  $statsLine = (($StatsSection -split "`r?`n") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1)
  $pidsMatch = [regex]::Match($statsLine, '\s(\d+)\s*$')
  Assert-Text $pidsMatch.Success "could not parse docker stats PIDs"
  $memoryMatch = [regex]::Match($statsLine, '\s(\d+(?:\.\d+)?)(KiB|MiB|GiB)\s*/')
  Assert-Text $memoryMatch.Success "could not parse docker stats memory"

  [pscustomobject]@{
    Line = $statsLine
    PIDs = [int]$pidsMatch.Groups[1].Value
    MemoryMiB = Convert-StatsMemoryMiB $memoryMatch.Groups[1].Value $memoryMatch.Groups[2].Value
  }
}

$remoteScript = @'
set -euo pipefail

container="${ATRUST_CONTAINER_NAME:-atrust-vpn}"
helper_env="${ATRUST_HELPER_ENV_FILE:-/srv/atrust-vpn/root/.atrust-lite/helper.env}"

echo "== helper-status =="
token="$(awk -F= '/^ATRUST_HELPER_TOKEN=/{print $2}' "${helper_env}")"
curl -fsS -H "Authorization: Bearer ${token}" "http://127.0.0.1:54680/status"
echo

echo "== processes =="
docker exec "${container}" ps -eo pid,ppid,rss,comm,args --sort=-rss | sed -n '1,25p'

echo "== stats =="
docker stats --no-stream --format '{{.Name}} {{.CPUPerc}} {{.MemUsage}} {{.PIDs}}' "${container}"

echo "== runtime-package =="
docker exec "${container}" sh -lc 'test ! -x /usr/bin/microsocks && test ! -x /opt/atrust-lite/microsocks && echo no-microsocks-binary || echo microsocks-binary-present'

echo "== helper-files =="
ls -1 /srv/atrust-vpn/helper

echo "== forbidden-processes =="
docker exec "${container}" pgrep -fa '[s]leep 5|[a]trust-sdk-helper|[a]trust-socks-proxy.py|[m]icrosocks|[p]ython|[x]11vnc|[w]ebsockify|[d]anted|[t]inyproxy|[a]TrustTray' || true

echo "== embedded-socks =="
echo embedded-socks

echo "== socks-gate =="
if command -v atrust-socks-gate-sync >/dev/null 2>&1; then
  atrust-socks-gate-sync >/dev/null
  atrust-socks-gate-sync status
else
  echo missing
fi

echo "== network =="
docker exec "${container}" sh -lc 'test ! -x /usr/bin/microsocks && test ! -x /opt/atrust-lite/microsocks && echo no-external-socks-binary'
'@

$output = Invoke-RemoteBash $remoteScript
Write-Output $output

$statusMatch = [regex]::Match($output, '(?s)== helper-status ==\s*(\{.*?\})\s*== processes ==')
Assert-Text $statusMatch.Success "could not parse helper status from live check output"
$status = $statusMatch.Groups[1].Value | ConvertFrom-Json

$processSection = [regex]::Match($output, '(?s)== processes ==\s*(.*?)== stats ==').Groups[1].Value
$statsSection = [regex]::Match($output, '(?s)== stats ==\s*(.*?)== runtime-package ==').Groups[1].Value
$helperFiles = [regex]::Match($output, '(?s)== helper-files ==\s*(.*?)== forbidden-processes ==').Groups[1].Value
$forbiddenProcesses = [regex]::Match($output, '(?s)== forbidden-processes ==\s*(.*?)== embedded-socks ==').Groups[1].Value.Trim()
$socksGate = [regex]::Match($output, '(?s)== socks-gate ==\s*(.*?)== network ==').Groups[1].Value.Trim()

Assert-Text ($output.Contains("no-microsocks-binary")) "container must not have an external microsocks binary"
Assert-Text ($output.Contains("no-external-socks-binary")) "container must use the embedded Rust SOCKS listener"
Assert-Text (-not $helperFiles.Contains("atrust-sdk-helper")) "runtime helper directory must not contain C helper binaries or source"
Assert-Text (-not $helperFiles.Contains("atrust-sdk-helper.py")) "runtime helper directory must not contain the legacy Python helper"
Assert-Text (-not $helperFiles.Contains("atrust-socks-proxy.py")) "runtime helper directory must not contain the legacy Python SOCKS proxy"
Assert-Text ([string]::IsNullOrWhiteSpace($forbiddenProcesses)) "forbidden legacy or polling processes are running: $forbiddenProcesses"
Assert-Text (-not $socksGate.Contains("missing")) "host SOCKS gate sync script is not installed"

switch ($Expect) {
  "Idle" {
    Assert-Text (-not $status.connected) "expected disconnected idle status"
    Assert-Text (-not $status.pendingSms) "idle status must not be pending SMS"
    Assert-Text ($status.sdkCode -eq 0) "idle status must not initialize the SDK"
    Assert-Text (-not $processSection.Contains("aTrustAgent --plugin plugins/aTrustCore")) "idle runtime must not run aTrustCore"
    Assert-Text (-not $processSection.Contains("aTrustXtunnel-64")) "idle runtime must not run aTrustXtunnel"
    Assert-Text (-not $processSection.Contains("microsocks")) "idle runtime must not run an external SOCKS process"
    Assert-Text ($socksGate.Contains("state=closed") -and $socksGate.Contains("rule=present") -and $socksGate.Contains("nat=absent") -and $socksGate.Contains("forward=reject")) "idle host SOCKS gate must be closed with reject rule present and DNAT absent: $socksGate"
    $stats = Read-StatsMeasurement $statsSection
    if ($stats.PIDs -gt 32 -or $stats.MemoryMiB -gt 32) {
      $settled = Invoke-RemoteBash @'
set -euo pipefail
container="${ATRUST_CONTAINER_NAME:-atrust-vpn}"
sleep 25
echo "== processes-settled =="
docker exec "${container}" ps -eo pid,ppid,rss,comm,args --sort=-rss | sed -n '1,25p'
echo "== stats-settled =="
docker stats --no-stream --format '{{.Name}} {{.CPUPerc}} {{.MemUsage}} {{.PIDs}}' "${container}"
echo "== embedded-socks-settled =="
echo embedded-socks
echo "== socks-gate-settled =="
atrust-socks-gate-sync >/dev/null
atrust-socks-gate-sync status
'@
      Write-Output $settled
      $processSection = [regex]::Match($settled, '(?s)== processes-settled ==\s*(.*?)== stats-settled ==').Groups[1].Value
      $statsSection = [regex]::Match($settled, '(?s)== stats-settled ==\s*(.*?)== embedded-socks-settled ==').Groups[1].Value
      $socksGate = [regex]::Match($settled, '(?s)== socks-gate-settled ==\s*(.*)$').Groups[1].Value.Trim()
      Assert-Text (-not $processSection.Contains("aTrustAgent --plugin plugins/aTrustCore")) "settled idle runtime must not run aTrustCore"
      Assert-Text (-not $processSection.Contains("aTrustXtunnel-64")) "settled idle runtime must not run aTrustXtunnel"
      Assert-Text (-not $processSection.Contains("microsocks")) "settled idle runtime must not run an external SOCKS process"
      Assert-Text ($socksGate.Contains("state=closed") -and $socksGate.Contains("rule=present") -and $socksGate.Contains("nat=absent") -and $socksGate.Contains("forward=reject")) "settled idle host SOCKS gate must be closed with reject rule present and DNAT absent: $socksGate"
      $stats = Read-StatsMeasurement $statsSection
    }
    Assert-Text ($stats.PIDs -le 32) "idle runtime must stay at or below 32 docker PIDs"
    Assert-Text ($stats.MemoryMiB -le 32) "idle runtime must stay at or below 32MiB"
  }
  "PendingSms" {
    Assert-Text (-not $status.connected) "pending SMS status must not report connected"
    Assert-Text ($status.pendingSms) "expected pendingSms=true"
    Assert-Text ($status.pendingSmsExpiresIn -gt 0) "pending SMS status must report a positive TTL"
    Assert-Text ($processSection.Contains("aTrustAgent --plugin plugins/aTrustCore")) "pending SMS should keep aTrustCore running"
    Assert-Text (-not $processSection.Contains("aTrustXtunnel-64")) "pending SMS should not start aTrustXtunnel before SMS succeeds"
    Assert-Text (-not $processSection.Contains("microsocks")) "pending SMS should not run an external SOCKS process"
    Assert-Text ($socksGate.Contains("state=closed") -and $socksGate.Contains("rule=present") -and $socksGate.Contains("nat=absent") -and $socksGate.Contains("forward=reject")) "pending SMS host SOCKS gate must stay closed with DNAT absent: $socksGate"
  }
  "Connected" {
    Assert-Text ($status.connected) "expected connected=true"
    Assert-Text ($processSection.Contains("aTrustAgent --plugin plugins/aTrustCore")) "connected runtime should have aTrustCore running"
    Assert-Text ($processSection.Contains("aTrustXtunnel-64")) "connected runtime should have aTrustXtunnel running"
    Assert-Text (-not $processSection.Contains("microsocks")) "connected runtime should use the embedded SOCKS listener, not an external SOCKS process"
    Assert-Text ($socksGate.Contains("state=open") -and $socksGate.Contains("rule=absent") -and $socksGate.Contains("nat=present") -and $socksGate.Contains("forward=present")) "connected host SOCKS gate must be open with DNAT and forward present: $socksGate"
  }
}

Write-Host "aTrust live lite check passed ($Expect)"
