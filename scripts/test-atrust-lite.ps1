$ErrorActionPreference = "Stop"

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot "..")

function Read-RepoText {
  param([Parameter(Mandatory = $true)][string]$Path)
  Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $repoRoot $Path)
}

function Assert-Contains {
  param(
    [Parameter(Mandatory = $true)][string]$Text,
    [Parameter(Mandatory = $true)][string]$Needle,
    [Parameter(Mandatory = $true)][string]$Message
  )
  if (-not $Text.Contains($Needle)) {
    throw $Message
  }
}

function Assert-NotContains {
  param(
    [Parameter(Mandatory = $true)][string]$Text,
    [Parameter(Mandatory = $true)][string]$Needle,
    [Parameter(Mandatory = $true)][string]$Message
  )
  if ($Text.Contains($Needle)) {
    throw $Message
  }
}

function Assert-Before {
  param(
    [Parameter(Mandatory = $true)][string]$Text,
    [Parameter(Mandatory = $true)][string]$First,
    [Parameter(Mandatory = $true)][string]$Second,
    [Parameter(Mandatory = $true)][string]$Message
  )
  $firstIndex = $Text.IndexOf($First)
  $secondIndex = $Text.IndexOf($Second)
  if ($firstIndex -lt 0 -or $secondIndex -lt 0 -or $firstIndex -ge $secondIndex) {
    throw $Message
  }
}

$supervisorMain = Read-RepoText "scripts\atrust-lite-supervisor.rs"
$supervisorModuleFiles = Get-ChildItem -LiteralPath (Join-Path $repoRoot "scripts\supervisor") -Filter "*.rs" -File | Sort-Object Name
$supervisorModules = @($supervisorModuleFiles | ForEach-Object { Get-Content -Raw -Encoding UTF8 -LiteralPath $_.FullName })
$supervisor = (@($supervisorMain) + $supervisorModules) -join "`n"
$controlUiPath = Join-Path $repoRoot "scripts\supervisor\control_ui.html"
$controlUi = Get-Content -Raw -Encoding UTF8 -LiteralPath $controlUiPath
$controlUiBytes = (Get-Item -LiteralPath $controlUiPath).Length
$deploy = Read-RepoText "scripts\deploy-atrust-lite.ps1"
$doctor = Read-RepoText "scripts\doctor-atrust-lite.sh"
$buildImagePs = Read-RepoText "scripts\build-atrust-lite-image.ps1"
$buildImageSh = Read-RepoText "scripts\build-runtime-image.sh"
$buildOci = Read-RepoText "scripts\build-oci-tar.sh"
$buildSupervisor = Read-RepoText "scripts\build-atrust-lite-supervisor.sh"
$logPrune = Read-RepoText "scripts\atrust-lite-log-prune.sh"
$initRuntime = Read-RepoText "scripts\init-atrust-runtime.sh"
$installHost = Read-RepoText "scripts\install-host-native.sh"
$hostRun = Read-RepoText "scripts\atrust-lite-host-run.sh"
$dnsFacadeRedirect = Read-RepoText "scripts\atrust-dns-facade-redirect.sh"
$slimDockerfile = Read-RepoText "scripts\Dockerfile.slim"
$scratchDockerfile = Read-RepoText "scripts\Dockerfile.scratch"
$vpnRun = Read-RepoText "scripts\atrust-vpn-run.sh"
$socksGateSync = Read-RepoText "scripts\atrust-socks-gate-sync.sh"
$opsCommon = Read-RepoText "scripts\atrust-lite-ops-common.ps1"
$liveCheck = Read-RepoText "scripts\check-atrust-lite-live.ps1"
$connectLite = Read-RepoText "scripts\connect-atrust-lite.ps1"
$disconnect = Read-RepoText "scripts\disconnect-atrust-lite.ps1"
$requestSms = Read-RepoText "scripts\request-atrust-lite-sms.ps1"
$submitSms = Read-RepoText "scripts\submit-atrust-lite-sms.ps1"
$releaseWorkflow = Read-RepoText ".github\workflows\release.yml"
$package = Read-RepoText "package.json"
$readme = Read-RepoText "README.md"
$readmeZh = Read-RepoText "README.zh-CN.md"
$design = Read-RepoText "docs\design.md"

$experimentalDir = Join-Path $repoRoot "scripts\experimental"
$experimentalText = ""
if (Test-Path -LiteralPath $experimentalDir) {
  $experimentalFiles = Get-ChildItem -LiteralPath $experimentalDir -Recurse -File | Sort-Object FullName
  if ($experimentalFiles) {
    $experimentalText = (@($experimentalFiles | ForEach-Object { Get-Content -Raw -Encoding UTF8 -LiteralPath $_.FullName })) -join "`n"
  }
}

$publicText = @(
  $supervisor,
  $controlUi,
  $experimentalText,
  $deploy,
  $doctor,
  $buildImagePs,
  $buildImageSh,
  $buildOci,
  $buildSupervisor,
  $logPrune,
  $initRuntime,
  $installHost,
  $hostRun,
  $dnsFacadeRedirect,
  $slimDockerfile,
  $scratchDockerfile,
  $vpnRun,
  $socksGateSync,
  $opsCommon,
  $liveCheck,
  $connectLite,
  $disconnect,
  $requestSms,
  $submitSms,
  $releaseWorkflow,
  $package,
  $readme,
  $readmeZh,
  $design
) -join "`n"

$legacyAlias = "HOMO" + "SHELL_ATRUST"
$legacyState = ".homo" + "shell-atrust"
$legacyMarker = "homo" + "shell-atrust"
$dockerAtrust = "hagb/docker-" + "atrust"
$sourceImageVar = "ATRUST_SOURCE_" + "IMAGE"

if (Test-Path (Join-Path $repoRoot "scripts\atrust-auto-login.ps1")) {
  throw "legacy browser/CDP aTrust auto-login helper must not be packaged"
}
if (Test-Path (Join-Path $repoRoot "scripts\atrust-sdk-helper.c")) {
  throw "C SDK helper fallback must not be packaged"
}
if (Test-Path (Join-Path $repoRoot "scripts\atrust-session-watchdog.py")) {
  throw "Python session watchdog must not be packaged"
}
if (Test-Path (Join-Path $repoRoot "scripts\atrust-lite-runtime.sh")) {
  throw "legacy shell runtime shim must not be packaged"
}
if (Test-Path (Join-Path $repoRoot "scripts\atrust-start-helper.sh")) {
  throw "legacy helper launcher shim must not be packaged"
}

Assert-NotContains $publicText $legacyAlias `
  "public runtime must not expose local legacy environment aliases"
Assert-NotContains $publicText $legacyState `
  "public runtime must not migrate from local legacy state"
