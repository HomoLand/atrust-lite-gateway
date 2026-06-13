# aTrust Lite Gateway

> 中文版: [README.zh-CN.md](README.zh-CN.md)

SDK-only Sangfor aTrust gateway that exposes exactly one useful public surface:
a SOCKS5 endpoint after the VPN tunnel is connected.

This project is intentionally small. It does not ship a GUI, VNC/noVNC,
browser automation, mailbox polling, a route-sync engine, DNS facade rules, or
OpenClash configuration. Those belong in the operator's own network layer.

## What It Does

- Keeps the container idle with only PID 1 and a native C helper.
- Starts `aTrustCore` only when an operator requests a connection.
- Handles SMS MFA through an explicit request/submit flow.
- Starts `aTrustXtunnel` and `microsocks` only after SDK login succeeds.
- Opens the host SOCKS gate only while connected, and fails closed otherwise.
- Runs a host watchdog that keeps gate state converged and can run optional
  keepalive probes through the connected SOCKS endpoint.
- Stops tunnel/SOCKS processes again on disconnect or SMS timeout.

## Layout

- `scripts/atrust-sdk-helper.c`: native helper around the aTrust SDK.
- `scripts/atrust-lite-runtime.sh`: minimal PID 1 runtime.
- `scripts/atrust-vpn-run.sh`: Docker runner for the gateway container.
- `scripts/atrust-socks-gate-sync.sh`: host iptables gate for SOCKS exposure.
- `scripts/atrust-session-watchdog.py`: host state watchdog and optional
  keepalive runner.
- `scripts/*-atrust-lite*.ps1`: deploy, connect, SMS, disconnect, and live
  validation commands from a Windows workstation.
- `docs/design.md`: design notes, safety rules, and verification model.

## Requirements

- A Linux gateway host with Docker, systemd, iptables, and `/dev/net/tun`.
- A base image that contains a licensed aTrust installation and SDK library.
  The scripts default to `hagb/docker-atrust:latest`.
- Root or passwordless sudo on the gateway host for deployment and iptables
  gate management.
- PowerShell and OpenSSH on the operator workstation.

This repository does not redistribute Sangfor aTrust binaries, SDK libraries,
licenses, credentials, or company-specific configuration.

## Quick Start

Configure host-side SSH variables on your workstation:

```powershell
$env:ATRUST_LITE_HOST = "<gateway-host>"
$env:ATRUST_LITE_SSH_USER = "root"
$env:ATRUST_LITE_SSH_IDENTITY = "<path-to-key>"
```

Deploy the runtime:

```powershell
npm run deploy
```

Create the root-only gateway runtime env file, for example:

```bash
sudo install -d -m 0700 /srv/atrust-vpn/root/.atrust-lite
sudoedit /srv/atrust-vpn/root/.atrust-lite/helper.env
```

Minimum `helper.env` keys:

```dotenv
ATRUST_SERVER=https://connect.example:443
ATRUST_USERNAME=alice
ATRUST_PASSWORD=change-me
ATRUST_HELPER_TOKEN=change-me
```

Optional host-side keepalive probes live in
`/etc/atrust-vpn/session-watchdog.env`:

```dotenv
ATRUST_KEEPALIVE_URLS=
ATRUST_KEEPALIVE_INTERVAL_SECONDS=300
```

Leave `ATRUST_KEEPALIVE_URLS` empty unless you have validated a safe
operator-owned endpoint.

Request SMS, then submit the received code:

```powershell
npm run request-sms
npm run submit-sms -- -SmsCode 123456
```

Validate connected state:

```powershell
npm run live -- -Expect Connected
```

Disconnect:

```powershell
npm run disconnect
```

## Security Model

- MFA is not bypassed or weakened.
- OTP values are accepted only as explicit user input and are not stored.
- SOCKS is not published by Docker; the host gate opens only after connected
  state is verified.
- The watchdog closes stale externally-expired sessions instead of leaving a
  half-open SOCKS gate.
- `/status` must not wake the SDK or start aTrust processes while idle.
- Operator-specific domains, routes, DNS rules, and credentials stay outside
  the repository.

## Validation

Static invariant test:

```powershell
npm test
```

Live checks:

```powershell
npm run live -- -Expect Idle
npm run live -- -Expect PendingSms
npm run live -- -Expect Connected
```

## License

MIT
