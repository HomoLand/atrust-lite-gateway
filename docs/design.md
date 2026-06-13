# aTrust Lite Gateway

Last updated: 2026-06-12

This document describes an SDK-only Sangfor aTrust SOCKS gateway workflow. It is
intentionally written as a public-safe implementation note:
deployment addresses, credentials, bootstrap hosts, and resource-group details
belong in operator configuration, not in the source tree.

## Goal

Provide a small, auditable workflow for a dedicated Linux gateway that can:

1. stay idle with only PID 1 and the native SDK helper running;
2. request SMS verification only when the operator explicitly asks;
3. accept a user-provided SMS code without storing or logging OTP values;
4. start the tunnel and SOCKS proxy only after the SDK reports connected state;
5. expose a SOCKS5 endpoint after the tunnel is ready;
6. converge stale externally-expired sessions back to a closed host gate;
7. return to low-resource idle after disconnect or SMS timeout.

The managed path does not use browser automation, mailbox polling, GUI
automation, VNC, noVNC, Dante, a runtime package installer, or a second fallback
VPN runtime.

## Runtime Model

The gateway has three expected states.

| State | Expected processes | SOCKS host gate | Notes |
|---|---|---|---|
| Idle | PID 1 plus `atrust-sdk-helper` | closed | `/status` must not wake aTrustCore |
| Pending SMS | helper plus `aTrustCore` | closed | expires via helper TTL without polling |
| Connected | helper, `aTrustCore`, `aTrustXtunnel`, `microsocks` | open | the gateway exposes SOCKS5 TCP connect |

The helper owns aTrustCore, aTrustXtunnel, microsocks, SMS TTL, an optional
connected-signal hook, and SOCKS gate state. PID 1 only supervises the helper
with `wait -n`.

A host-level `atrust-session-watchdog` process polls the helper `/status`
endpoint, rewrites the host gate state to `open` only while the helper reports
connected, and closes the gate plus asks the helper to disconnect when the
session becomes stale. This handles server-side session expiry where the VPN
controller logs the user out without the operator running a local disconnect
command.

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

The watchdog also runs the sync command during every connected observation. Its
optional keepalive probes use the current gate `target` and `port` from
`atrust-socks-gate-sync status`, so the gateway does not need to publish
container SOCKS on host `127.0.0.1:1080`.

## Configuration

Operator-specific values are passed by parameters or environment variables.
Common workstation variables:

- `ATRUST_LITE_HOST`: SSH host for the gateway.
- `ATRUST_LITE_SSH_USER`: SSH user for the gateway.
- `ATRUST_LITE_SSH_IDENTITY`: SSH private key path.

The scripts also accept `HOMOSHELL_ATRUST_*` aliases for deployments that
started from HomoShell integration. New consumers should use the `ATRUST_LITE_*`
names.

Gateway-side variables:

- `ATRUST_SERVER`: aTrust controller URL.
- `ATRUST_USERNAME`, `ATRUST_PASSWORD`: loaded by the helper from root-only
  runtime configuration.
- `ATRUST_DOMAIN`: optional domain suffix appended to bare usernames.
- `ATRUST_BOOTSTRAP_DNS_PRIMARY`, `ATRUST_BOOTSTRAP_DNS_SECONDARY`: resolver
  addresses used before the tunnel is up.
- `ATRUST_BOOTSTRAP_HOSTS`: optional comma-separated hosts entries for bootstrap
  when public DNS is not enough.
- `ATRUST_CONNECTED_SIGNAL_FILE`: optional file touched after SOCKS is ready.

Gateway-side watchdog variables are stored in
`/etc/atrust-vpn/session-watchdog.env`:

- `ATRUST_WATCHDOG_INTERVAL_SECONDS`: helper status poll interval.
- `ATRUST_KEEPALIVE_URLS`: optional comma-separated URLs to probe through the
  SOCKS endpoint while connected.
- `ATRUST_KEEPALIVE_INTERVAL_SECONDS`: interval between keepalive probe rounds.
- `ATRUST_WATCHDOG_SOCKS_URL`: SOCKS endpoint for keepalive probes; defaults to
  `auto`, which resolves the current host gate target dynamically.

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
processes, SOCKS process state, and the host SOCKS gate. Routing, DNS facade,
and OpenClash integration are downstream operator choices and are intentionally
outside the core open-source gateway.

For keepalive validation, configure only an operator-owned URL in
`ATRUST_KEEPALIVE_URLS` and verify `journalctl -u atrust-session-watchdog`
reports `keepalive ok`. Do not use private corporate domains in source or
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
- connected validation proves helper status, tunnel device, SOCKS process, and
  host gate state;
- the host watchdog keeps the gate converged and can optionally prove a
  keepalive URL through SOCKS without hard-coded domains;
- source-controlled files contain no credentials, OTPs, operator-specific IPs,
  internal domains, or page probe URLs.