Assert-NotContains $publicText $legacyMarker `
  "public runtime must not carry local legacy host markers"
Assert-NotContains $publicText $dockerAtrust `
  "public runtime must not default to docker-atrust"
Assert-NotContains $publicText $sourceImageVar `
  "public image build must not depend on an aTrust source image"
Assert-NotContains $buildImagePs "SourceImage" `
  "PowerShell image build must not expose a source-image parameter"

Assert-Contains $package '"build-image"' `
  "package scripts must expose optional image construction"
Assert-Contains $package '"build-image:local"' `
  "package scripts must expose local image construction"
Assert-Contains $package '"install-host"' `
  "package scripts must expose host-native install"
Assert-Contains $package '"doctor"' `
  "package scripts must expose the preflight doctor"
Assert-NotContains $package "atrust-auto-login" `
  "package scripts must not expose browser automation"
Assert-NotContains $package "atrust-dns" `
  "package scripts must not expose local DNS facade automation"

Assert-Contains $readme "Minimal SDK-only Sangfor aTrust runtime" `
  "README must position the project as a minimal aTrust runtime"
Assert-Contains $readme "does not redistribute Sangfor aTrust binaries" `
  "README must state the aTrust redistribution boundary"
Assert-Contains $readme "--atrust-deb" `
  "README must document local deb initialization"
Assert-Contains $readme "--atrust-url" `
  "README must document local URL initialization"
Assert-Contains $readme "--accept-upstream-license" `
  "README must require explicit upstream license acknowledgement"
Assert-Contains $readme "Host-Native Install" `
  "README must document the non-Docker install path"
Assert-Contains $readme "## Preflight" `
  "README must document the preflight doctor"
Assert-Contains $readme "## Package Validation" `
  "README must explain aTrust package validation"
Assert-Contains $readme "The install and image-build flows then download locally" `
  "README must distinguish URL preflight from install-time package validation"
Assert-Contains $readme "plugins/aTrustCore/libaTrustCore.so" `
  "README must document the required aTrustCore payload"
Assert-Before $readme "## Host-Native Install" "## Local Image Build" `
  "README must present host-native install before optional image build"
Assert-Before $readmeZh "sudo bash scripts/install-host-native.sh" "bash scripts/build-runtime-image.sh" `
  "Chinese README must present host-native install before optional image build"
Assert-Contains $readme "This project does not hard-code a" `
  "README must keep official package URLs user-supplied"
Assert-Contains $readme "Direct helper API calls" `
  "README must document direct curl API usage for non-Windows operators"
Assert-Contains $readme "Prebuilt Supervisor" `
  "README must document the prebuilt supervisor option"
Assert-Contains $readme "/submit-sms" `
  "README direct API example must use the real SMS endpoint"
Assert-NotContains $readme "/submit_sms" `
  "README must not document a non-existent SMS endpoint"
Assert-Contains $readme "## Troubleshooting" `
  "README must document common first-run failures"
Assert-Contains $readme "libx11-6" `
  "README must document common distro shared-library dependencies"
Assert-Contains $readme "hourly log-prune timer" `
  "README must document bounded host-native log retention"
Assert-Contains $readmeZh "README.md" `
  "Chinese README must link back to the English README"
Assert-Contains $readmeZh "--accept-upstream-license" `
  "Chinese README must document explicit license acknowledgement"
Assert-Contains $readmeZh "plugins/aTrustCore/libaTrustCore.so" `
  "Chinese README must explain aTrust package validation"
Assert-Contains $design "does not redistribute Sangfor aTrust binaries" `
  "design doc must state the aTrust redistribution boundary"
Assert-Contains $design "COPY atrust-lite-root/ /" `
  "design doc must describe local Docker build context"
Assert-Contains $design "Host-Native Mode" `
  "design doc must describe host-native mode"
Assert-Contains $design "resources/lib" `
  "design doc must include the aTrust resources/lib runtime path"
Assert-Contains $design "does not embed a fixed upstream package URL" `
  "design doc must keep aTrust package URLs user-supplied"
Assert-Contains $design "GitHub Release artifacts" `
  "design doc must state the release artifact boundary"
Assert-Contains $design "payload validation happen during" `
  "design doc must distinguish URL preflight from install-time package validation"
Assert-NotContains $readme "microsocks" `
  "README must not document the removed microsocks dependency"

Assert-Contains $releaseWorkflow "rust:bookworm" `
  "release workflow must build the supervisor in a compatible bookworm userspace"
Assert-Contains $releaseWorkflow "scripts/atrust-lite-supervisor.rs" `
  "release workflow must build only the open source supervisor"
Assert-Contains $releaseWorkflow "atrust-lite-supervisor-x86_64-unknown-linux-gnu.tar.gz" `
  "release workflow must publish a named supervisor artifact"
Assert-Contains $releaseWorkflow "does not contain Sangfor aTrust binaries" `
  "release notes must preserve the aTrust redistribution boundary"
Assert-NotContains $releaseWorkflow "aTrustInstaller" `
  "release workflow must not package upstream aTrust installers"

Assert-Contains $doctor "The doctor does not download or extract aTrust" `
  "doctor must be a preflight check only"
Assert-Contains $doctor "--atrust-deb" `
  "doctor must validate local deb input"
Assert-Contains $doctor "--atrust-url" `
  "doctor must validate URL input"
Assert-Contains $doctor "--sha256" `
  "doctor must support SHA-256 package validation"
Assert-Contains $doctor "aTrust deb is a readable Debian package" `
  "doctor must validate local deb package readability"
Assert-Contains $doctor "require_deb_path" `
  "doctor must validate local deb aTrust payload paths"
Assert-Contains $doctor "--supervisor-bin" `
  "doctor must validate prebuilt supervisor input"
Assert-Contains $doctor "supervisor GLIBC_" `
  "doctor must check supervisor/runtime GLIBC compatibility"
Assert-Contains $doctor "runtime dependencies resolve" `
  "doctor must validate critical ELF dependencies with the runtime loader"
Assert-Contains $doctor "Rust keepalive no longer requires it" `
  "doctor must treat runtime curl as a removable legacy dependency"
Assert-Contains $doctor "legacy atrust-openclash-route-sync" `
  "doctor must warn about legacy local Docker-waking units"
Assert-NotContains $doctor "curl --fail --location" `
  "doctor must not download the aTrust package"

Assert-Contains $initRuntime "--atrust-deb" `
  "initializer must support a local upstream deb"
Assert-Contains $initRuntime "--atrust-url" `
  "initializer must support local HTTPS download"
