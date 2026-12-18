# aTrust Lite Gateway

> 中文版: [README.zh-CN.md](README.zh-CN.md)

Minimal SDK-only Sangfor aTrust runtime. A Rust supervisor wraps the aTrust SDK
login flow, starts Core/Xtunnel on demand, and exposes an embedded SOCKS5
listener only after the VPN tunnel is connected.

This repository does not redistribute Sangfor aTrust binaries, SDK libraries,
licenses, credentials, or prebuilt images containing them. Both supported setup
paths initialize the aTrust runtime locally from a user-provided official
`.deb` file or HTTPS download URL.

## Included

- `scripts/atrust-lite-supervisor.rs` and `scripts/supervisor/`: modular
  zero-crate Rust supervisor (`config`, `control`, `dns`, `metrics`, `reactor`,
  `sdk`, `sys_linux`, `tls`, and embedded `<5 KB` `control_ui.html`), compiled
  directly with `rustc` (`-C lto=thin -C codegen-units=1 -C panic=abort`). It
  runs the helper API, SMS flow, aTrust Core/Xtunnel lifecycle, stale-session
  watchdog, optional in-tunnel keepalive, Prometheus `/metrics`, optional alert
  webhooks, and a single-threaded level-triggered `epoll` SOCKS5 + DNS reactor.
- `scripts/init-atrust-runtime.sh`: local-only initializer that extracts a
  licensed upstream aTrust `.deb` into a minimal runtime root.
- `scripts/build-runtime-image.sh`: local Docker image build wrapper.
- `scripts/install-host-native.sh`: host-native installer without Docker.
- `scripts/Dockerfile.scratch` and `scripts/Dockerfile.slim`: optional image
  recipes that consume a locally generated `atrust-lite-root/`.
- `scripts/atrust-vpn-run.sh`: optional Docker runtime launcher.
- `scripts/atrust-socks-gate-sync.sh`: host-side fail-closed SOCKS gate.
- `scripts/*-atrust-lite*.ps1`: Windows-side deploy, connect, SMS,
  disconnect, image-build, and live-check commands.
- `docs/design.md`: implementation notes and verification rules.

Stable data path:

```text
operator script -> Rust supervisor API -> aTrust SDK/Core/Xtunnel -> embedded SOCKS5
```

## Requirements

- A Linux gateway host with systemd, iptables, and `/dev/net/tun`.
- Licensed access to the upstream Sangfor aTrust Linux `.deb`.
- Rust `rustc` plus a C linker on the build/install host, unless you pass a
  prebuilt `atrust-lite-supervisor` binary. The prebuilt path leaves no compiler
  toolchain on the gateway.
- For scratch or host-native runtime roots, the build/install host must provide
  common aTrust shared-library dependencies such as `libx11-6`, `libxtst6`,
  `libproxy1v5`, `libharfbuzz0b`, and `libgl1`. The host-native installer
  installs these automatically on apt-based systems. URL-based initialization
  additionally needs host-side `curl` or `wget`.
- Docker only if you choose the image deployment path.
- PowerShell and OpenSSH only if you use the Windows-side operator scripts.

## Preflight

Run the doctor on the target Linux gateway before installing:

```bash
sudo bash scripts/doctor-atrust-lite.sh \
  --atrust-deb ./aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256>
```

For URL-based local initialization:

```bash
sudo bash scripts/doctor-atrust-lite.sh \
  --atrust-url https://example.invalid/aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256>
```

The URL is intentionally user-supplied. This project does not hard-code a
Sangfor download URL or mirror aTrust packages.

## Package Validation

For a local `--atrust-deb`, the doctor checks that the file exists, optionally
matches `--sha256`, is a readable Debian package, and contains the expected
aTrust SDK/Core payload paths:

- `/usr/share/sangfor/aTrust/resources/bin/aTrustAgent`
- `/usr/share/sangfor/aTrust/resources/bin/aTrustXtunnel-64`
- `/usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so`
- `/usr/share/sangfor/aTrust/resources/bin/plugins/aTrustCore/libaTrustCore.so`

