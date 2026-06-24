# aTrust Lite Gateway

Last updated: 2026-06-24

This document describes an SDK-only Sangfor aTrust SOCKS runtime. It is
intentionally written as a public-safe implementation note: deployment
addresses, credentials, bootstrap hosts, routing policy, DNS policy, and
site-specific automation belong in operator configuration, not in the source
tree.

## Goal

Provide a small, auditable workflow for a dedicated Linux gateway that can:

1. stay idle with only the Rust supervisor running;
2. request SMS verification only when the operator explicitly asks;
3. accept a user-provided SMS code without storing or logging OTP values;
4. start the tunnel and embedded SOCKS5 listener only after the SDK reports
   connected state;
5. expose a SOCKS5 endpoint after the tunnel is ready;
6. converge stale externally-expired sessions back to a closed host gate;
7. return to low-resource idle after disconnect or SMS timeout.

The managed path does not use browser automation, mailbox polling, GUI
automation, VNC, noVNC, Dante, a runtime package installer, or a second VPN
runtime.

Docker is an optional packaging and deployment path, not the project boundary.
The runtime can be carried by any host or image that provides the licensed
aTrust SDK/Core/Xtunnel files and the required Linux network privileges.

The runtime is a Rust supervisor. It owns the helper API, SDK interaction,
aTrust Core/Xtunnel lifecycle, SMS TTL, and embedded SOCKS5 listener. There is
no C helper fallback and no external SOCKS daemon in the managed runtime.

## Runtime Model

The gateway has three expected states.

| State | Expected processes | SOCKS host gate | Notes |
|---|---|---|---|
| Idle | `atrust-lite-supervisor` | closed | `/status` must not wake aTrustCore |
| Pending SMS | supervisor plus `aTrustCore` | closed | expires via helper TTL without polling |
| Connected | supervisor, `aTrustCore`, `aTrustXtunnel` | open | the supervisor exposes embedded SOCKS5 TCP connect |

The supervisor owns aTrustCore, aTrustXtunnel, SMS TTL, an optional
connected-signal hook, the embedded SOCKS5 listener, SOCKS gate state, and a
small stale-session watchdog. The watchdog periodically checks SDK/tunnel state,
keeps the gate open only while connected, and closes Core/Xtunnel, the embedded
SOCKS listener, and the host gate if the VPN controller expires the session
without an operator disconnect.

## Host SOCKS Gate

The container publishes only the helper API port. Port 1080 is not published by
Docker. The host-level `atrust-socks-gate-sync` script reads the helper state
file and manages:

- an INPUT reject rule while closed;
- a dedicated NAT chain that DNATs the host SOCKS port to the container only
  while connected;
- a dedicated DOCKER-USER forwarding chain for the connected target.

The gate fails closed. A systemd path unit watches the state file and runs the
sync service on changes. Operation scripts also run the sync command before
asserting state so slow path-unit delivery does not cause false failures.

The Rust supervisor writes the state file. The path unit applies changes on the
host, so the gateway does not need to publish container SOCKS on host
`127.0.0.1:1080`.

## Configuration

Operator-specific values are passed by parameters or environment variables.
Common workstation variables:

- `ATRUST_LITE_HOST`: SSH host for the gateway.
- `ATRUST_LITE_SSH_USER`: SSH user for the gateway.
- `ATRUST_LITE_SSH_IDENTITY`: SSH private key path.

Gateway-side variables:

- `ATRUST_IMAGE`: optional Docker image used by the provided runner. It defaults
  to `hagb/docker-atrust:latest` for compatibility, but consumers can point it
  at a slimmer runtime image.
- `ATRUST_SERVER`: aTrust controller URL.
- `ATRUST_USERNAME`, `ATRUST_PASSWORD`: loaded by the helper from root-only
  runtime configuration.
- `ATRUST_DOMAIN`: optional domain suffix appended to bare usernames.
- `ATRUST_BOOTSTRAP_DNS_PRIMARY`, `ATRUST_BOOTSTRAP_DNS_SECONDARY`: resolver
  addresses used before the tunnel is up.
- `ATRUST_BOOTSTRAP_HOSTS`: optional comma-separated hosts entries for bootstrap
  when public DNS is not enough.
- `ATRUST_CONNECTED_SIGNAL_FILE`: optional file touched after SOCKS is ready.

- `ATRUST_WATCHDOG_INTERVAL_SECONDS`: supervisor stale-session check interval;
  set to `0` to disable internal convergence.

Credentials, helper tokens, router keys, OTP values, and deployment-only
domains must stay in root-only runtime files, Kubernetes Secrets, or the
operator's local shell environment. Do not commit them.

The runtime state directory defaults to `/root/.atrust-lite` inside the
container and `/srv/atrust-vpn/root/.atrust-lite` on the gateway host. The
helper mount defaults to `/opt/atrust-lite` inside the container. These names
are deliberately independent from any host application; external dashboards or
orchestrators should integrate through the helper API.

## Commands

Local static invariant test:

```powershell
npm test
```

Deploy or update the gateway scripts:

```powershell
npm run deploy -- -HostName <gateway-host> -User <ssh-user>
powershell -ExecutionPolicy Bypass -File scripts/deploy-atrust-lite.ps1 `
  -HostName <gateway-host> -User <ssh-user> -IdentityFile <key>
```

Optionally build a smaller Docker runtime image from an existing licensed
aTrust image:

```powershell
npm run build-image -- -HostName <gateway-host> -User <ssh-user>
npm run build-image -- -HostName <gateway-host> -User <ssh-user> -Flavor slim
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

Use these checks before publishing changes:

```powershell
npm test
```

Live validation can be run with explicit expectations:

```powershell
npm run live -- -HostName <gateway-host> -User <ssh-user> -Expect Idle
npm run live -- -HostName <gateway-host> -User <ssh-user> -Expect PendingSms
npm run live -- -HostName <gateway-host> -User <ssh-user> -Expect Connected
```

The connected submit path verifies helper status, `utun7`, connected runtime
processes, embedded SOCKS listener state, and the host SOCKS gate. Routing, DNS facade,
and OpenClash integration are downstream operator choices and are intentionally
outside the core open-source gateway.

If a deployment needs application-level keepalive validation, keep it in
operator-owned automation. Do not use private corporate domains in source or
public documentation.

## Safety Rules

- Do not bypass, disable, or weaken MFA.
- Do not persist OTP values.
- Do not print passwords, tokens, OTPs, cookies, session blobs, internal
  endpoints, or route-provider secrets in logs, final replies, docs, or commits.
- Do not add generic command execution to the gateway.
- Do not expose broad browser automation over the network.
- Keep action IDs allowlisted and auditable.

## Done Definition

The implementation is complete when:

- the gateway exposes only connect, submit-SMS, disconnect, status, and SOCKS
  gate behavior as its stable surface;
- idle, pending-SMS, connected, rejected-SMS, disconnect, and SMS-expiry paths
  are covered by scripts or tests;
- connected validation proves helper status, tunnel device, embedded SOCKS listener, and
  host gate state;
- the Rust supervisor keeps the gate converged without hard-coded domains;
- source-controlled files contain no credentials, OTPs, operator-specific IPs,
  internal domains, or page probe URLs.
