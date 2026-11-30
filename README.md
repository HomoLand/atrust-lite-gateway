# aTrust Lite Gateway — Kingdee Edition

> 中文版: [README.zh-CN.md](README.zh-CN.md)

Minimal SDK-only Sangfor aTrust runtime. A Rust supervisor wraps the aTrust SDK
login flow, starts Core/Xtunnel on demand, and exposes an embedded SOCKS5
listener only after the VPN tunnel is connected.

> **Kingdee Edition.** This tree is tuned for one specific tenant: the Kingdee
> aTrust portal, which forces a point-select image captcha during password
> authentication. Defaults live in [`profiles/kingdee.env`](profiles/kingdee.env)
> and the runbook in [`docs/kingdee.md`](docs/kingdee.md). Everything generic is
> unchanged — ignore those two files and it behaves like the upstream project.

This repository does not redistribute Sangfor aTrust binaries, SDK libraries,
licenses, credentials, or prebuilt images containing them. Both supported setup
paths initialize the aTrust runtime locally from a user-provided official
`.deb` file or HTTPS download URL.

## Included

- `scripts/atrust-lite-supervisor.rs`: Rust supervisor, helper API, SMS/TOTP
  flow, aTrust Core/Xtunnel lifecycle, stale-session watchdog, optional
  in-tunnel keepalive, and embedded SOCKS5.
- `scripts/init-atrust-runtime.sh`: local-only initializer that extracts a
  licensed upstream aTrust `.deb` into a minimal runtime root.
- `scripts/fetch-atrust-deb.sh`: downloads a pinned upstream `.deb` and verifies
  its size and SHA-256 against a built-in catalogue.
- `scripts/build-runtime-image.sh`: local Docker image build wrapper.
- `scripts/install-host-native.sh`: host-native installer without Docker.
- `scripts/Dockerfile.scratch` and `scripts/Dockerfile.slim`: optional image
  recipes that consume a locally generated `atrust-lite-root/`.
- `scripts/atrust-vpn-run.sh`: optional Docker runtime launcher.
- `scripts/atrust-socks-gate-sync.sh`: host-side fail-closed SOCKS gate.
- `scripts/atrust-captcha.py`, `scripts/atrust-web-login.py`,
  `scripts/atrust-relogin.sh`: captcha-aware login paths (see
  [Captcha-Protected Gateways](#captcha-protected-gateways)).
- `scripts/*-atrust-lite*.ps1`: Windows-side deploy, connect, SMS,
  disconnect, image-build, and live-check commands.
- `docs/design.md`: implementation notes and verification rules.
- `docs/upstream/`: verified facts about the pinned upstream package — size,
  SHA-256, control fields, file inventory, and the SDK symbol table.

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

The build and install flows take the URL from the operator; they never reach out
on their own. The Kingdee Edition additionally pins one verified package in a
catalogue (`scripts/fetch-atrust-deb.sh --list`) together with its recorded
size, SHA-256 and CDN metadata in `docs/upstream/`, so the exact bytes this tree
was developed against can be reproduced. Using that catalogue is optional.

## Pinned Upstream Package

| Version | Platform | Size | SHA-256 |
| --- | --- | --- | --- |
| `2.5.16.20` | linux/ubuntu/amd64 | 144,354,734 B | `f5fb4939ef1423252d3451e9eee7c500970e114ac65bd94288b78feaaf1de0d9` |

```bash
bash scripts/fetch-atrust-deb.sh --version 2.5.16.20 \
  --accept-upstream-license --out ./aTrustInstaller_amd64.deb
```

Package facts, file inventory, and the full `atrust_*` symbol table:
[`docs/upstream/atrust-2.5.16.20-linux-amd64.md`](docs/upstream/atrust-2.5.16.20-linux-amd64.md).

A runtime image built from exactly this package is published as
`yimiaoxiehou/atrust-lite-gateway:2.5.16.20` (linux/amd64, 107 MB compressed,
`scratch` base). It contains the pruned vendor payload, so pulling it means
accepting Sangfor's licence terms rather than this project's; the git tree
itself still ships no aTrust binaries.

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
incomplete-handshake timeout, and a 120-second idle relay timeout. These can be
overridden with `ATRUST_SOCKS_MAX_CLIENTS`,
`ATRUST_SOCKS_HANDSHAKE_TIMEOUT_SECONDS`, and
`ATRUST_SOCKS_IO_TIMEOUT_SECONDS` in the same runtime environment file.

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
chroot resolver off LAN DNS interception and install an idempotent OUTPUT DNAT
before the supervisor starts:

```dotenv
ATRUST_BOOTSTRAP_DNS_PRIMARY=192.0.2.10
ATRUST_BOOTSTRAP_DNS_SECONDARY=192.0.2.10
ATRUST_DNS_FACADE_PORT=5354
```

Both resolver addresses should be the facade host. The redirect is disabled
when `ATRUST_DNS_FACADE_PORT` is unset.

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
curl -fsS -X POST -H "Authorization: Bearer ${token}" http://127.0.0.1:54680/connect
curl -fsS -X POST -H "Authorization: Bearer ${token}" \
  -d '{"smsCode":"123456"}' http://127.0.0.1:54680/submit-sms

# TOTP token login
curl -fsS -X POST -H "Authorization: Bearer ${token}" \
  -d '{"totp":"123456"}' http://127.0.0.1:54680/submit-totp

# diagnostic only: reports which second factor the server wants
curl -fsS -X POST -H "Authorization: Bearer ${token}" http://127.0.0.1:54680/auth-start
```

Remote image build from Windows:

```powershell
npm run build-image -- -HostName <gateway-host> -User <ssh-user> `
  -AtrustDeb .\aTrustInstaller_amd64.deb `
  -Sha256 <expected-sha256> `
  -AcceptAtrustLicense
```

## Captcha-Protected Gateways

Some tenants force a **point-select image captcha** in the password step. The PC
SDK exposes no captcha entry point at all (`atrust_sync_login_by_pwd` only takes
user / password / flag / auth type), so the SDK path always ends in
`75500000` and no amount of retrying helps. Two browser-free / browser-assisted
fallbacks are included:

| Script | What it does |
| --- | --- |
| `scripts/atrust-captcha.py` | Pure-HTTP client: `authConfig` → `checkCode` → `auth/psw`. `fetch`/`grid`/`login` subcommands, no browser, no Selenium. |
| `scripts/atrust-web-login.py` | Attaches to an already-running Chromium over CDP, reuses `tid`/`tid.sig`, fills the form, clicks the captcha, submits TOTP when asked. |
| `scripts/atrust-relogin.sh` | Host-side self-healing wrapper: probes SOCKS, and re-runs the web login inside the container when the tunnel is down. |

```bash
# pure HTTP: grab a captcha, read the coordinates, submit
python3 scripts/atrust-captcha.py fetch --server https://atrust.example.com --out /tmp/cap.png
python3 scripts/atrust-captcha.py login --server https://atrust.example.com --coordinates "132,78 156,97 78,31"

# browser-assisted: reuse a trusted-device cookie, no captcha at all
ATRUST_USERNAME=user@example.com python3 scripts/atrust-web-login.py --cdp http://127.0.0.1:55555

# self-healing
ATRUST_HEALTH_TARGET=10.0.0.10:5432 bash scripts/atrust-relogin.sh --check
```

Once `tid` / `tid.sig` are saved, subsequent logins skip the captcha entirely.
Full protocol notes, error-code table, and the five ordering pitfalls that make
the form silently fail are in [`docs/atrust-captcha-interface.md`](docs/atrust-captcha-interface.md).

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