For `--atrust-url`, the doctor does not download the package. It only validates
that the URL is HTTPS, a downloader exists, and the provided SHA-256 is shaped
correctly. The install and image-build flows then download locally, verify the
SHA-256, extract the package, fail if the required aTrust files are missing,
prune GUI resources, and check shared-library completeness before producing a
runtime root.

## Prebuilt Supervisor

GitHub Releases may provide `atrust-lite-supervisor` binaries built from this
repository's Rust source. These artifacts contain only the open source
supervisor; they do not contain Sangfor aTrust binaries, SDK libraries,
credentials, runtime roots, or images.

Use a prebuilt supervisor to avoid installing Rust on the gateway:

```bash
sudo bash scripts/install-host-native.sh \
  --atrust-deb ./aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256> \
  --supervisor-bin ./atrust-lite-supervisor \
  --accept-upstream-license
```

## Host-Native Install

Install directly on the gateway without Docker:

```bash
sudo bash scripts/install-host-native.sh \
  --atrust-deb ./aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256> \
  --accept-upstream-license
```

Equivalent URL-based local initialization:

```bash
sudo bash scripts/install-host-native.sh \
  --atrust-url https://example.invalid/aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256> \
  --accept-upstream-license
```

Fill the root-only helper config on the gateway:

```bash
sudoedit /srv/atrust-vpn/root/.atrust-lite/helper.env
sudo systemctl restart atrust-lite-host.service
```

Minimum `helper.env`:

```dotenv
ATRUST_SERVER=https://connect.example:443
ATRUST_USERNAME=alice
ATRUST_PASSWORD=change-me
ATRUST_HELPER_TOKEN=change-me
```

Optional keepalive traffic can be configured in `/etc/atrust-vpn/runtime.env`.
Use an internal endpoint that is safe to receive an unauthenticated `GET`
periodically. After the data plane is healthy, the Rust supervisor opens a SOCKS
tunnel, sends the request, and requires a valid HTTP status line. HTTPS endpoints
are verified against the runtime CA bundle. Redirects are not followed, and curl
is not required in the runtime.

```dotenv
ATRUST_KEEPALIVE_URLS=https://internal.example.com/
ATRUST_KEEPALIVE_INTERVAL_SECONDS=60
ATRUST_KEEPALIVE_TIMEOUT_SECONDS=8
```

The embedded SOCKS server defaults to 256 external clients, a 10-second
incomplete-handshake timeout, and a 660-second idle relay timeout. These can be
overridden with `ATRUST_SOCKS_MAX_CLIENTS`,
`ATRUST_SOCKS_HANDSHAKE_TIMEOUT_SECONDS`, and
`ATRUST_SOCKS_IO_TIMEOUT_SECONDS` in the same runtime environment file.

SOCKS5 domain lookups query the tunnel resolver directly (with `/etc/hosts`
support, single-flight coalescing, and a bounded short-TTL micro-cache),
avoiding the need for local self-redirect DNAT on normal traffic.

Optional edge alert webhooks can be configured with `ATRUST_ALERT_WEBHOOK_URL`,
`ATRUST_ALERT_WEBHOOK_TOKEN`, and `ATRUST_ALERT_COOLDOWN_SECONDS` (default
`900`). The control plane serves a lightweight `<5 KB` mobile-friendly Web MFA
console on `/` and `/ui` when `ATRUST_HELPER_WEB_UI=1` (default on; token is
held only in browser `sessionStorage`, never `localStorage`).

The control plane keeps `/status` non-blocking by returning the latest cached
snapshot; append `?refresh=1` for a live refresh. Concurrent mutating actions
return HTTP `409 Conflict`, and `/submit-sms` rate-limits bursts with HTTP
`429 Too Many Requests`. Authenticated Prometheus/OpenMetrics output is served
at `GET /metrics`.