Assert-Contains $initRuntime "--sha256" `
  "initializer must support SHA-256 verification"
Assert-Contains $initRuntime "--accept-upstream-license" `
  "initializer must require license acknowledgement"
Assert-Contains $initRuntime "--sha256 must be a 64-character hex digest" `
  "initializer must validate SHA-256 shape"
Assert-Contains $initRuntime "/usr/share/sangfor/aTrust/resources/bin" `
  "initializer must copy the aTrust runtime binaries"
Assert-Contains $initRuntime "plugins/aTrustCore/libaTrustCore.so" `
  "initializer must require the aTrustCore runtime library"
Assert-Contains $initRuntime "resources/app" `
  "initializer must prune GUI app resources"
Assert-Contains $initRuntime "resources/shell" `
  "initializer must prune GUI shell resources"
Assert-Contains $initRuntime "xtables-echook-multi" `
  "initializer must create iptables hook glue"
Assert-Contains $initRuntime "ip6tables|ip6tables-legacy|ip6tables-nft)" `
  "iptables hook must route ip6tables commands through the detected xtables backend"
Assert-Contains $initRuntime 'iptables -t filter -C OUTPUT -j ATRUST_BLOCK_DNS' `
  "iptables hook must make ATRUST_BLOCK_DNS OUTPUT appends idempotent"
Assert-NotContains $initRuntime 'ln -sf /usr/sbin/xtables-legacy-multi "${OUTPUT_ROOT}${exec}"' `
  "initializer must not overwrite ip6tables hooks back to xtables-legacy-multi"
Assert-Contains $initRuntime "sysctl-hook" `
  "initializer must create sysctl hook glue"
Assert-Contains $initRuntime "--skip-dependency-check" `
  "initializer must allow slim packaging to defer distro dependency checks"
Assert-Contains $initRuntime "missing shared libraries after extraction" `
  "initializer must fail fast when extracted runtime dependencies are incomplete"
Assert-Contains $initRuntime "resources/lib" `
  "initializer must include aTrust resources/lib when checking runtime dependencies"

Assert-Contains $buildImageSh "init-atrust-runtime.sh" `
  "local image build must call the local initializer"
Assert-Contains $buildImageSh "--atrust-deb" `
  "local image build must pass local deb input"
Assert-Contains $buildImageSh "--atrust-url" `
  "local image build must pass URL input"
Assert-Contains $buildImageSh "build-atrust-lite-supervisor.sh" `
  "local image build must use the runtime-compatible supervisor builder"
Assert-Contains $buildSupervisor "rustc --edition=2021" `
  "supervisor builder must compile the Rust source directly"
Assert-Contains $buildSupervisor "-C lto=thin -C codegen-units=1 -C panic=abort" `
  "supervisor builder must enable size/code-gen optimizations"
Assert-Contains $buildSupervisor 'link_args=(-L "native=${link_dir}")' `
  "supervisor builder must link against the runtime glibc baseline"
Assert-Contains $buildSupervisor "version_gt" `
  "supervisor builder must reject binaries newer than the runtime glibc"
Assert-Contains $buildImageSh "atrust-lite-root" `
  "local image build must prepare a local runtime root"
Assert-Contains $buildImageSh "need_cmd curl" `
  "local image build must require host-side curl for package initialization"
Assert-NotContains $buildImageSh 'copy_elf_deps_to_root "${curl_bin}"' `
  "local image build must not copy host curl dependencies into runtime roots"
Assert-Contains $buildImageSh "cp -aL" `
  "local image build must dereference runtime library symlinks inside scratch roots"
Assert-Contains $buildImageSh 'rm -f "${ROOT_DIR}${dep}"' `
  "local image build must overwrite dangling runtime library symlinks"
Assert-Contains $buildImageSh "libc.so.*|ld-linux*" `
  "local image build must not overwrite the runtime root glibc"
Assert-NotContains $buildImageSh '${ROOT_DIR}/usr/bin/curl' `
  "local image build must keep curl out of the minimal runtime"
Assert-Contains $buildImageSh "--skip-dependency-check" `
  "slim image build must defer dependency checks to the final Debian base"
Assert-Contains $buildImageSh "test ! -e /usr/bin/python3" `
  "scratch image verification must reject Python"
Assert-Contains $buildImageSh "test ! -e /usr/bin/busybox" `
  "scratch image verification must reject BusyBox"
Assert-NotContains $buildImageSh "/usr/bin/curl --version" `
  "scratch image verification must not require runtime curl"

Assert-Contains $buildImagePs '[ValidateSet("scratch", "slim")]' `
  "PowerShell image build must support scratch and slim flavors"
Assert-Contains $buildImagePs '[string]$Flavor = "scratch"' `
  "PowerShell image build must default to scratch"
Assert-Contains $buildImagePs '[string]$AtrustDeb = ""' `
  "PowerShell image build must accept a local deb"
Assert-Contains $buildImagePs '[string]$AtrustUrl = ""' `
  "PowerShell image build must accept a URL"
Assert-Contains $buildImagePs '[switch]$AcceptAtrustLicense' `
  "PowerShell image build must require explicit license acknowledgement"
Assert-Contains $buildImagePs "init-atrust-runtime.sh" `
  "PowerShell image build must upload the local initializer"
Assert-Contains $buildImagePs "build-runtime-image.sh" `
  "PowerShell image build must run the local image builder"
foreach ($script in @($buildImagePs, $deploy, $opsCommon)) {
  Assert-Contains $script "IdentityAgent=none" `
    "SSH scripts that accept IdentityFile must bypass ssh-agent for that key"
}
Assert-Contains $opsCommon "systemctl is-active --quiet docker.service" `
  "operator checks must not wake Docker through socket activation"
Assert-Contains $deploy "atrust-openclash-route-sync.timer" `
  "host deploy must disable the legacy local route-sync timer"

Assert-Contains $scratchDockerfile "FROM scratch" `
  "scratch Dockerfile must use an empty final base"
Assert-Contains $scratchDockerfile "COPY atrust-lite-root/ /" `
  "scratch Dockerfile must consume the locally initialized runtime root"
Assert-Contains $scratchDockerfile "resources/lib" `
  "scratch Dockerfile must include aTrust resources/lib in LD_LIBRARY_PATH"
Assert-NotContains $scratchDockerfile "apt-get install" `
  "scratch Dockerfile final runtime must not install packages"
Assert-NotContains $scratchDockerfile "FROM debian:bookworm-slim" `
  "scratch Dockerfile must not use a Debian final base"
Assert-NotContains $scratchDockerfile "/usr/local/share/novnc" `
  "scratch Dockerfile must not carry noVNC"

