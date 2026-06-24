param(
  [string]$HostName = "",
  [string]$User = "",
  [string]$IdentityFile = "",
  [ValidateSet("scratch", "slim")]
  [string]$Flavor = "scratch",
  [string]$SourceImage = "hagb/docker-atrust:latest",
  [string]$TargetImage = "",
  [switch]$NoVerify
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

function ConvertTo-ShellLiteral {
  param([Parameter(Mandatory = $true)][string]$Value)
  if ($Value.Contains("'")) {
    throw "single quotes are not supported in shell arguments: $Value"
  }
  return "'$Value'"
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

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot "..")
$dockerfileName = if ($Flavor -eq "scratch") { "Dockerfile.scratch" } else { "Dockerfile.slim" }
$dockerfile = Join-Path $repoRoot "scripts\$dockerfileName"
if ([string]::IsNullOrWhiteSpace($TargetImage)) {
  $TargetImage = "atrust-lite-runtime:$Flavor"
}
$remote = "$User@$HostName"
$sshOptions = @("-o", "BatchMode=yes", "-o", "ConnectTimeout=10")
if (-not [string]::IsNullOrWhiteSpace($IdentityFile)) {
  $sshOptions += @("-i", $IdentityFile, "-o", "IdentitiesOnly=yes")
}

$remoteDockerfile = "/tmp/atrust-lite-$Flavor-Dockerfile"
& scp @sshOptions $dockerfile "${remote}:${remoteDockerfile}"
if ($LASTEXITCODE -ne 0) {
  throw "failed to copy $dockerfileName to $remote"
}

$sourceImageLiteral = ConvertTo-ShellLiteral $SourceImage
$targetImageLiteral = ConvertTo-ShellLiteral $TargetImage
$flavorLiteral = ConvertTo-ShellLiteral $Flavor
$verify = if ($NoVerify) { "0" } else { "1" }

$remoteScript = @"
set -euo pipefail

source_image=${sourceImageLiteral}
target_image=${targetImageLiteral}
flavor=${flavorLiteral}
dockerfile=${remoteDockerfile}
verify=${verify}

if docker info >/dev/null 2>&1; then
  docker_cmd=(docker)
else
  docker_cmd=(sudo -n docker)
fi

"`${docker_cmd[@]}" build --pull=false \
  --build-arg "ATRUST_SOURCE_IMAGE=`${source_image}" \
  -t "`${target_image}" \
  -f "`${dockerfile}" \
  /tmp

if [[ "`${verify}" == "1" ]]; then
  if [[ "`${flavor}" == "scratch" ]]; then
    "`${docker_cmd[@]}" run --rm --entrypoint /bin/sh "`${target_image}" -c '
      set -eu
      test -x /bin/sh
      test -x /usr/bin/awk
      test -x /usr/bin/basename
      test -x /usr/bin/cat
      test -x /usr/bin/chmod
      test -x /usr/bin/cp
      test -x /usr/bin/date
      test -x /usr/bin/dirname
      test -x /usr/bin/dpkg-query
      test -x /usr/bin/env
      test -x /usr/bin/expr
      test -x /usr/bin/getent
      test -x /usr/bin/grep
      test -x /usr/bin/head
      test -x /usr/bin/id
      test -x /usr/bin/kill
      test -x /usr/bin/ln
      test -x /usr/bin/mkdir
      test -x /usr/bin/mktemp
      test -x /usr/bin/pkill
      test -x /usr/bin/pgrep
      test -x /usr/bin/ps
      test -x /usr/bin/readlink
      test -x /usr/bin/rm
      test -x /usr/bin/sed
      test -x /usr/bin/sleep
      test -x /usr/bin/sort
      test -x /usr/bin/stat
      test -x /usr/bin/tail
      test -x /usr/bin/touch
      test -x /usr/bin/tr
      test -x /usr/bin/true
      test -x /usr/bin/uname
      test -x /usr/bin/wc
      test -x /usr/bin/xargs
      test -x /usr/sbin/ip
      test -x /usr/sbin/sysctl
      test -x /usr/sbin/sysctl.real
      test -x /usr/sbin/iptables
      test -x /usr/sbin/ip6tables
      test -x /usr/sbin/iptables-save
      test -x /usr/sbin/iptables-restore
      test -x /usr/local/bin/detect-iptables.sh
      test -x /usr/local/bin/detect-route.sh
      test "`$(cat /etc/iptables-type)" = legacy
      /usr/sbin/iptables -V >/dev/null
      /usr/sbin/ip6tables -V >/dev/null
      /usr/sbin/sysctl -n kernel.ostype >/dev/null
      test -e /lib64/ld-linux-x86-64.so.2
      test -x /usr/share/sangfor/aTrust/resources/bin/aTrustAgent
      test -x /usr/share/sangfor/aTrust/resources/bin/aTrustXtunnel-64
      test -f /usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so
      test -d /usr/share/sangfor/aTrust/resources/bin/plugins/aTrustCore
      test ! -e /bin/bash
      test ! -e /usr/bin/python3
      test ! -e /usr/bin/busybox
      test ! -e /usr/share/sangfor/aTrust/resources/app
      test ! -e /usr/share/sangfor/aTrust/resources/shell
      test ! -e /usr/local/share/novnc
    '
  else
    "`${docker_cmd[@]}" run --rm --entrypoint /bin/bash "`${target_image}" -lc '
      set -euo pipefail
      test -x /usr/share/sangfor/aTrust/resources/bin/aTrustAgent
      test -x /usr/share/sangfor/aTrust/resources/bin/aTrustXtunnel-64
      test -f /usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so
      test -d /usr/share/sangfor/aTrust/resources/bin/plugins/aTrustCore
      test ! -e /usr/share/sangfor/aTrust/resources/app
      test ! -e /usr/share/sangfor/aTrust/resources/shell
      test ! -e /usr/local/share/novnc
      ldd /usr/share/sangfor/aTrust/resources/bin/aTrustAgent > /tmp/atrust-lite-ldd
      ldd /usr/share/sangfor/aTrust/resources/bin/aTrustXtunnel-64 >> /tmp/atrust-lite-ldd
      ldd /usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so >> /tmp/atrust-lite-ldd
      ldd /usr/share/sangfor/aTrust/resources/bin/plugins/aTrustCore/libaTrustCore.so >> /tmp/atrust-lite-ldd
      ! grep -q "not found" /tmp/atrust-lite-ldd
    '
  fi
fi

"`${docker_cmd[@]}" image ls "`${target_image}" --format 'table {{.Repository}}\t{{.Tag}}\t{{.Size}}'
"@

$remoteScript | & ssh @sshOptions $remote "bash" "-s"
if ($LASTEXITCODE -ne 0) {
  throw "remote image build failed on $remote"
}