If aTrust's resolver intentionally returns no address for a company hostname
that is nevertheless reachable through the tunnel, the embedded SOCKS server
can use an allowlisted DNS-over-TLS fallback. The normal aTrust answer always
wins; fallback runs only for an empty or failed lookup, only for the configured
domain suffixes, and verifies the resolver certificate.

```dotenv
ATRUST_SOCKS_FALLBACK_DNS=223.5.5.5:853
ATRUST_SOCKS_FALLBACK_TLS_NAME=dns.alidns.com
ATRUST_SOCKS_FALLBACK_DOMAINS=internal.example.com,corp.example.net
```

When the gateway has a local DNS facade on a non-standard port, keep the
chroot resolver off LAN DNS interception. If local OUTPUT interception is
explicitly required, set `ATRUST_DNS_FACADE_SELF_REDIRECT=1` (defaults to `0`)
to install an idempotent OUTPUT DNAT before the supervisor starts:

```dotenv
ATRUST_BOOTSTRAP_DNS_PRIMARY=192.0.2.10
ATRUST_BOOTSTRAP_DNS_SECONDARY=192.0.2.10
ATRUST_DNS_FACADE_PORT=5354
ATRUST_DNS_FACADE_SELF_REDIRECT=0
```

Both resolver addresses should be the facade host. The redirect is disabled
when `ATRUST_DNS_FACADE_SELF_REDIRECT` is off or `ATRUST_DNS_FACADE_PORT` is
unset.

The host installer also enables an hourly log-prune timer. Closed aTrust logs
are retained for at most 7 days and capped at 256 MiB; supervisor state logs
are capped at 64 MiB. Recently modified and open files are never removed.
Persistent journald storage is capped at 64 MiB. Override the file caps with
`ATRUST_VENDOR_LOG_MAX_BYTES`, `ATRUST_STATE_LOG_MAX_BYTES`, and
`ATRUST_LOG_MAX_AGE_DAYS` in `/etc/atrust-vpn/runtime.env`.

## Local Image Build

Build an image on a machine that is allowed to access the upstream aTrust
package:

```bash
bash scripts/build-runtime-image.sh \
  --atrust-deb ./aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256> \
  --accept-upstream-license \
  --tag atrust-lite-runtime:local
```

Equivalent URL-based initialization:

```bash
bash scripts/build-runtime-image.sh \
  --atrust-url https://example.invalid/aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256> \
  --accept-upstream-license
```

Run the local image:

```bash
sudo env ATRUST_IMAGE=atrust-lite-runtime:local bash scripts/atrust-vpn-run.sh
```

## Proxmox VE 9.1 OCI (Mode A)

Build locally on an amd64 Linux host with the runtime dependencies, iptables,
GNU tar, gzip, binutils, Python 3 and Rust (or `--supervisor-bin`). Root is
needed to check ELF dependencies inside the staging chroot. No Docker daemon
or running container is needed.

```bash
sudo bash scripts/build-oci-tar.sh --atrust-deb ./aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256> --accept-upstream-license
# Alternatively, stage an existing trusted, initialized runtime root:
sudo bash scripts/build-oci-tar.sh --from-root /opt/atrust-lite-host-root
```

`build-oci-tar.sh` applies zero-risk slimming (removing known-unmapped GUI/tool
binaries and `libAuthCore.a`, trimming `gconv` modules, pruning unreferenced
system libraries outside the narrow `DT_NEEDED`/`dlopen` allowlist—allowing
unused OpenSSL 3 libraries, `engines-3`, `ossl-modules`, and shadowed system
`libcrypto.so.1.1` to be reclaimed when bundled OpenSSL 1.1 is present—and
deduplicating merged-`/usr` `/lib` copies, including patch-skewed regular ELF
pairs by keeping the newer `mtime`, or `/lib` on tie) and packs the layer with
`gzip -n -9` by default. Pass `--compression zstd` for `zstd -19 --long=27 -T0`
or `--compression zstd-ultra` for `zstd --ultra -22 --long=27 -T0` (both emit
`application/vnd.oci.image.layer.v1.tar+zstd`, natively supported by PVE 9.1).

