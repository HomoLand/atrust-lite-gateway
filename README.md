# aTrust Lite Gateway

> 中文版: [README.zh-CN.md](README.zh-CN.md)

Minimal SDK-only Sangfor aTrust runtime. A Rust supervisor wraps the aTrust SDK
login flow, starts the VPN tunnel on demand, and exposes an embedded SOCKS5
listener only after the tunnel is connected.

## What Is Included

- `scripts/atrust-lite-supervisor.rs`: Rust supervisor, helper API, SMS flow,
  aTrust Core/Xtunnel lifecycle, stale-session watchdog, and embedded SOCKS5
  listener.
- `scripts/Dockerfile.scratch`: optional minimal image recipe that keeps only
  the runtime files needed by the supervisor.
- `scripts/Dockerfile.slim`: optional Debian-based image recipe for debugging
  and compatibility.
- `scripts/atrust-vpn-run.sh`: optional Docker runner for the gateway runtime.
- `scripts/atrust-socks-gate-sync.sh`: host-side SOCKS gate that fails closed.
  Stale-session convergence is built into the Rust supervisor.
- `scripts/*-atrust-lite*.ps1`: Windows-side deploy, connect, SMS, disconnect,
  and live-check commands.
- `docs/design.md`: lower-level design and verification notes.

The stable surface is small:

```text
operator script -> Rust supervisor API -> aTrust SDK/Core/Xtunnel -> embedded SOCKS5
```

Docker is only one deployment option. The project surface is the runtime,
helper API, operation scripts, and SOCKS exposure control.

## Requirements

- A Linux gateway host with systemd, iptables, and `/dev/net/tun`.
- A licensed aTrust installation and SDK library available to the runtime.
- Docker if you use the provided optional runner or slim image recipe.
- Network access from the gateway to install the latest Rust toolchain in the
  temporary source-image build container during deploy.
- Root or passwordless sudo on the gateway host.
- PowerShell and OpenSSH on the operator workstation.

This repository does not redistribute Sangfor aTrust binaries, SDK libraries,
licenses, credentials, or company-specific configuration.

## Quick Start

Configure the gateway SSH target on your workstation:

```powershell
$env:ATRUST_LITE_HOST = "<gateway-host>"
$env:ATRUST_LITE_SSH_USER = "root"
$env:ATRUST_LITE_SSH_IDENTITY = "<path-to-key>"
```

Deploy the runtime:

```powershell
npm run deploy
```

Optional: build a minimal runtime image from an existing licensed aTrust image:

```powershell
npm run build-image -- -HostName <gateway-host> -User <ssh-user>
```

Use `-Flavor slim` if you want a Debian-based image for troubleshooting.

When using Docker, `scripts/atrust-vpn-run.sh` reads `ATRUST_IMAGE`; the default
remains `hagb/docker-atrust:latest` for compatibility.

Create the root-only runtime env file on the gateway host:

```bash
sudo install -d -m 0700 /srv/atrust-vpn/root/.atrust-lite
sudoedit /srv/atrust-vpn/root/.atrust-lite/helper.env
```

Minimum `helper.env`:

```dotenv
ATRUST_SERVER=https://connect.example:443
ATRUST_USERNAME=alice
ATRUST_PASSWORD=change-me
ATRUST_HELPER_TOKEN=change-me
```

Request SMS, submit the received code, and validate the tunnel:

```powershell
npm run request-sms
npm run submit-sms -- -SmsCode 123456
npm run live -- -Expect Connected
```

Disconnect:

```powershell
npm run disconnect
```

## Commands

```powershell
npm run deploy
npm run build-image -- -HostName <gateway-host> -User <ssh-user>
npm run connect
npm run request-sms
npm run submit-sms -- -SmsCode 123456
npm run live -- -Expect Idle
npm run live -- -Expect PendingSms
npm run live -- -Expect Connected
npm run disconnect
```

## Security Notes

- MFA is not bypassed or weakened.
- OTP values are accepted only as explicit user input and are not stored.
- SOCKS is exposed only after connected state is verified.
- `/status` must not wake the SDK or start aTrust processes while idle.
- Credentials, tokens, internal domains, and operator-specific routing stay in
  runtime configuration, not in the source tree.

## Validation

```powershell
npm test
```

## License

MIT
