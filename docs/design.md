# aTrust Lite Gateway Design

Last updated: 2026-12-19

This document describes an SDK-only Sangfor aTrust SOCKS runtime. The public
repository contains open source supervisor code, runtime glue, local
initializers, image recipes, host-native systemd templates, and operator
scripts. It does not redistribute Sangfor aTrust binaries, SDK libraries,
licenses, credentials, extracted runtime roots, or prebuilt images containing
Sangfor content.

## Goal

Provide a small, auditable workflow for a dedicated Linux gateway that can:

1. stay idle with only the Rust supervisor running;
2. request SMS verification only when the operator explicitly asks;
3. accept a user-provided SMS code without storing or logging OTP values;
4. start aTrust Core/Xtunnel on demand;
5. expose an embedded SOCKS5 endpoint after the VPN tunnel is ready;
6. converge stale externally-expired sessions back to a closed host gate;
7. optionally emit lightweight in-tunnel keepalive traffic through SOCKS;
8. return to low-resource idle after disconnect or SMS timeout.

The managed runtime does not use browser automation, mailbox polling, GUI
automation, VNC, noVNC, Dante, a runtime package installer, Python watchdogs,
or a second SOCKS daemon.

## Distribution Boundary

The upstream aTrust package is a user-supplied input. Setup accepts either:

- `--atrust-deb <path>` for a local official package; or
- `--atrust-url <https-url>` for a local download performed by the user.

`--accept-upstream-license` is required so the extraction step is explicit.
`--sha256 <hex>` is supported for reproducible package verification.
The repository does not embed a fixed upstream package URL. Users may provide
their own authorized HTTPS URL at install time, and the download still happens
only on the user's machine.

For a local `--atrust-deb`, the preflight doctor verifies the file, optional
SHA-256, Debian archive readability, and the expected aTrust runtime payload
paths when `dpkg-deb` is available. For `--atrust-url`, the doctor intentionally
does not download the package; package hash and payload validation happen during
the local install or image-build initializer after the user's machine downloads
the package.

The extraction happens on the user's build/install host:

```text
official aTrust deb -> local init script -> local atrust-lite-root/
```

Generated roots and images can contain Sangfor binaries, but they are local
artifacts created by the user. They are not committed, published, or pushed by
this project.

GitHub Release artifacts, when produced, are limited to the open source Rust
supervisor binary and checksums. They must not include Sangfor binaries, SDK
libraries, extracted runtime roots, credentials, or images.

Recent aTrust Linux packages place vendor libraries such as Boost under
`/usr/share/sangfor/aTrust/resources/lib` and also rely on a small set of distro
shared libraries, including `libx11-6`, `libxtst6`, `libproxy1v5`,
`libharfbuzz0b`, and `libgl1` on Debian/Ubuntu-family systems. The
initializer copies host-provided shared libraries into scratch or host-native
runtime roots and fails fast if required libraries are still missing. The slim
image recipe installs those distro libraries in the final Debian base.

## Runtime Model

The supervisor is the only managed long-running process in idle state. It is
organized as a zero-crate modular Rust codebase (`scripts/atrust-lite-supervisor.rs`
plus `scripts/supervisor/{config,control,dns,metrics,reactor,sdk,sys_linux,tls}.rs`
and embedded `<5 KB` `control_ui.html`), compiled directly via `rustc` with
`-C lto=thin -C codegen-units=1 -C panic=abort`. It owns the non-blocking
helper API, embedded Web MFA console, Prometheus `/metrics`, optional edge alert
webhooks, SDK interaction, Core/Xtunnel lifecycle, SMS TTL, optional
connected-signal hook, a single-threaded level-triggered `epoll` data-plane
reactor (embedded SOCKS5 + DNS facade + direct tunnel DNS client with
single-flight coalescing and bounded short-TTL micro-cache), a shared read-only
OpenSSL context (`SharedTlsContext`), SOCKS gate state, a stale-session
watchdog, and optional in-tunnel keepalive traffic.

Key data-plane invariants:

- `TUNNEL_GENERATION` fences in-flight SOCKS sessions and DNS/DoT completions
  across tunnel restarts and disconnects.