To opt into removing verified-dead legacy Sangfor libraries (`resources/bin/`
NSS/NSPR, UKey/PKCS#11, orphaned libs, and `gtk_launch`), pass
`--experimental-prune-dead-libs`. To opt into removing non-core vendor plugins,
pass `--experimental-prune-plugins <comma-separated-so-names>` (core and
compliance plugins—including `libaTrustEnvReportor.so` and
`libaTrustEnvChecker.so`—are always protected; optional `libDefenserUpdate.so`
may be pruned explicitly, and pruning `libEAIOSDKWrapper.so` also removes its
exclusive `libeaio_stub.so` dependency). To opt into replacing GUI/ICU/X11/GLib
libraries with local headless replacement `.so` shims before BFS pruning (so
orphaned `libQt5Widgets`/`libQt5Gui`/`libQt5Network`/`libGL*`/font/GIO
libraries cascade-prune), pass `--experimental-headless-shims <dir>`. Supported
artifacts include `libQtSolutions_SingleApplication-head.so`,
`libQtSolutions_Service-head.so`, `libicudata.so.72.1`, `libX11.so.6`,
`libXtst.so.6`, `libgio-2.0.so.0`, `libgobject-2.0.so.0`, and optional preload
helper `libmalloc_trim.so` (installed to `/opt/atrust-lite/libmalloc_trim.so`).

`--atrust-url <https-url>` can replace `--atrust-deb`. Import the local
`dist/atrust-lite-oci.tar` (or `--output` path) with PVE 9.1 `pct create` as
an **unprivileged OCI LXC**. Provide `/dev/net/tun`, network administration
inside the container, and persistent storage for `/root` and
`/usr/share/sangfor/.aTrust`. Keep the archive private. The Rust supervisor
runs as PID 1 without systemd or a sidecar. Provision the root-only
`/root/.atrust-lite/helper.env` after import. The image sets
`ATRUST_HELPER_REQUIRE_TOKEN=1` (empty token returns HTTP 401),
`ATRUST_SOCKS_GATE_SELF_MANAGE=1` (container INPUT rule),
`ATRUST_DNS_FACADE_SELF_REDIRECT=0`, `ATRUST_SOCKS_IO_TIMEOUT_SECONDS=660`,
`ATRUST_AGENT_MALLOC_ARENA_MAX=2`, `ATRUST_AGENT_MALLOC_MMAP_THRESHOLD=16384`,
`ATRUST_AGENT_MALLOC_TRIM_THRESHOLD=131072`, `ATRUST_AGENT_MALLOC_TOP_PAD=65536`,
`ATRUST_XTUNNEL_MALLOC_ARENA_MAX=2`, and `ATRUST_LOG_TRIM_ENABLED=1`. Optional
`ATRUST_XTUNNEL_NO_WATCHDOG` and `ATRUST_AGENT_MALLOC_TRIM_INTERVAL_SECONDS`
stay off by default (opt-in only; `ATRUST_XTUNNEL_NO_WATCHDOG` should be
re-verified after upstream upgrades, and `malloc_trim` periodic trimming uses
`/opt/atrust-lite/libmalloc_trim.so` when installed). Restrict helper HTTP to a
trusted management network.

For operator commands use `-PveHost <ssh-host> -Ctid <id>` together, or set
`ATRUST_LITE_PVE_HOST` and `ATRUST_LITE_PVE_CTID`. The SSH host needs Python 3
and direct access to the container helper. Pass `-HostName <container-ip>`
for DHCP or to override the static address from `pct config`.

### Embedded DNS facade

Set `ATRUST_DNS_FACADE_PORT` above zero and `ATRUST_DNS_FACADE_DOMAINS` to a
comma- or whitespace-separated suffix list to enable UDP and TCP inside the
`epoll` reactor. Concurrent identical queries share a single upstream flight
(single-flight) and successful `A`/`NXDOMAIN` replies use a bounded short-TTL
micro-cache (up to 1024 entries, capped by `ATRUST_DNS_FACADE_TTL`). Set
`ATRUST_DNS_FACADE_ALLOWED_CLIENTS` to the allowed IPv4 addresses (empty permits
all). Other `ATRUST_DNS_FACADE_` settings and defaults: `BIND=0.0.0.0`,
`UPSTREAM_HOST=198.18.255.1`, `UPSTREAM_PORT=53`, `TTL=5`, `TIMEOUT_MS=1000`,
`MAX_WORKERS=64`, `ALLOW_FAKE_IP=0` and `SELF_REDIRECT=0`. Only private IPv4
answers are returned unless fake-IP space is enabled. For self-redirect, set
`ATRUST_BOOTSTRAP_DNS_PRIMARY` to a local IPv4 address served by the facade,
distinct from the upstream on port 53, and include local clients in the
allowlist. Restart to change networking or listener settings.

## Operator Commands

Configure the gateway SSH target on your workstation:

```powershell
$env:ATRUST_LITE_HOST = "<gateway-host>"
$env:ATRUST_LITE_SSH_USER = "root"
$env:ATRUST_LITE_SSH_IDENTITY = "<path-to-key>"
```

Request SMS, submit the received code, validate, and disconnect:

```powershell
npm run request-sms
npm run submit-sms -- -SmsCode <sms-code>
npm run live -- -Expect Connected
npm run disconnect
```

Direct helper API calls are also supported from any shell on the gateway:

```bash
token="$(awk -F= '/^ATRUST_HELPER_TOKEN=/{print $2}' /srv/atrust-vpn/root/.atrust-lite/helper.env)"
curl -fsS -H "Authorization: Bearer ${token}" http://127.0.0.1:54680/status
curl -fsS -H "Authorization: Bearer ${token}" "http://127.0.0.1:54680/status?refresh=1"
curl -fsS -H "Authorization: Bearer ${token}" http://127.0.0.1:54680/metrics
curl -fsS -X POST -H "Authorization: Bearer ${token}" http://127.0.0.1:54680/connect
curl -fsS -X POST -H "Authorization: Bearer ${token}" \
  -d '{"smsCode":"123456"}' http://127.0.0.1:54680/submit-sms
```

Remote image build from Windows:

```powershell
npm run build-image -- -HostName <gateway-host> -User <ssh-user> `
  -AtrustDeb .\aTrustInstaller_amd64.deb `
  -Sha256 <expected-sha256> `
  -AcceptAtrustLicense
```

## Troubleshooting

- `one of --atrust-deb or --atrust-url is required`: provide an official aTrust
  Linux package locally or as a user-supplied HTTPS URL.
- `rustc is required`: install Rust on the build host or pass
  `--supervisor-bin` with a compatible prebuilt supervisor.
- `compiled supervisor requires GLIBC_*`: rebuild the supervisor on an older
  compatible userspace, or use a release binary built for your runtime root.
- keepalive failures: verify that each configured URL uses `http://` or
  `https://`, resolves inside aTrust, accepts an HTTP `GET`, and (for HTTPS) has
  a certificate trusted by the runtime CA bundle.
- Docker starts unexpectedly in host-native mode: disable legacy local units
  that reference Docker, especially `atrust-openclash-route-sync.*`.
- `dataPlane.status` is `unhealthy`: check the configured DNS/SOCKS health
  probe hosts and verify that the aTrust tunnel device is up.

## Security Notes

- MFA is not bypassed or weakened.
- OTP values are accepted only as explicit user input and are not stored.
- SOCKS is exposed only after connected state is verified.
- `/status` must not wake the SDK or start aTrust processes while idle.
- Keepalive URLs are local runtime settings and are never committed by this
  project.
- Credentials, tokens, internal domains, and routing policy stay in local
  runtime configuration.

## Validation

```powershell
npm test
```

## License

MIT
