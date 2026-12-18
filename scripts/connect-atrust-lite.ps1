param(
  [string]$HostName = "",
  [string]$User = "",
  [string]$IdentityFile = "",
  [switch]$RequestSms,
  [ValidatePattern("^[0-9]{4,8}$")]
  [string]$SmsCode = "",
  [switch]$Disconnect,
  [string]$PveHost = "",
  [string]$Ctid = ""
)

$ErrorActionPreference = "Stop"
$selected = 0
if ($RequestSms) { $selected++ }
if (-not [string]::IsNullOrWhiteSpace($SmsCode)) { $selected++ }
if ($Disconnect) { $selected++ }
if ($selected -gt 1) {
  throw "choose only one of -RequestSms, -SmsCode, or -Disconnect"
}

# The caller scripts share target validation and environment fallbacks.
$commonArgs = @{
  HostName = $HostName
  User = $User
  IdentityFile = $IdentityFile
  PveHost = $PveHost
  Ctid = $Ctid
}
if ($Disconnect) {
  & (Join-Path $PSScriptRoot "disconnect-atrust-lite.ps1") @commonArgs
} elseif ($SmsCode) {
  & (Join-Path $PSScriptRoot "submit-atrust-lite-sms.ps1") @commonArgs -SmsCode $SmsCode
} elseif ($RequestSms) {
  & (Join-Path $PSScriptRoot "request-atrust-lite-sms.ps1") @commonArgs
} else {
  & (Join-Path $PSScriptRoot "check-atrust-lite-live.ps1") @commonArgs -Expect Any
}
