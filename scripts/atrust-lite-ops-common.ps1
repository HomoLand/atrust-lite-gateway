function First-NonEmpty {
  param([string[]]$Values)
  foreach ($value in $Values) {
    if (-not [string]::IsNullOrWhiteSpace($value)) {
      return $value
    }
  }
  return ""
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

function Quote-ProcessArgument {
  param([Parameter(Mandatory = $true)][string]$Value)
  '"' + $Value.Replace('"', '\"') + '"'
}

function Resolve-AtrustLiteSsh {
  param(
    [string]$HostName,
    [string]$User,
    [string]$IdentityFile
  )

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
    $sshArgs += @("-o", "IdentityAgent=none", "-i", $IdentityFile, "-o", "IdentitiesOnly=yes")
  }

  [pscustomobject]@{
    Remote = "$User@$HostName"
    Args = $sshArgs
  }
}

function Invoke-AtrustLiteRemoteBash {
  param(
    [Parameter(Mandatory = $true)]$Ssh,
    [Parameter(Mandatory = $true)][string]$Script
  )

  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = "ssh"
  $psi.Arguments = (($Ssh.Args + @($Ssh.Remote, "sudo", "-n", "bash")) | ForEach-Object { Quote-ProcessArgument $_ }) -join " "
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

function Get-AtrustLiteRemotePrelude {
  @'
container="${ATRUST_CONTAINER_NAME:-atrust-vpn}"
helper_env="${ATRUST_HELPER_ENV_FILE:-/srv/atrust-vpn/root/.atrust-lite/helper.env}"

atrust_runtime_mode() {
  if systemctl is-active --quiet atrust-lite-host.service 2>/dev/null; then
    echo host
  elif systemctl is-active --quiet docker.service 2>/dev/null &&
    command -v docker >/dev/null 2>&1 &&
    docker inspect "${container}" >/dev/null 2>&1; then
    echo docker
  else
    echo unknown
  fi
}

atrust_host_pid() {
  systemctl show -p MainPID --value atrust-lite-host.service 2>/dev/null || true
}

atrust_runtime_cmd() {
  mode="$(atrust_runtime_mode)"
  if [[ "${mode}" == "host" ]]; then
    pid="$(atrust_host_pid)"
    if [[ -n "${pid}" && "${pid}" != "0" ]]; then
      nsenter -t "${pid}" -m -p -- /bin/sh -lc "$1"
      return
    fi
  elif [[ "${mode}" == "docker" ]]; then
    docker exec "${container}" sh -lc "$1"
    return
  fi
  sh -lc "$1"
}

atrust_runtime_ps() {
  atrust_runtime_cmd 'ps -eo pid,ppid,rss,comm,args --sort=-rss | sed -n "1,30p"'
}

atrust_runtime_stats() {
  mode="$(atrust_runtime_mode)"
  if [[ "${mode}" == "host" ]]; then
    pid="$(atrust_host_pid)"
    rss="$(ps -o rss= -p "${pid}" 2>/dev/null | awk "{print \$1}")"
    threads="$(ls "/proc/${pid}/task" 2>/dev/null | wc -l)"
    fds="$(ls "/proc/${pid}/fd" 2>/dev/null | wc -l)"
    tasks="$(systemctl show atrust-lite-host.service -p TasksCurrent --value 2>/dev/null || true)"
    printf 'mode=host pid=%s rss_kib=%s threads=%s fds=%s tasks=%s\n' "${pid}" "${rss:-0}" "${threads:-0}" "${fds:-0}" "${tasks:-0}"
  elif [[ "${mode}" == "docker" ]]; then
    docker stats --no-stream --format '{{.Name}} {{.CPUPerc}} {{.MemUsage}} {{.PIDs}}' "${container}"
  else
    echo "mode=unknown"
  fi
}

atrust_no_external_socks_binary() {
  atrust_runtime_cmd 'test ! -x /usr/bin/microsocks && test ! -x /opt/atrust-lite/microsocks && echo no-external-socks-binary || echo external-socks-binary-present'
}

atrust_forbidden_processes() {
  atrust_runtime_cmd 'pgrep -fa "[a]trust-sdk-helper|[a]trust-socks-proxy.py|[m]icrosocks|[x]11vnc|[w]ebsockify|[d]anted|[t]inyproxy|[a]TrustTray" || true'
}

atrust_socks_gate_status() {
  if command -v atrust-socks-gate-sync >/dev/null 2>&1; then
    atrust-socks-gate-sync >/dev/null
    atrust-socks-gate-sync status
  else
    echo missing
  fi
}

atrust_helper_token() {
  awk -F= '/^ATRUST_HELPER_TOKEN=/{print $2}' "${helper_env}"
}
'@
}

function Read-JsonSection {
  param(
    [Parameter(Mandatory = $true)][string]$Output,
    [Parameter(Mandatory = $true)][string]$Start,
    [Parameter(Mandatory = $true)][string]$End
  )

  $pattern = '(?s)== ' + [regex]::Escape($Start) + ' ==\s*(\{.*?\})\s*== ' + [regex]::Escape($End) + ' =='
  $match = [regex]::Match($Output, $pattern)
  Assert-Text $match.Success "could not parse $Start JSON section"
  return ($match.Groups[1].Value | ConvertFrom-Json)
}

function Read-TextSection {
  param(
    [Parameter(Mandatory = $true)][string]$Output,
    [Parameter(Mandatory = $true)][string]$Start,
    [Parameter(Mandatory = $true)][string]$End
  )

  $pattern = '(?s)== ' + [regex]::Escape($Start) + ' ==\s*(.*?)== ' + [regex]::Escape($End) + ' =='
  $match = [regex]::Match($Output, $pattern)
  Assert-Text $match.Success "could not parse $Start section"
  return $match.Groups[1].Value.Trim()
}

function Test-AtrustGateOpen {
  param([Parameter(Mandatory = $true)][string]$GateStatus)

  if ($GateStatus.Contains("mode=host")) {
    return $GateStatus.Contains("state=open") -and
      $GateStatus.Contains("rule=absent") -and
      $GateStatus.Contains("input=absent")
  }

  return $GateStatus.Contains("state=open") -and
    $GateStatus.Contains("rule=absent") -and
    $GateStatus.Contains("nat=present") -and
    $GateStatus.Contains("forward=present")
}

function Test-AtrustGateClosed {
  param([Parameter(Mandatory = $true)][string]$GateStatus)

  if ($GateStatus.Contains("mode=host")) {
    return $GateStatus.Contains("state=closed") -and
      $GateStatus.Contains("rule=present") -and
      $GateStatus.Contains("input=present")
  }

  return $GateStatus.Contains("state=closed") -and
    $GateStatus.Contains("rule=present") -and
    $GateStatus.Contains("nat=absent") -and
    $GateStatus.Contains("forward=reject")
}