Assert-Contains $slimDockerfile "FROM debian:bookworm-slim" `
  "slim Dockerfile must retain the debug-compatible final base"
Assert-Contains $slimDockerfile "COPY atrust-lite-root/ /" `
  "slim Dockerfile must consume the locally initialized runtime root"
Assert-Contains $slimDockerfile "libx11-6" `
  "slim Dockerfile must install common aTrust shared-library dependencies"
Assert-Contains $slimDockerfile "resources/lib" `
  "slim Dockerfile must include aTrust resources/lib in LD_LIBRARY_PATH"
Assert-Contains $slimDockerfile 'CMD ["/opt/atrust-lite/atrust-lite-supervisor", "run"]' `
  "slim Dockerfile must default to the Rust supervisor"
Assert-NotContains $slimDockerfile '      curl \' `
  "slim Dockerfile must not bundle curl for Rust keepalive"
Assert-NotContains $slimDockerfile "/usr/local/share/novnc" `
  "slim Dockerfile must not carry noVNC"

Assert-Contains $installHost "init-atrust-runtime.sh" `
  "host-native installer must call the local initializer"
Assert-Contains $installHost "build-atrust-lite-supervisor.sh" `
  "host-native installer must use the runtime-compatible supervisor builder"
Assert-Contains $installHost "command -v cc" `
  "source installation must fail clearly when the C linker is absent"
Assert-Contains $installHost "ATRUST_SOCKS_GATE_MODE=host" `
  "host-native installer must configure host gate mode"
Assert-Contains $installHost "libx11-6" `
  "host-native installer must install common aTrust shared-library dependencies"
Assert-Contains $installHost "atrust-lite-host.service" `
  "host-native installer must install the runtime systemd unit"
Assert-Contains $installHost "ExecStartPre=/usr/local/sbin/atrust-dns-facade-redirect" `
  "host-native service must restore the DNS facade redirect before supervisor startup"
Assert-Contains $installHost "atrust-socks-gate-sync.path" `
  "host-native installer must install the gate path unit"
Assert-Contains $installHost "ln -sfn /dev/null /etc/systemd/system/atrust-vpn.service" `
  "host-native installer must null-mask the legacy Docker gateway unit"
Assert-Contains $installHost "disable --now docker.socket" `
  "host-native installer must disable Docker socket activation"
Assert-Contains $installHost '    curl' `
  "host-native installer must keep host-side curl available for URL initialization"
Assert-NotContains $installHost 'copy_elf_deps_to_root "${curl_bin}"' `
  "host-native installer must not copy host curl dependencies into the chroot"
Assert-Contains $installHost "cp -aL" `
  "host-native installer must dereference runtime library symlinks inside the chroot"
Assert-Contains $installHost 'rm -f "${HOST_ROOT}${dep}"' `
  "host-native installer must overwrite dangling runtime library symlinks"
Assert-Contains $installHost "libc.so.*|ld-linux*" `
  "host-native installer must not overwrite the runtime root glibc"
Assert-NotContains $installHost '${HOST_ROOT}/usr/bin/curl' `
  "host-native installer must keep curl out of the runtime root"
Assert-Contains $installHost "LimitNOFILE=65535" `
  "host-native install must raise the supervisor file descriptor limit"
Assert-Contains $installHost "TasksMax=4096" `
  "host-native install must raise the supervisor task limit"
Assert-Contains $installHost "atrust-lite-log-prune.timer" `
  "host-native install must enable bounded runtime log retention"
Assert-Contains $installHost "SystemMaxUse=64M" `
  "host-native install must bound persistent journald storage"
Assert-Contains $installHost "psmisc" `
  "host-native install must provide fuser for open-log protection"
Assert-Contains $logPrune "fuser -s" `
  "log pruning must protect files that are still open"
Assert-Contains $logPrune "ATRUST_LOG_PROTECT_MINUTES" `
  "log pruning must protect recently modified files"
Assert-Contains $logPrune "ATRUST_VENDOR_LOG_MAX_BYTES" `
  "vendor log retention must have a configurable size cap"
Assert-Contains $logPrune "ATRUST_STATE_LOG_MAX_BYTES" `
  "supervisor log retention must have a configurable size cap"
Assert-Contains $logPrune "-name '*.log*'" `
  "log pruning must stay scoped to log files"
Assert-Contains $hostRun "chroot" `
  "host-native runner must execute the runtime in the local root"
Assert-Contains $hostRun "mount --rbind" `
  "host-native runner must mount device and sysfs views"
Assert-Contains $hostRun "resources/lib" `
  "host-native runner must include aTrust resources/lib in LD_LIBRARY_PATH"
Assert-Contains $hostRun "ATRUST_HEALTH_SOCKS_PROBE_HOST" `
  "host-native runner must pass data-plane health probe settings into the chroot"
Assert-Contains $hostRun "ATRUST_KEEPALIVE_URLS" `
  "host-native runner must pass optional keepalive settings into the chroot"
Assert-Contains $hostRun "ATRUST_SOCKS_MAX_CLIENTS" `
  "host-native runner must pass SOCKS client limits into the chroot"
Assert-Contains $hostRun "ATRUST_SOCKS_HANDSHAKE_TIMEOUT_SECONDS" `
  "host-native runner must pass the bounded SOCKS handshake timeout into the chroot"
Assert-Contains $hostRun "ATRUST_SOCKS_FALLBACK_DNS" `
  "host-native runner must pass the opt-in SOCKS DNS fallback endpoint into the chroot"
Assert-Contains $hostRun "ATRUST_SOCKS_FALLBACK_TLS_NAME" `
  "host-native runner must pass the fallback resolver certificate name into the chroot"
Assert-Contains $hostRun "ATRUST_SOCKS_FALLBACK_DOMAINS" `
  "host-native runner must pass the SOCKS DNS fallback allowlist into the chroot"

Assert-Contains $deploy "build-atrust-lite-supervisor.sh" `
  "deploy must use the runtime-compatible supervisor builder"
Assert-Contains $deploy "command -v cc" `
  "source deployment must fail clearly when the C linker is absent"
Assert-Contains $deploy '[string]$SupervisorBin = ""' `
  "deploy must accept a prebuilt supervisor"
Assert-Contains $deploy "/tmp/atrust-lite-supervisor.prebuilt" `
  "deploy must upload a prebuilt supervisor without installing Rust"
Assert-Contains $deploy "rm -f /srv/atrust-vpn/helper/atrust-lite-supervisor" `
  "host deploy must not retain a duplicate supervisor staging binary"
Assert-Contains $deploy '[string]$Mode = "Host"' `
  "deploy must default to host-native mode"
Assert-Contains $deploy '$Mode -eq "Docker"' `
  "deploy must require an explicit Docker mode to start the container runner"