- TCP half-close is propagated symmetrically via `Shutdown::Write`.
- SOCKS5 resolves domains directly against the tunnel DNS upstream (with
  `/etc/hosts` lookup and allowlisted DoT fallback), avoiding self-redirect
  OUTPUT DNAT loops.
- Control-plane `GET /status` returns a cached snapshot without blocking on SDK
  calls; `GET /status?refresh=1` triggers a live probe. Concurrent mutating
  requests return HTTP `409 Conflict`, and `/submit-sms` rate-limits bursts with
  HTTP `429 Too Many Requests`.
- Credentials hot-reload per request; `GET /metrics` requires auth and exposes
  runtime gauges and DNS/keepalive latency histograms.
- `GET /` and `GET /ui` serve `control_ui.html` (`<= 5120` bytes, no
  `localStorage`, no hardcoded URLs/IPs) when `ATRUST_HELPER_WEB_UI=1`.

| State | Expected processes | SOCKS host gate | Notes |
|---|---|---|---|
| Idle | `atrust-lite-supervisor` | closed | `/status` must not wake aTrustCore |
| Pending SMS | supervisor plus `aTrustCore` | closed | expires after the configured SMS TTL |
| Connected | supervisor, `aTrustCore`, `aTrustXtunnel` | open | embedded SOCKS5 handles TCP connect |

The stable data path is:

```text
operator script -> Rust supervisor API -> aTrust SDK/Core/Xtunnel -> embedded SOCKS5
```

## Docker Mode

Docker is optional. `scripts/build-runtime-image.sh` creates a temporary build
context, runs `scripts/init-atrust-runtime.sh` into
`atrust-lite-root/`, compiles or copies `atrust-lite-supervisor`, and builds one
of the local image recipes:

- `scripts/Dockerfile.scratch`: final image starts from `scratch`.
- `scripts/Dockerfile.slim`: final image starts from `debian:bookworm-slim` for
  debugging and compatibility.

Both Dockerfiles consume `COPY atrust-lite-root/ /`. They do not pull an aTrust
source image and do not download aTrust content during `docker build`.

The optional `scripts/atrust-vpn-run.sh` publishes only the helper API through
Docker. The SOCKS port is guarded by host iptables and is opened only after the
supervisor reports connected state.

## Host-Native Mode

`scripts/install-host-native.sh` installs without Docker:

1. run the local initializer into `/opt/atrust-lite-host-root`;
2. compile or copy `atrust-lite-supervisor` into that chroot;
3. install `atrust-lite-host-run` and the SOCKS gate script;
4. create `atrust-lite-host.service`;
5. create `atrust-socks-gate-sync.service` and path unit.

`scripts/atrust-lite-host-run.sh` bind-mounts `/dev`, `/proc`, `/sys`, and the
persistent state root into the runtime chroot, then executes:

```text
/opt/atrust-lite/atrust-lite-supervisor run
```

The default persistent state root is `/srv/atrust-vpn/root`; inside the chroot
it appears as `/root`.

The host installer enables `atrust-lite-log-prune.timer`. It removes only
closed `*.log*` files, protects recently modified files, and enforces bounded
age and size for vendor and supervisor logs. A journald drop-in bounds system
logs independently. Neither policy removes credentials or aTrust session
state.

## PVE 9.1 OCI Mode

