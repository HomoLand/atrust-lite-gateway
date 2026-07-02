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

- `scripts/atrust-lite-supervisor.rs`: Rust supervisor, helper API, SMS flow,
  aTrust Core/Xtunnel lifecycle, stale-session watchdog, optional in-tunnel
  keepalive, and embedded SOCKS5.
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
- Rust `rustc` on the build/install host, unless you pass a prebuilt
  `atrust-lite-supervisor` binary.
- For scratch or host-native runtime roots, the build/install host must provide
  common aTrust shared-library dependencies such as `libx11-6`, `libxtst6`,
  `libproxy1v5`, `libharfbuzz0b`, `libgl1`, and `curl`. The host-native
  installer installs these automatically on apt-based systems.
- Docker only if you choose the image deployment path.
- PowerShell and OpenSSH only if you use the Windows-side operator scripts.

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

## Host-Native Install

Install directly on the gateway without Docker:

```bash
sudo bash scripts/install-host-native.sh \
  --atrust-deb ./aTrustInstaller_amd64.deb \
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
Use an internal URL that is safe to touch periodically; it is requested through
the embedded SOCKS path after the data plane is healthy.

```dotenv
ATRUST_KEEPALIVE_URLS=https://internal.example.com/
ATRUST_KEEPALIVE_INTERVAL_SECONDS=60
ATRUST_KEEPALIVE_TIMEOUT_SECONDS=8
ATRUST_KEEPALIVE_METHOD=GET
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

Remote image build from Windows:

```powershell
npm run build-image -- -HostName <gateway-host> -User <ssh-user> `
  -AtrustDeb .\aTrustInstaller_amd64.deb `
  -Sha256 <expected-sha256> `
  -AcceptAtrustLicense
```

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