Assert-Contains $deploy "ln -sfn /dev/null /etc/systemd/system/atrust-vpn.service" `
  "host deploy must null-mask the legacy Docker gateway unit"
Assert-Contains $deploy "disable --now docker.socket" `
  "host deploy must disable Docker socket activation"
Assert-Contains $deploy "/opt/atrust-lite-host-root/opt/atrust-lite/atrust-lite-supervisor" `
  "deploy must update the host-native supervisor binary when that runtime exists"
Assert-Contains $buildSupervisor "compiled supervisor requires GLIBC_" `
  "supervisor builder must reject binaries that exceed the runtime root glibc"
Assert-Contains $buildSupervisor "glibc_max()" `
  "supervisor builder must validate the binary GLIBC floor"
Assert-Contains $buildSupervisor "grep -E '^[0-9]+([.][0-9]+)*$'" `
  "supervisor builder must ignore non-version GLIBC symbols"
Assert-Contains $deploy '[IO.File]::WriteAllText' `
  "deploy must preserve remote shell quoting through an LF-safe script"
Assert-Contains $deploy 'Text.UTF8Encoding($false)' `
  "deploy script transport must not add a UTF-8 BOM"
Assert-Contains $deploy '$LASTEXITCODE -ne 0' `
  "deploy must fail when scp or ssh fails"
Assert-NotContains $deploy "copy_dep()" `
  "deploy must not copy host curl dependencies into the host-native chroot"
Assert-NotContains $deploy '$root/usr/bin/curl' `
  "deploy must keep curl out of the runtime root"
Assert-Contains $deploy "curl --proto =https --tlsv1.2 -sSf https://sh.rustup.rs" `
  "deploy may install the latest Rust toolchain on the target host"
Assert-Contains $deploy 'rustup" self uninstall -y' `
  "deploy must remove a Rust toolchain that it installed temporarily"
Assert-Contains $deploy "/srv/atrust-vpn/helper/atrust-sdk-helper " `
  "deploy must remove legacy C helper binaries"
Assert-Contains $deploy "/srv/atrust-vpn/helper/microsocks" `
  "deploy must remove legacy microsocks binaries"
Assert-NotContains $deploy "-Werror" `
  "deploy must not compile the removed C helper"
Assert-NotContains $deploy "atrust-openclash-route-sync.py" `
  "core deploy must not install local OpenClash route-sync code"
Assert-NotContains $deploy "atrust-dns-proxy.py" `
  "core deploy must not install local DNS facade code"
Assert-Contains $deploy "systemctl disable --now atrust-session-watchdog.service" `
  "deploy must stop the removed Python watchdog service"
Assert-Contains $deploy "atrust-socks-gate-sync.path" `
  "deploy must install the host SOCKS gate path unit"
Assert-Contains $deploy "atrust-lite-host-run.sh" `
  "deploy must install the host-native runner"
Assert-Contains $deploy "atrust-lite-host.service.d/limits.conf" `
  "deploy must persist supervisor systemd resource limits"
Assert-Contains $deploy "atrust-lite-host.service.d/dns-facade.conf" `
  "deploy must persist the DNS facade startup redirect"
Assert-Contains $deploy "atrust-lite-log-prune.timer" `
  "deploy must persist bounded runtime log retention"
Assert-Contains $deploy "SystemMaxUse=64M" `
  "deploy must persist the journald size cap"

Assert-Contains $dnsFacadeRedirect 'CHAIN="ATRUST_DNS_FACADE"' `
  "DNS facade redirect must use a dedicated idempotent chain"
Assert-Contains $dnsFacadeRedirect 'self_redirect="${ATRUST_DNS_FACADE_SELF_REDIRECT:-0}"' `
  "DNS facade redirect must be gated by ATRUST_DNS_FACADE_SELF_REDIRECT defaulting to 0"
Assert-Before $dnsFacadeRedirect 'case "${self_redirect,,}" in' 'iptables -t nat -I OUTPUT 1' `
  "DNS facade redirect must check self-redirect gate before installing OUTPUT DNAT"
Assert-Contains $dnsFacadeRedirect 'iptables -t nat -D OUTPUT "${rule_number}"' `
  "DNS facade redirect must remove pre-existing jumps before reinstalling"
Assert-Contains $dnsFacadeRedirect '-j DNAT --to-destination "${dns_host}:${dns_port}"' `
  "DNS facade redirect must preserve the facade bind address on local OUTPUT"
Assert-Contains $dnsFacadeRedirect 'iptables -t nat -I OUTPUT 1 -d "${dns_host}/32"' `
  "DNS facade redirect must scope interception to the configured local resolver"

Assert-Contains $supervisor "fn dlopen" `
  "Rust supervisor must load the aTrust SDK dynamically"
Assert-Contains $supervisor "pub(super) struct Reactor" `
  "Rust supervisor must own the epoll data-plane reactor lifecycle"
Assert-Contains $supervisor "epoll_create1" `
  "Rust supervisor reactor must use Linux epoll"
Assert-Contains $supervisor "epoll_ctl" `
  "Rust supervisor reactor must manage socket interest via epoll_ctl"
Assert-Contains $supervisor "epoll_wait" `
  "Rust supervisor reactor must multiplex I/O via epoll_wait"
Assert-Contains $supervisor "Phase::Hello | Phase::Request => match s.handshake()" `
  "Rust supervisor reactor must implement SOCKS5 handshake handling"
Assert-Contains $supervisor "other.stream.shutdown(Shutdown::Write)?" `
  "Rust supervisor reactor must propagate TCP half-close with Shutdown::Write"
Assert-Contains $supervisor 'write_socks_gate_state("open")' `
  "Rust supervisor must open the host SOCKS gate after SOCKS is ready"
Assert-Contains $supervisor 'write_socks_gate_state("closed")' `
  "Rust supervisor must close the host SOCKS gate when SOCKS is unavailable"
Assert-Contains $supervisor 'for field in ["smsCode", "code"]' `
  "Rust supervisor must accept both SMS field names"
Assert-Contains $supervisor 'ATRUST_PENDING_SMS_TTL_SECONDS", "300"' `
  "Rust supervisor default SMS pending window must match the five-minute aTrust code lifetime"
Assert-Contains $supervisor "fn watchdog_tick_if_due(&mut self)" `
  "Rust supervisor must keep stale-session convergence in-process"
Assert-Contains $supervisor "ATRUST_HEALTH_DNS_PROBE_HOST" `
  "Rust supervisor must support an opt-in aTrust DNS data-plane health probe"