`scripts/build-oci-tar.sh` builds a single-layer OCI Image Layout archive
compressed with `gzip -n -9` by default, `zstd -19 --long=27 -T0` via
`--compression zstd`, or `zstd --ultra -22 --long=27 -T0` via
`--compression zstd-ultra` (both using
`application/vnd.oci.image.layer.v1.tar+zstd`), for native unprivileged LXC
import. Both a licensed local package and a trusted `--from-root` use a fresh
staging root, xtables plugins (including `libxt_mark.so` and
`libxt_multiport.so`), a freshly installed supervisor and staged ELF checks.
Zero-risk slimming removes known-unmapped Sangfor GUI/diagnostic binaries and
`libAuthCore.a`, trims `gconv` modules, prunes unreferenced system libraries
outside a narrow `DT_NEEDED`/`dlopen` allowlist (omitting blanket `libQt5*`,
and reclaiming unreferenced OpenSSL 3 libraries, `engines-3`, `ossl-modules`,
and shadowed system `libcrypto.so.1.1` when bundled
`resources/bin/libssl.so.1.1` + `libcrypto.so.1.1` exist), and deduplicates
merged-`/usr` `/lib` copies into relative symlinks (including patch-skewed
regular ELF pairs by retaining the newer `mtime`, or `/lib` on tie, in
`/usr/lib/x86_64-linux-gnu/` before linking). Exact filename/symlink matches
take precedence over SONAME aliases so unlinked sibling library copies are
reclaimed. Opt-in `--experimental-prune-dead-libs` removes 23 verified-dead
legacy `resources/bin/` files (NSS/NSPR, UKey/PKCS#11, orphaned libraries, and
`gtk_launch`). Optional non-core vendor plugins may be removed explicitly via
`--experimental-prune-plugins <comma-separated-so-names>` (core plugins,
including `libaTrustEnvReportor.so` and `libaTrustEnvChecker.so`, are refused;
optional `libDefenserUpdate.so` is allowed; pruning `libEAIOSDKWrapper.so` also
removes its exclusive `libeaio_stub.so` dependency). Optional
`--experimental-headless-shims <dir>` installs local headless replacements
(`libQtSolutions_SingleApplication-head.so`, `libQtSolutions_Service-head.so`,
`libicudata.so.72.1`, `libX11.so.6`, `libXtst.so.6`, `libgio-2.0.so.0`,
`libgobject-2.0.so.0`) before BFS pruning so orphaned GUI/graphics/network/GIO
libraries cascade-prune automatically, and installs optional
`libmalloc_trim.so` to `/opt/atrust-lite/libmalloc_trim.so` (`0755`). The
builder removes runtime homes, sessions, logs and temporary state and resets
local host/resolver files before packing. Use only a dedicated runtime root, not
a general-purpose machine filesystem.

The Rust supervisor is PID 1. `ATRUST_AUTO_DETECT_IPTABLES=1` selects the
backend before network initialization. `ATRUST_HELPER_REQUIRE_TOKEN=1` rejects
requests without a configured token; `ATRUST_SOCKS_GATE_SELF_MANAGE=1` owns
the non-loopback INPUT reject rule inside the container. The image defaults
`ATRUST_DNS_FACADE_SELF_REDIRECT=0`, `ATRUST_SOCKS_IO_TIMEOUT_SECONDS=660`,
`ATRUST_AGENT_MALLOC_ARENA_MAX=2`, `ATRUST_AGENT_MALLOC_MMAP_THRESHOLD=16384`,
`ATRUST_AGENT_MALLOC_TRIM_THRESHOLD=131072`, `ATRUST_AGENT_MALLOC_TOP_PAD=65536`,
`ATRUST_XTUNNEL_MALLOC_ARENA_MAX=2`, and `ATRUST_LOG_TRIM_ENABLED=1`. Memory and
firewall start closed regardless of the persisted gate file. Loopback probes
can run before opening. External SOCKS clients are checked at accept and again
before CONNECT lookup and reply. `/status` exposes `socksGate`, `dnsFacade`,
`cgroupMemoryBytes`, `cgroupMemoryPeakBytes`, and `recoveryAttempts` alongside
SDK health. SIGTERM stops listeners and gives vendor children up to three
seconds to exit.

