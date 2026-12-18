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
    [string]$IdentityFile,
    [string]$PveHost,
    [string]$Ctid
  )

  $PveHost = First-NonEmpty @($PveHost, $env:ATRUST_LITE_PVE_HOST)
  $Ctid = First-NonEmpty @($Ctid, $env:ATRUST_LITE_PVE_CTID)
  if ([bool]$PveHost -xor [bool]$Ctid) {
    throw "PveHost and Ctid must be provided together (-PveHost / -Ctid or ATRUST_LITE_PVE_HOST / ATRUST_LITE_PVE_CTID)."
  }
  $helperHost = "127.0.0.1"
  if ($PveHost) {
    if ($Ctid -notmatch '\A[1-9][0-9]{2,8}\z') { throw "Invalid PVE Ctid." }
    if ($HostName -and $HostName -notmatch '\A[A-Za-z0-9][A-Za-z0-9.-]*\z') {
      throw "HostName must be the container IPv4 address or hostname."
    }
    $helperHost = $HostName
    $HostName = $PveHost
  } elseif ([string]::IsNullOrWhiteSpace($HostName)) {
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
    User = $User
    Ctid = $Ctid
    HelperHost = $helperHost
  }
}

function Invoke-AtrustLiteRemoteBash {
  param(
    [Parameter(Mandatory = $true)]$Ssh,
    [Parameter(Mandatory = $true)][string]$Script
  )

  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = "ssh"
  $command = if ($Ssh.User -ceq "root") { @("bash") } else { @("sudo", "-n", "bash") }
  $psi.Arguments = (($Ssh.Args + @($Ssh.Remote) + $command) | ForEach-Object { Quote-ProcessArgument $_ }) -join " "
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
  param([Parameter(Mandatory = $true)]$Ssh)
  $template = @'
pve_ctid='__CTID__'
helper_host='__HELPER_HOST__'
if [[ -n "$pve_ctid" && -z "$helper_host" ]]; then
  helper_host="$(pct config "${pve_ctid}" </dev/null | awk -F, '
    /^net[0-9]+:/ && !ip {
      for (i=1; i<=NF; i++) if ($i ~ /^ip=[0-9.]+\//) {
        split($i, a, /[=\/]/); ip=a[2]; break
      }
    }
    END {print ip}')"
  [[ -n "$helper_host" ]] || { echo 'No static container IPv4; pass -HostName.' >&2; exit 1; }
fi
container="${ATRUST_CONTAINER_NAME:-atrust-vpn}"
helper_env="${ATRUST_HELPER_ENV_FILE:-/srv/atrust-vpn/root/.atrust-lite/helper.env}"

atrust_runtime_mode() {
  if [[ -n "$pve_ctid" ]]; then
    echo pve-oci
  elif systemctl is-active --quiet atrust-lite-host.service 2>/dev/null; then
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
  if [[ -n "$pve_ctid" ]]; then
    pct exec "${pve_ctid}" -- /bin/sh -lc "$1" </dev/null || return $?
    return 0
  fi
  local mode pid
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
  local mode pid rss group mem pids threads fds tasks
  mode="$(atrust_runtime_mode)"
  if [[ "${mode}" == "pve-oci" ]]; then
    pid="$(lxc-info -n "${pve_ctid}" -pH)"
    [[ "$pid" =~ ^[1-9][0-9]+$ ]] || { echo 'Cannot resolve container init PID' >&2; return 1; }
    rss="$(awk '/^VmRSS:/ {print $2}' "/proc/$pid/status")"
    if [[ -r "/sys/fs/cgroup/lxc/${pve_ctid}/memory.current" && -r "/sys/fs/cgroup/lxc/${pve_ctid}/pids.current" ]]; then
      group="/lxc/${pve_ctid}"
    else
      group="$(awk -F: '$1 == "0" {print $3}' "/proc/$pid/cgroup")"
    fi
    [[ "$rss" =~ ^[0-9]+$ && "$group" == /* && "$group" != / ]] || return 1
    mem="$(<"/sys/fs/cgroup${group}/memory.current")"
    pids="$(<"/sys/fs/cgroup${group}/pids.current")"
    printf 'mode=pve-oci ctid=%s pid=%s rss_kib=%s mem_current_kib=%s pids_current=%s\n' \
      "$pve_ctid" "$pid" "$rss" "$((mem / 1024))" "$pids"
  elif [[ "${mode}" == "host" ]]; then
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
  if [[ -n "$pve_ctid" ]]; then
    atrust_runtime_cmd '
      set -eu
      state="$(cat /root/.atrust-lite/socks-gate.state)"
      case "$state" in open|closed) ;; *) exit 1 ;; esac
      if iptables -C INPUT ! -i lo -p tcp -m tcp --dport 1080 -j REJECT --reject-with tcp-reset 2>/dev/null; then
        rule=present
      else
        test "$?" = 1 || exit 1
        iptables -S INPUT >/dev/null
        rule=absent
      fi
      echo "mode=pve-oci state=$state rule=$rule input=$rule nat=absent forward=absent jump=absent port=1080 target=none"'
  elif command -v atrust-socks-gate-sync >/dev/null 2>&1; then
    atrust-socks-gate-sync >/dev/null
    atrust-socks-gate-sync status
  else
    echo missing
  fi
}

atrust_helper_token() {
  if [[ -n "$pve_ctid" ]]; then
    atrust_runtime_cmd 'sed -n "s/^[[:space:]]*ATRUST_HELPER_TOKEN[[:space:]]*=//p" /root/.atrust-lite/helper.env' || return $?
  else
    sed -n 's/^[[:space:]]*ATRUST_HELPER_TOKEN[[:space:]]*=//p' "${helper_env}"
  fi
}

atrust_helper_request() {
  local token
  token="$(atrust_helper_token)" || return $?
  # No proxy/redirects or credentials in argv. Python is on the SSH host only.
  ATRUST_HELPER_TOKEN="$token" ATRUST_HELPER_BODY="${3:-}" python3 - "$helper_host" "$1" "$2" "${4:-30}" <<'PY'
import http.client, os, sys
host, method, path, timeout = sys.argv[1:]
tokens = os.environ['ATRUST_HELPER_TOKEN'].splitlines()
token = tokens[-1].strip() if tokens else ''
if len(token) >= 2 and token[0] == token[-1] and token[0] in ('"', "'"):
    token = token[1:-1]
conn = http.client.HTTPConnection(host, 54680, timeout=int(timeout))
conn.request(method, path, os.environ['ATRUST_HELPER_BODY'].encode() or None,
             {'Authorization': 'Bearer ' + token, 'Content-Type': 'application/json'})
response = conn.getresponse()
if response.status != 200:
    sys.exit('helper returned HTTP %d' % response.status)
print(response.read().decode())
PY
}
'@
  return $template.Replace('__CTID__', $Ssh.Ctid).Replace('__HELPER_HOST__', $Ssh.HelperHost)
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

  if ($GateStatus.Contains("mode=host") -or $GateStatus.Contains("mode=pve-oci")) {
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

  if ($GateStatus.Contains("mode=host") -or $GateStatus.Contains("mode=pve-oci")) {
    return $GateStatus.Contains("state=closed") -and
      $GateStatus.Contains("rule=present") -and
      $GateStatus.Contains("input=present")
  }

  return $GateStatus.Contains("state=closed") -and
    $GateStatus.Contains("rule=present") -and
    $GateStatus.Contains("nat=absent") -and
    $GateStatus.Contains("forward=reject")
}