Assert-Contains $supervisor "ATRUST_HEALTH_SOCKS_PROBE_HOST" `
  "Rust supervisor must support an opt-in SOCKS data-plane health probe"
Assert-Contains $supervisor "ATRUST_KEEPALIVE_URLS" `
  "Rust supervisor must support optional in-tunnel keepalive traffic"
Assert-Contains $supervisor "fn keepalive_tick_if_due(&mut self)" `
  "Rust supervisor must keep keepalive traffic separate from status refreshes"
Assert-Contains $supervisor "fn parse_keepalive_target" `
  "Rust supervisor must parse keepalive targets without an external HTTP client"
Assert-Contains $supervisor "open_socks_tunnel_with_timeout" `
  "Rust supervisor keepalive must traverse the embedded SOCKS data path"
Assert-Contains $supervisor '"GET {} HTTP/1.1' `
  "Rust supervisor keepalive must send real HTTP traffic"
Assert-Contains $supervisor "struct OpenSslApi" `
  "Rust supervisor must support HTTPS without a runtime curl process"
Assert-Contains $supervisor "pub(super) struct SharedTlsContext" `
  "Rust supervisor must share a read-only OpenSSL context across TLS callers"
Assert-Contains $supervisor "OnceLock<Result<Arc<SharedTlsContext>, String>>" `
  "Rust supervisor must initialize SharedTlsContext once"
Assert-NotContains $supervisor "keepalive_curl_bin" `
  "Rust supervisor must not depend on runtime curl"
Assert-Contains $supervisor "fn check_data_plane(&self)" `
  "Rust supervisor watchdog must validate the real data plane"
Assert-Contains $supervisor "sdkConnected" `
  "Rust supervisor status must distinguish SDK state from usable data-plane state"
Assert-Contains $supervisor "dataPlane" `
  "Rust supervisor status must expose data-plane health"
Assert-Contains $supervisor "data-plane health failed" `
  "Rust supervisor must log data-plane health failures"
Assert-Contains $supervisor "fn hard_reset_runtime(&mut self" `
  "Rust supervisor must retain a last-resort reset for explicit lifecycle failures"
Assert-Contains $supervisor "fn recover_if_due(&mut self)" `
  "Rust supervisor must support in-place tunnel recovery"
Assert-Contains $supervisor "self.stop_xtunnel();" `
  "tunnel recovery must restart xtunnel without discarding a valid SDK session"
Assert-Contains $supervisor "if current.connected {" `
  "connect must check active SDK session state"
Assert-Contains $supervisor "if self.data_plane_healthy {" `
  "connect must not return connected without a healthy data plane"
Assert-Contains $supervisor "disconnect could not verify SDK logout" `
  "disconnect must force-reset the runtime if SDK logout verification stalls"
Assert-Contains $supervisor "ACTIVE_SOCKS_CLIENTS" `
  "Rust supervisor must cap active embedded SOCKS clients"
Assert-Contains $supervisor 'ATRUST_SOCKS_MAX_CLIENTS", "256"' `
  "Rust supervisor must leave enough headroom for OpenClash reconnect bursts"
Assert-Contains $supervisor "ATRUST_SOCKS_IO_TIMEOUT_SECONDS" `
  "Rust supervisor must bound idle SOCKS relay lifetime"
Assert-Contains $supervisor 'env_value("ATRUST_SOCKS_IO_TIMEOUT_SECONDS", "660")' `
  "Rust supervisor must default idle SOCKS relay timeout to 660 seconds"
Assert-Contains $supervisor "ATRUST_SOCKS_FALLBACK_DNS" `
  "Rust supervisor must support an opt-in DNS-over-TLS fallback for empty SOCKS lookups"
Assert-Contains $supervisor "TlsResponseMode::DnsFrame" `
  "Rust supervisor must use framed DNS over a certificate-verified TLS session"
Assert-Contains $supervisor "self.fallback.matches(&s.host)" `
  "Rust supervisor must restrict fallback DNS to explicitly allowlisted domains"
Assert-Contains $supervisor '"ATRUST_SOCKS_HANDSHAKE_TIMEOUT_SECONDS",' `
  "Rust supervisor must expire incomplete SOCKS handshakes quickly"
Assert-Contains $supervisor 'self.socks_handshake_timeout_seconds = value.parse().unwrap_or(10)' `
  "Rust supervisor must retain the ten-second SOCKS handshake fallback"
Assert-Contains $supervisor "peer.ip().is_loopback()" `
  "Rust supervisor must reserve loopback health-probe access at client capacity"
Assert-Contains $supervisor "socks_client_allowed(" `
  "Rust supervisor must enforce SOCKS client capacity with loopback exemption"
Assert-Contains $supervisor "static TUNNEL_GENERATION: AtomicU64" `
  "Rust supervisor must fence stale sessions and DNS callbacks with TUNNEL_GENERATION"
Assert-Contains $supervisor "generation == TUNNEL_GENERATION.load(Ordering::Acquire)" `
  "Rust supervisor must validate TUNNEL_GENERATION before permitting traffic"
Assert-Contains $supervisor '("GET", "/metrics")' `
  "Rust supervisor must expose Prometheus /metrics"
Assert-Contains $supervisor 'metrics::render()' `
  "Rust supervisor /metrics must render runtime and latency metrics"
Assert-Contains $supervisor '("GET", "/status?refresh=1")' `
  "Rust supervisor must support forced status refresh separate from cached /status"
Assert-Contains $supervisor 'error(409, "operation in progress")' `
  "Rust supervisor control plane must reject concurrent mutating operations with HTTP 409"
Assert-Contains $supervisor 'error(429, "rate limit exceeded")' `
  "Rust supervisor control plane must rate-limit SMS submissions with HTTP 429"
Assert-Contains $supervisor 'AuthCredentials::try_load(&self.path)' `
  "Rust supervisor control plane must hot-reload credentials per request and fail closed on read errors"
Assert-Contains $supervisor 'control.credentials.read()' `
  "Rust supervisor main loop must consume hot-reloaded credentials"
Assert-Contains $supervisor 'include_str!("control_ui.html")' `
  "Rust supervisor must embed the lightweight control UI"
Assert-Contains $supervisor "ATRUST_HELPER_WEB_UI" `
  "Rust supervisor must allow disabling the embedded Web UI"
Assert-Contains $supervisor "ATRUST_ALERT_WEBHOOK_URL" `
  "Rust supervisor must support optional edge alert webhooks"
Assert-Contains $supervisor "struct Cache" `
  "Rust supervisor DNS engine must maintain a bounded short-TTL micro-cache"
