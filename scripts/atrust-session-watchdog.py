#!/usr/bin/env python3
import json
import os
import subprocess
import time
import urllib.error
import urllib.request
from pathlib import Path


def env(name, fallback=""):
    value = os.environ.get(name, "")
    if value.strip():
        return value.strip()
    return fallback


def env_int(name, fallback):
    try:
        return int(env(name, str(fallback)))
    except ValueError:
        return fallback


def split_csv(value):
    return [part.strip() for part in value.replace("\n", ",").split(",") if part.strip()]


HELPER_URL = env("ATRUST_WATCHDOG_HELPER_URL", "http://127.0.0.1:54680")
HELPER_ENV_FILE = Path(env("ATRUST_HELPER_ENV_FILE", "/srv/atrust-vpn/root/.atrust-lite/helper.env"))
SOCKS_GATE_STATE_FILE = Path(
    env("ATRUST_SOCKS_GATE_STATE_FILE", "/srv/atrust-vpn/root/.atrust-lite/socks-gate.state")
)
SOCKS_GATE_SYNC = env("ATRUST_SOCKS_GATE_SYNC", "/usr/local/sbin/atrust-socks-gate-sync")
SOCKS_URL = env("ATRUST_WATCHDOG_SOCKS_URL", "auto")
INTERVAL_SECONDS = max(env_int("ATRUST_WATCHDOG_INTERVAL_SECONDS", 30), 5)
STATUS_TIMEOUT_SECONDS = max(env_int("ATRUST_WATCHDOG_STATUS_TIMEOUT_SECONDS", 5), 1)
KEEPALIVE_INTERVAL_SECONDS = max(env_int("ATRUST_KEEPALIVE_INTERVAL_SECONDS", 300), 30)
KEEPALIVE_TIMEOUT_SECONDS = max(env_int("ATRUST_KEEPALIVE_TIMEOUT_SECONDS", 10), 1)
KEEPALIVE_URLS = split_csv(env("ATRUST_KEEPALIVE_URLS", ""))
KEEPALIVE_LOG = Path(env("ATRUST_KEEPALIVE_LOG", "/var/log/atrust-session-watchdog.log"))
DISCONNECT_ON_STALE = env("ATRUST_WATCHDOG_DISCONNECT_ON_STALE", "1").lower() not in {
    "0",
    "false",
    "no",
    "off",
}


def log(message):
    line = f"{time.strftime('%Y-%m-%dT%H:%M:%S%z')} {message}"
    print(line, flush=True)
    try:
        KEEPALIVE_LOG.parent.mkdir(parents=True, exist_ok=True)
        with KEEPALIVE_LOG.open("a", encoding="utf-8") as file:
            file.write(line + "\n")
    except OSError:
        pass


def read_helper_token():
    try:
        for raw in HELPER_ENV_FILE.read_text(encoding="utf-8").splitlines():
            if raw.startswith("ATRUST_HELPER_TOKEN="):
                return raw.split("=", 1)[1].strip().strip("\"'")
    except OSError:
        return ""
    return ""


def helper_request(path, *, method="GET", body=None):
    token = read_helper_token()
    data = None
    headers = {}
    if token:
        headers["Authorization"] = "Bearer " + token
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(
        HELPER_URL.rstrip("/") + path,
        data=data,
        method=method,
        headers=headers,
    )
    with urllib.request.urlopen(request, timeout=STATUS_TIMEOUT_SECONDS) as response:
        return json.loads(response.read().decode("utf-8"))


def run(command, *, timeout=10):
    return subprocess.run(
        command,
        check=False,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=timeout,
    ).returncode


def capture(command, *, timeout=10):
    return subprocess.run(
        command,
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        timeout=timeout,
    )


def write_gate_state(state):
    SOCKS_GATE_STATE_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = SOCKS_GATE_STATE_FILE.with_name(f"{SOCKS_GATE_STATE_FILE.name}.tmp.{os.getpid()}")
    tmp.write_text(state + "\n", encoding="utf-8")
    tmp.replace(SOCKS_GATE_STATE_FILE)