Only server, token, username, password and domain reload per request. Optional
`ATRUST_XTUNNEL_GOMEMLIMIT`, `ATRUST_XTUNNEL_GOGC`,
`ATRUST_XTUNNEL_MALLOC_ARENA_MAX`, and opt-in `ATRUST_XTUNNEL_NO_WATCHDOG` (off
by default; re-verify on upstream vendor binary upgrades) apply to the tunnel
child. Opt-in `ATRUST_AGENT_MALLOC_TRIM_INTERVAL_SECONDS` stays off by default
and drives periodic `malloc_trim(0)` when `/opt/atrust-lite/libmalloc_trim.so`
is installed.
With `ATRUST_DNS_FACADE_PORT` and `ATRUST_DNS_FACADE_DOMAINS` configured, the
UDP/TCP facade runs inside the `epoll` reactor using `ATRUST_DNS_FACADE_BIND`
and checks `ATRUST_DNS_FACADE_ALLOWED_CLIENTS` before parsing requests.
Concurrent identical lookups coalesce via single-flight and cache positive
`A`/`NXDOMAIN` answers for a bounded short TTL (capped at 1024 entries). Other
variables under `ATRUST_DNS_FACADE_` are `UPSTREAM_HOST`, `UPSTREAM_PORT`, `TTL`,
`TIMEOUT_MS`, `MAX_WORKERS`, `ALLOW_FAKE_IP` and `SELF_REDIRECT`. No tunnel or
non-A means NOERROR without addresses. Upstream NXDOMAIN is preserved;
truncation, malformed replies and I/O errors produce SERVFAIL. The optional
OUTPUT redirect is gated by `ATRUST_DNS_FACADE_SELF_REDIRECT` (default `0`),
installed only after the reactor binds, and never points the upstream port-53
query back to the facade. Health checks use native UDP DNS.

Operator mode `pve-oci` uses `-PveHost` and `-Ctid` together. Container commands
must succeed via `pct exec`; there is no host-shell fallback. RSS measures the
supervisor, not the cgroup `memory.current` reported separately.

## Configuration

Common workstation variables:

- `ATRUST_LITE_HOST`: SSH host for the gateway.
- `ATRUST_LITE_SSH_USER`: SSH user for the gateway.
- `ATRUST_LITE_SSH_IDENTITY`: SSH private key path.

Runtime values:

- `ATRUST_SERVER`: aTrust controller URL.
- `ATRUST_USERNAME`, `ATRUST_PASSWORD`: loaded from root-only helper config.
- `ATRUST_HELPER_TOKEN`: bearer token for the helper API.
- `ATRUST_DOMAIN`: optional domain suffix appended to bare usernames.
- `ATRUST_BOOTSTRAP_DNS_PRIMARY`, `ATRUST_BOOTSTRAP_DNS_SECONDARY`: resolvers
  used before the tunnel is up.
- `ATRUST_BOOTSTRAP_HOSTS`, `ATRUST_STATIC_HOSTS`: optional bootstrap host
  entries.
- `ATRUST_SOCKS_MAX_CLIENTS`: maximum concurrent external SOCKS clients;
  defaults to `256`. Loopback health probes remain available at this limit.
- `ATRUST_SOCKS_HANDSHAKE_TIMEOUT_SECONDS`: timeout for an incomplete SOCKS
  handshake; defaults to `10` so half-open clients release capacity quickly.
- `ATRUST_SOCKS_IO_TIMEOUT_SECONDS`: idle timeout for an established relay;
  defaults to `660`.
- `ATRUST_HELPER_WEB_UI`: enables the embedded `<5 KB` Web MFA console at `/`
  and `/ui`; defaults to enabled.
- `ATRUST_ALERT_WEBHOOK_URL`, `ATRUST_ALERT_WEBHOOK_TOKEN`,
  `ATRUST_ALERT_COOLDOWN_SECONDS`: optional edge alert webhook notifications on
  state transitions (cooldown defaults to `900` seconds).
- `ATRUST_SOCKS_FALLBACK_DNS`: optional DNS-over-TLS endpoint used only when
  normal name resolution returns no address for an allowlisted domain.
- `ATRUST_SOCKS_FALLBACK_TLS_NAME`: certificate name and SNI for the fallback
  resolver.
- `ATRUST_SOCKS_FALLBACK_DOMAINS`: comma- or whitespace-separated domain
  suffix allowlist. All three fallback settings are required; normal aTrust
  DNS answers always take precedence.
- `ATRUST_DNS_FACADE_PORT`: optional local DNS facade port. When set, the
  host-native service installs an idempotent OUTPUT DNAT from the configured
  primary bootstrap resolver on port 53 before entering the chroot. Set both
  bootstrap resolvers to the facade host so LAN DNS interception cannot feed
  router fake-IP addresses back into the embedded SOCKS resolver.
