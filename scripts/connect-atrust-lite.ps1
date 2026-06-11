param(
  [string]$HostName = "",
  [string]$User = "",
  [string]$IdentityFile = "",
  [switch]$RequestSms,
  [ValidatePattern("^[0-9]{4,8}$")]
  [string]$SmsCode = "",
  [switch]$Disconnect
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

$selected = 0
if ($RequestSms) { $selected++ }
if (-not [string]::IsNullOrWhiteSpace($SmsCode)) { $selected++ }
if ($Disconnect) { $selected++ }
if ($selected -gt 1) {
  throw "choose only one of -RequestSms, -SmsCode, or -Disconnect"
}

$commonArgs = @("-HostName", $HostName, "-User", $User)
if (-not [string]::IsNullOrWhiteSpace($IdentityFile)) {
  $commonArgs += @("-IdentityFile", $IdentityFile)
}

if ($Disconnect) {
  & powershell -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "disconnect-atrust-lite.ps1") @commonArgs
  exit $LASTEXITCODE
}

if (-not [string]::IsNullOrWhiteSpace($SmsCode)) {
  $submitArgs = $commonArgs + @("-SmsCode", $SmsCode)
  & powershell -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "submit-atrust-lite-sms.ps1") @submitArgs
  exit $LASTEXITCODE
}

if ($RequestSms) {
  & powershell -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "request-atrust-lite-sms.ps1") @commonArgs
  exit $LASTEXITCODE
}

& powershell -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "check-atrust-lite-live.ps1") @commonArgs -Expect Any
exit $LASTEXITCODE