def read_gate_state():
    try:
        return SOCKS_GATE_STATE_FILE.read_text(encoding="utf-8").strip().lower()
    except OSError:
        return ""


def sync_gate():
    if SOCKS_GATE_SYNC:
        run([SOCKS_GATE_SYNC], timeout=10)


def parse_status_fields(output):
    fields = {}
    for part in output.split():
        if "=" in part:
            key, value = part.split("=", 1)
            fields[key] = value
    return fields


def resolve_socks_endpoint():
    if SOCKS_URL.lower() != "auto":
        return SOCKS_URL.removeprefix("socks5h://").removeprefix("socks5://")

    if not SOCKS_GATE_SYNC:
        return "127.0.0.1:1080"

    result = capture([SOCKS_GATE_SYNC, "status"], timeout=10)
    if result.returncode != 0:
        return "127.0.0.1:1080"

    fields = parse_status_fields(result.stdout)
    target = fields.get("target", "").strip()
    port = fields.get("port", "").strip()
    if target and port:
        return f"{target}:{port}"
    return "127.0.0.1:1080"


def keepalive_once(url):
    socks_endpoint = resolve_socks_endpoint()
    command = [
        "curl",
        "-fsS",
        "-L",
        "--max-time",
        str(KEEPALIVE_TIMEOUT_SECONDS),
        "--socks5-hostname",
        socks_endpoint,
        "-o",
        "/dev/null",
        url,
    ]
    return run(command, timeout=KEEPALIVE_TIMEOUT_SECONDS + 3) == 0


def close_stale_session(reason):
    log(f"stale state detected: {reason}; closing SOCKS gate")
    if DISCONNECT_ON_STALE:
        try:
            helper_request("/disconnect", method="POST", body={})
        except (OSError, urllib.error.URLError, TimeoutError, json.JSONDecodeError) as exc:
            log(f"helper disconnect failed: {type(exc).__name__}")
    write_gate_state("closed")
    sync_gate()


def main():
    log(
        "watchdog started "
        f"interval={INTERVAL_SECONDS}s keepalive_interval={KEEPALIVE_INTERVAL_SECONDS}s "
        f"keepalive_urls={len(KEEPALIVE_URLS)}"
    )
    last_keepalive = 0.0
    last_connected = None
    consecutive_errors = 0
    while True:
        now = time.monotonic()
        try:
            status = helper_request("/status")
            consecutive_errors = 0
        except (OSError, urllib.error.URLError, TimeoutError, json.JSONDecodeError) as exc:
            consecutive_errors += 1
            log(f"status probe failed: {type(exc).__name__} count={consecutive_errors}")
            if consecutive_errors >= 3:
                close_stale_session("helper-status-unavailable")
            time.sleep(INTERVAL_SECONDS)
            continue

        connected = bool(status.get("connected"))
        pending_sms = bool(status.get("pendingSms"))
        if connected != last_connected:
            log(
                "status "
                f"connected={connected} pendingSms={pending_sms} "
                f"userStatus={status.get('userStatus')} tunnelStatus={status.get('tunnelStatus')}"
            )
            last_connected = connected

        if connected:
            write_gate_state("open")
            sync_gate()
            if KEEPALIVE_URLS and now - last_keepalive >= KEEPALIVE_INTERVAL_SECONDS:
                last_keepalive = now
                for url in KEEPALIVE_URLS:
                    ok = keepalive_once(url)
                    log(f"keepalive {'ok' if ok else 'failed'} {url}")
        elif not pending_sms and (last_connected is not False or read_gate_state() != "closed"):
            close_stale_session(
                f"connected=false userStatus={status.get('userStatus')} tunnelStatus={status.get('tunnelStatus')}"
            )

        time.sleep(INTERVAL_SECONDS)


if __name__ == "__main__":
    main()