- `ATRUST_WATCHDOG_INTERVAL_SECONDS`: stale-session check interval; set to `0`
  to disable.
- `ATRUST_KEEPALIVE_URLS`: optional comma- or whitespace-separated HTTP(S)
  targets. After health checks pass, the Rust supervisor opens a SOCKS tunnel,
  sends an unauthenticated `GET`, and requires a valid HTTP status line. HTTPS
  uses the runtime OpenSSL library and CA bundle; no external HTTP client is
  bundled.
- `ATRUST_KEEPALIVE_INTERVAL_SECONDS`: keepalive interval; set to `0` to
  disable.
- `ATRUST_KEEPALIVE_TIMEOUT_SECONDS`: socket timeout for SOCKS, TLS, and HTTP
  operations for each keepalive target.

Credentials, helper tokens, OTP values, internal endpoints, router keys, and
deployment-only domains must stay in local root-only files, local shell
environment, or an operator-owned secret store.

## Host SOCKS Gate

The supervisor writes a state file with `open` or `closed`. The host-side
`atrust-socks-gate-sync` script reads that state and manages the gateway's
iptables policy.

Docker mode manages:

- an INPUT reject rule while closed;
- a NAT chain that DNATs the host SOCKS port to the container only while
  connected;
- a DOCKER-USER forwarding chain for the connected target.

Host-native mode manages:

- an INPUT reject rule while closed;
- no DNAT target, because the embedded SOCKS listener binds on the host network
  namespace through the chrooted runtime.

The gate fails closed in both modes.

## Commands

Local static invariant test:

```powershell
npm test
```

Local image build:

```bash
bash scripts/build-runtime-image.sh \
  --atrust-deb ./aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256> \
  --accept-upstream-license
```

Host-native install:

```bash
sudo bash scripts/doctor-atrust-lite.sh \
  --atrust-deb ./aTrustInstaller_amd64.deb
sudo bash scripts/install-host-native.sh \
  --atrust-deb ./aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256> \
  --accept-upstream-license
```

Remote image build from Windows:

```powershell
npm run build-image -- -HostName <gateway-host> -User <ssh-user> `
  -AtrustDeb .\aTrustInstaller_amd64.deb `
  -Sha256 <expected-sha256> `
  -AcceptAtrustLicense
```

Operator flow:

```powershell
npm run connect -- -HostName <gateway-host> -User <ssh-user> -RequestSms
npm run connect -- -HostName <gateway-host> -User <ssh-user> -SmsCode <code>
npm run connect -- -HostName <gateway-host> -User <ssh-user> -Disconnect
```

`npm run connect` defaults to status-only validation when no action flag is
provided. It accepts only one of `-RequestSms`, `-SmsCode`, or `-Disconnect`.

## Verification

Live validation can be run with explicit expectations:

```powershell
npm run live -- -HostName <gateway-host> -User <ssh-user> -Expect Idle
npm run live -- -HostName <gateway-host> -User <ssh-user> -Expect PendingSms
npm run live -- -HostName <gateway-host> -User <ssh-user> -Expect Connected
```

The connected submit path verifies helper status, tunnel device, connected
runtime processes, embedded SOCKS listener state, and the host SOCKS gate.

## Safety Rules

- Do not bypass, disable, or weaken MFA.
- Do not persist OTP values.
- Do not print passwords, tokens, OTPs, cookies, session blobs, internal
  endpoints, or route-provider secrets.
- Do not add generic command execution to the gateway.
- Keep action IDs allowlisted and auditable.

## Done Definition

The implementation is complete when:

- the gateway exposes only connect, submit-SMS, disconnect, status, and SOCKS
  gate behavior as its stable surface;
- idle, pending-SMS, connected, rejected-SMS, disconnect, and SMS-expiry paths
  are covered by scripts or tests;
- connected validation proves helper status, tunnel device, embedded SOCKS
  listener, and host gate state;
- the Rust supervisor keeps the gate converged without hard-coded domains;
- source-controlled files contain no credentials, OTPs, operator-specific IPs,
  internal domains, generated roots, or prebuilt aTrust images.