Assert-Contains $supervisor "flights: HashMap<Key, Flight<W>>" `
  "Rust supervisor DNS engine must coalesce concurrent lookups (single-flight)"
Assert-NotContains $supervisor "DEFAULT_MICROSOCKS_BIN" `
  "Rust supervisor must not depend on microsocks"

if ($controlUiBytes -gt 5120) {
  throw "embedded control_ui.html must be <= 5120 bytes (actual: $controlUiBytes)"
}
Assert-NotContains $controlUi "localStorage" `
  "embedded control_ui.html must not persist tokens in localStorage"
if ($controlUi -match 'https?://' -or $controlUi -match '\b\d{1,3}(?:\.\d{1,3}){3}\b') {
  throw "embedded control_ui.html must not contain hardcoded URLs or IP addresses"
}
Assert-Contains $controlUi "Bearer " `
  "embedded control_ui.html must authenticate with a user-supplied Bearer token"

Assert-Contains $vpnRun "atrust-lite-runtime:local" `
  "runner must default to the locally built runtime image"
Assert-Contains $vpnRun "-p 54680:54680" `
  "runner must publish only the helper API through Docker"
Assert-NotContains $vpnRun "-p 1080:1080" `
  "runner must not publish SOCKS directly through docker-proxy"
Assert-Contains $vpnRun 'atrust-lite-supervisor" "run"' `
  "runner must prefer the Rust supervisor"
Assert-Contains $socksGateSync "ATRUST_SOCKS_GATE_MODE" `
  "host SOCKS gate must support host-native mode"
Assert-Contains $socksGateSync 'mode=${MODE}' `
  "host SOCKS gate status must expose the active mode"
Assert-Contains $socksGateSync "ATRUST-SOCKS-GATE" `
  "host SOCKS gate must use a dedicated NAT chain"
Assert-Contains $socksGateSync 'if [[ "${MODE}" != "host" ]]; then' `
  "host SOCKS gate status must not inspect Docker and wake the daemon"
Assert-Contains $socksGateSync '! -i lo -p tcp' `
  "host SOCKS gate must not block local loopback probes"
Assert-Contains $liveCheck "embedded-socks" `
  "live check must verify embedded SOCKS"
Assert-Contains $liveCheck 'atrust_helper_request GET /status?refresh=1' `
  "live check must use /status?refresh=1 for Connected validation"
Assert-Contains $liveCheck '$status.dataPlane.status -eq "healthy"' `
  "live check must fail connected validation when data-plane probes are unhealthy"
Assert-Contains $disconnect "embedded SOCKS listener" `
  "disconnect script must verify embedded SOCKS shutdown"
Assert-Contains $requestSms "pending SMS host SOCKS gate should be closed" `
  "SMS request script must verify SOCKS stays closed before SMS succeeds"
Assert-Contains $submitSms "embedded SOCKS listener" `
  "SMS submit script must verify embedded SOCKS after connection"
Assert-NotContains $connectLite "ATRUST_TEST_PAGE_URLS" `
  "single-entry connect script must not expose page-probe toggles"

