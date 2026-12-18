param(
  [string]$HostName = "",
  [string]$User = "",
  [string]$IdentityFile = "",
  [ValidateSet("scratch", "slim")]
  [string]$Flavor = "scratch",
  [string]$AtrustDeb = "",
  [string]$AtrustUrl = "",
  [string]$Sha256 = "",
  [string]$TargetImage = "",
  [string]$SupervisorBin = "",
  [switch]$AcceptAtrustLicense,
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
if ([string]::IsNullOrWhiteSpace($TargetImage)) {
  $TargetImage = "atrust-lite-runtime:local"
}

if (-not [string]::IsNullOrWhiteSpace($AtrustDeb) -and -not [string]::IsNullOrWhiteSpace($AtrustUrl)) {
  throw "Use only one of -AtrustDeb or -AtrustUrl."
}
if ([string]::IsNullOrWhiteSpace($AtrustDeb) -and [string]::IsNullOrWhiteSpace($AtrustUrl)) {
  throw "One of -AtrustDeb or -AtrustUrl is required. The aTrust deb is initialized on the target host."
}
if (-not $AcceptAtrustLicense) {
  throw "Pass -AcceptAtrustLicense after confirming your aTrust license permits local extraction."
}

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot "..")
$scriptDir = Join-Path $repoRoot "scripts"
$remote = "$User@$HostName"
$sshOptions = @("-o", "BatchMode=yes", "-o", "ConnectTimeout=10")
if (-not [string]::IsNullOrWhiteSpace($IdentityFile)) {
  $sshOptions += @("-o", "IdentityAgent=none", "-i", $IdentityFile, "-o", "IdentitiesOnly=yes")
}

$remoteBase = "/tmp/atrust-lite-build-$([Guid]::NewGuid().ToString('N'))"
& ssh @sshOptions $remote "mkdir -p '$remoteBase/scripts'"
if ($LASTEXITCODE -ne 0) {
  throw "failed to create remote build directory on $remote"
}

$files = @(
  "Dockerfile.scratch",
  "Dockerfile.slim",
  "init-atrust-runtime.sh",
  "build-runtime-image.sh",
  "build-atrust-lite-supervisor.sh",
  "atrust-lite-supervisor.rs"
) | ForEach-Object { Join-Path $scriptDir $_ }
& scp @sshOptions @files "${remote}:${remoteBase}/scripts/"
if ($LASTEXITCODE -ne 0) {
  throw "failed to copy build scripts to $remote"
}

$supervisorDir = Join-Path $scriptDir "supervisor"
if ([string]::IsNullOrWhiteSpace($SupervisorBin) -and -not (Test-Path -LiteralPath $supervisorDir -PathType Container)) {
  throw "missing supervisor module directory: $supervisorDir"
}
if (Test-Path -LiteralPath $supervisorDir -PathType Container) {
  & scp @sshOptions -r $supervisorDir "${remote}:${remoteBase}/scripts/supervisor"
  if ($LASTEXITCODE -ne 0) {
    throw "failed to copy supervisor modules to $remote"
  }
}

$remoteDeb = ""
if (-not [string]::IsNullOrWhiteSpace($AtrustDeb)) {
  $resolvedDeb = Resolve-Path -LiteralPath $AtrustDeb
  $remoteDeb = "$remoteBase/atrust-upstream.deb"
  & scp @sshOptions $resolvedDeb "${remote}:${remoteDeb}"
  if ($LASTEXITCODE -ne 0) {
    throw "failed to copy aTrust deb to $remote"
  }
}

$remoteSupervisor = ""
if (-not [string]::IsNullOrWhiteSpace($SupervisorBin)) {
  $resolvedSupervisor = Resolve-Path -LiteralPath $SupervisorBin
  $remoteSupervisor = "$remoteBase/atrust-lite-supervisor"
  & scp @sshOptions $resolvedSupervisor "${remote}:${remoteSupervisor}"
  if ($LASTEXITCODE -ne 0) {
    throw "failed to copy supervisor binary to $remote"
  }
}

$argParts = @(
  "--flavor", (ConvertTo-ShellLiteral $Flavor),
  "--tag", (ConvertTo-ShellLiteral $TargetImage),
  "--accept-upstream-license"
)
if (-not [string]::IsNullOrWhiteSpace($remoteDeb)) {
  $argParts += @("--atrust-deb", (ConvertTo-ShellLiteral $remoteDeb))
}
if (-not [string]::IsNullOrWhiteSpace($AtrustUrl)) {
  $argParts += @("--atrust-url", (ConvertTo-ShellLiteral $AtrustUrl))
}
if (-not [string]::IsNullOrWhiteSpace($Sha256)) {
  $argParts += @("--sha256", (ConvertTo-ShellLiteral $Sha256))
}
if (-not [string]::IsNullOrWhiteSpace($remoteSupervisor)) {
  $argParts += @("--supervisor-bin", (ConvertTo-ShellLiteral $remoteSupervisor))
}
if ($NoVerify) {
  $argParts += "--no-verify"
}
$argString = $argParts -join " "

$remoteScript = @"
set -euo pipefail
cleanup_dir=$(ConvertTo-ShellLiteral $remoteBase)
trap 'rm -rf "`$cleanup_dir"' EXIT
cd "`$cleanup_dir"
chmod +x scripts/init-atrust-runtime.sh scripts/build-runtime-image.sh scripts/build-atrust-lite-supervisor.sh

if docker info >/dev/null 2>&1; then
  bash scripts/build-runtime-image.sh $argString
else
  sudo -n bash scripts/build-runtime-image.sh $argString
fi
"@

$remoteScript | & ssh @sshOptions $remote "bash" "-s"
if ($LASTEXITCODE -ne 0) {
  throw "remote image build failed on $remote"
}