Assert-Contains (Read-RepoText '.gitignore') 'dist/' 'private OCI archives must be ignored'
foreach ($needle in @('copy_xtables_plugins', '/usr/lib/x86_64-linux-gnu/xtables', '/usr/lib/xtables', 'copy_non_glibc_deps')) {
  Assert-Contains $initRuntime $needle "initializer must stage xtables dependencies: $needle"
}
foreach ($needle in @('--from-root', '--atrust-deb', '--atrust-url', '--sha256', '--accept-upstream-license',
  '--compression', 'zstd -19 --long=27 -T0 --rm', 'zstd-ultra', 'zstd --ultra -22 --long=27 -T0 --rm',
  'layer.v1.tar+zstd', '--experimental-headless-shims', 'apply_headless_shims',
  'libQtSolutions_Service-head.so', 'libgio-2.0.so.0', 'libgobject-2.0.so.0', 'libmalloc_trim.so',
  '--experimental-prune-dead-libs', 'prune_dead_sangfor_libs',
  '--experimental-prune-plugins', 'prune_unused_sangfor_files', 'prune_gconv_modules',
  'prune_unreferenced_system_libs', 'dedupe_merged_usr_libs', 'gzip -n -9',
  'copy_xtables_plugins', 'build-atrust-lite-supervisor.sh', 'copy_non_glibc_deps', 'libxt_mark.so', 'libxt_multiport.so',
  'chroot "$root" "$loader"', 'libaTrustSDK.so', 'libaTrustCore.so', 'aTrustAgent', 'aTrustXtunnel-64',
  'oci-layout', 'index.json', 'blobs/sha256', 'diff_ids', 'Entrypoint', 'WorkingDir', 'StopSignal', 'Volumes',
  'ATRUST_AUTO_DETECT_IPTABLES=1', 'ATRUST_SOCKS_GATE_SELF_MANAGE=1', 'ATRUST_HELPER_REQUIRE_TOKEN=1',
  'ATRUST_DNS_FACADE_SELF_REDIRECT=0', 'ATRUST_SOCKS_IO_TIMEOUT_SECONDS=660',
  'ATRUST_AGENT_MALLOC_MMAP_THRESHOLD=16384', 'ATRUST_AGENT_MALLOC_TRIM_THRESHOLD=131072',
  'ATRUST_AGENT_MALLOC_TOP_PAD=65536', 'ATRUST_XTUNNEL_MALLOC_ARENA_MAX=2')) {
  Assert-Contains $buildOci $needle "OCI build invariant missing: $needle"
}
Assert-NotContains $buildOci 'ATRUST_XTUNNEL_NO_WATCHDOG' 'OCI build must leave ATRUST_XTUNNEL_NO_WATCHDOG opt-in'
Assert-NotContains $buildOci 'ATRUST_AGENT_MALLOC_TRIM_INTERVAL_SECONDS' 'OCI build must leave ATRUST_AGENT_MALLOC_TRIM_INTERVAL_SECONDS opt-in'
Assert-Before $buildOci 'apply_headless_shims "$experimental_headless_shims"' 'prune_unreferenced_system_libs "$root" "$supervisor"' 'headless shims must be applied before BFS library pruning'
Assert-Before $buildOci 'prune_dead_sangfor_libs "$root"' 'prune_unreferenced_system_libs "$root" "$supervisor"' 'dead Sangfor lib pruning must run before BFS library pruning'
foreach ($needle in @('libaTrustEnvReportor.so', 'libaTrustEnvChecker.so', 'libeaio_stub.so', 'libDefenserUpdate.so',
  'prune_dead_sangfor_libs', 'libnss3.so', 'gtk_launch', 'st_mtime_ns', 'os.replace',
  'libAuthCore.a', 'engines-3', 'ossl-modules', 'has_bundled_openssl11')) {
  Assert-Contains $initRuntime $needle "runtime slimming invariant missing: $needle"
}
Assert-NotContains $initRuntime 'dmidecode_processor_tool' 'prune_dead_sangfor_libs must not remove dmidecode_processor_tool'
Assert-NotContains $initRuntime '"libQt5*"' 'prune_unreferenced_system_libs must not blanket-allowlist libQt5*'
Assert-NotContains $buildOci 'gzip -n -1' 'OCI build must use gzip -n -9 instead of -1'
Assert-Before $buildOci 'rm -rf "$root/root"' 'tar --numeric-owner' 'scrub runtime state before packing'
Assert-NotContains $buildOci 'docker build' 'OCI layout must not require Docker'
Assert-Before $supervisor 'let cfg = Config::load();' 'configure_runtime_from_env(&cfg)' 'load startup config before network initialization'
Assert-Before $supervisor 'configure_runtime_from_env(&cfg)' 'Supervisor::new(cfg)' 'pass the initialized config into the supervisor'
Assert-Before $supervisor 'Reactor::start(&self.cfg)' 'install_dns_redirect(ip,' 'bind DNS inside reactor before installing DNAT'
Assert-Before ($supervisor -replace '\s+', ' ') 'Ok(true) => { if !s.valid() { return; }' 'self.hosts.lookup(&s.host)' 'recheck gate and generation before SOCKS CONNECT lookup'
Assert-NotContains $supervisor 'Command::new(&self.cfg.health_dns_query_bin)' 'DNS health must not invoke an external probe'
foreach ($needle in @('ATRUST_HELPER_REQUIRE_TOKEN', 'ATRUST_DNS_FACADE_DOMAINS', 'ATRUST_DNS_FACADE_MAX_WORKERS',
  'ATRUST_DNS_FACADE_SELF_REDIRECT', 'query_dns_udp', 'ATRUST_SOCKS_GATE_SELF_MANAGE', 'SOCKS_GATE_OPEN',
  'set_socks_gate(false)', 'socksGate', 'dnsFacade', 'ATRUST_XTUNNEL_GOMEMLIMIT', 'ATRUST_XTUNNEL_GOGC',
  'ATRUST_XTUNNEL_NO_WATCHDOG', 'ATRUST_XTUNNEL_MALLOC_ARENA_MAX', 'ATRUST_AGENT_MALLOC_TRIM_INTERVAL_SECONDS',
  'ATRUST_AGENT_MALLOC_MMAP_THRESHOLD', 'ATRUST_AGENT_MALLOC_TRIM_THRESHOLD',
  'ATRUST_AGENT_MALLOC_TOP_PAD', 'SIGKILL')) {
  Assert-Contains $supervisor $needle "supervisor invariant missing: $needle"
}
foreach ($script in @($connectLite, $liveCheck, $requestSms, $submitSms, $disconnect)) {
  Assert-Contains $script '[string]$PveHost' 'operator scripts must accept PveHost'
  Assert-Contains $script '[string]$Ctid' 'operator scripts must accept Ctid'
  Assert-NotContains $script 'urllib.request' 'HTTP requests belong in the shared prelude'
}
foreach ($script in @($liveCheck, $requestSms, $submitSms, $disconnect)) {
  Assert-Contains $script 'atrust_helper_request GET /status' 'use the shared status request'
}
foreach ($needle in @('ATRUST_LITE_PVE_HOST', 'ATRUST_LITE_PVE_CTID', 'pve-oci', 'pct exec "${pve_ctid}" -- /bin/sh -lc "$1"',
  'rss_kib=%s mem_current_kib=%s pids_current=%s', 'atrust_helper_request()')) {
  Assert-Contains $opsCommon $needle "PVE prelude invariant missing: $needle"
}
foreach ($needle in @('scripts/supervisor', 'build-atrust-lite-supervisor.sh')) {
  Assert-Contains $buildImagePs $needle "PowerShell image build must stage modular supervisor files: $needle"
}
Assert-Contains $deploy '$remoteScriptsDir/supervisor' 'deploy must upload modular supervisor files'
Assert-Contains $buildImageSh 'scripts/supervisor' 'local image build must check modular supervisor directory'
foreach ($doc in @($readme, $design)) {
  Assert-Contains $doc 'build-oci-tar.sh' 'document OCI packaging'
  Assert-Contains $doc 'ATRUST_DNS_FACADE_DOMAINS' 'document opt-in embedded DNS'
  Assert-Contains $doc '--experimental-prune-plugins' 'document experimental plugin pruning'
  Assert-Contains $doc '--compression' 'document OCI compression selector'
  Assert-Contains $doc 'zstd' 'document zstd OCI layer compression'
  Assert-Contains $doc 'zstd-ultra' 'document zstd-ultra OCI layer compression'
  Assert-Contains $doc '--long=27' 'document zstd long-range dictionary window'
  Assert-Contains $doc '--experimental-prune-dead-libs' 'document experimental dead Sangfor library pruning'
  Assert-Contains $doc '--experimental-headless-shims' 'document experimental headless shims'
  Assert-Contains $doc 'libQtSolutions_Service-head.so' 'document Service headless shim'
  Assert-Contains $doc 'libgio-2.0.so.0' 'document GIO headless shim'
  Assert-Contains $doc 'libgobject-2.0.so.0' 'document GObject headless shim'
  Assert-Contains $doc 'libmalloc_trim.so' 'document optional malloc_trim preload shim'
  Assert-Contains $doc 'libaTrustEnvReportor.so' 'document protected compliance plugin'
  Assert-Contains $doc 'ATRUST_XTUNNEL_NO_WATCHDOG' 'document opt-in watchdog disable flag'
  Assert-Contains $doc 'ATRUST_XTUNNEL_MALLOC_ARENA_MAX' 'document xtunnel malloc arena cap'
  Assert-Contains $doc 'ATRUST_AGENT_MALLOC_MMAP_THRESHOLD=16384' 'document tuned agent malloc mmap threshold'
  Assert-Contains $doc 'ATRUST_AGENT_MALLOC_TRIM_INTERVAL_SECONDS' 'document opt-in agent malloc_trim interval'
  Assert-Contains $doc '/metrics' 'document Prometheus metrics endpoint'
}

Assert-Contains (Read-RepoText 'scripts/experimental/headless_gio.c') 'g_set_error_literal' 'GIO headless stub must populate GLib GError on NULL/FALSE returns'
Assert-Contains (Read-RepoText 'scripts/experimental/build-headless-shims.sh') 'libglib-2' 'GIO headless stub build must link against libglib-2.0.so.0'

Write-Host "aTrust lite runtime invariants passed"
