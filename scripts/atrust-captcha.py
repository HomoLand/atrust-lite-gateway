#!/usr/bin/env python3
"""aTrust 图形验证码（点选式）接口客户端。

接口来源（从 aTrust 客户端前端 jssdk 反推，见 README-atrust-captcha.md）：

  GET  /passport/v1/public/authConfig?needTicket=1&mod=1&clientType=&platform=&lang=&rnd=
       -> 建立会话（下发 sid / sid.sig），返回 pubKey / antiReplayRand / security.csrfToken
  GET  /passport/v1/public/checkCode?clientType=&platform=&lang=&rnd=
       -> 返回 image/jpeg（272x192，底部 32px 为提示条）
  POST /passport/v1/auth/psw
       body: {username, password: RSA(密码 + "_" + antiReplayRand, pubKey, 65537),
              rememberPwd, graphCheckCode: '{"coordinates":[[x,y],...],"width":272,"height":192}'}

用法：
  atrust-captcha.py fetch [--out FILE] [--state FILE]
  atrust-captcha.py grid  --in FILE --out FILE [--step 20]
  atrust-captcha.py login --coords "60,35 230,70 105,75" [--state FILE]

登录所需的用户名/密码取自环境变量 ATRUST_USERNAME / ATRUST_PASSWORD，
或从 --env-file 指定的文件读取（KEY=VALUE 格式）。
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import secrets
import shutil
import subprocess
import sys
import time
from urllib.parse import urlencode

# 改成你自己的网关地址，或通过 --server / ATRUST_SERVER 传入。
DEFAULT_SERVER = "https://atrust.example.com"
DEFAULT_PROXY = "socks5h://127.0.0.1:1081"
DEFAULT_STATE = "/tmp/atrust-captcha.state.json"
DEFAULT_JAR = "/tmp/atrust-captcha.cookies"
CLIENT_TYPE = "SDPClient"
PLATFORM = "Linux"
LANG = "zh-CN"
IMG_W, IMG_H = 272, 192
ERRS_CSRF = {10000001}


def now_ms() -> int:
    return int(time.time() * 1000)


def curl(args: list[str]) -> int:
    cmd = ["curl", "-sk", "--connect-timeout", "10", "-m", "30"] + args
    return subprocess.run(cmd, capture_output=True).returncode


def http_get(server: str, proxy: str, jar: str, path: str, out: str) -> int:
    return curl(["-x", proxy, "-c", jar, "-b", jar, "-o", out, f"{server}{path}"])


def http_post_form(server: str, proxy: str, jar: str, path: str,
                   payload: dict, csrf: str, out: str) -> int:
    """前端 SFRequest 默认 contentType 是 x-www-form-urlencoded，POST 必须带 x-csrf-token。"""
    form = urlencode(payload)
    return curl(
        [
            "-x", proxy, "-c", jar, "-b", jar,
            "-X", "POST",
            "-H", "Content-Type: application/x-www-form-urlencoded",
            "-H", f"x-csrf-token: {csrf}",
            "--data-binary", form,
            "-o", out,
            f"{server}{path}",
        ]
    )


# ---------------------------------------------------------------- RSA (PKCS#1 v1.5)

def rsa_pkcs1_v15_encrypt_hex(message: bytes, modulus_hex: str, exponent: int) -> str:
    """等价于 jsbn RSAKey.encrypt：EM = 0x00 0x02 || PS(非零随机) || 0x00 || M。"""
    n = int(modulus_hex, 16)
    k = (n.bit_length() + 7) // 8
    if len(message) > k - 11:
        raise ValueError(f"message too long: {len(message)} > {k - 11}")
    ps = bytearray()
    while len(ps) < k - len(message) - 3:
        b = secrets.randbelow(255) + 1  # 1..255，非零
        ps.append(b)
    em = b"\x00\x02" + bytes(ps) + b"\x00" + message
    c = pow(int.from_bytes(em, "big"), exponent, n)
    return c.to_bytes(k, "big").hex().upper()


# ---------------------------------------------------------------- state helpers

def load_env_file(path: str) -> None:
    with open(path, "r", encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, _, value = line.partition("=")
            key = key.strip().removeprefix("export ").strip()
            value = value.strip().strip('"').strip("'")
            os.environ.setdefault(key, value)


def read_state(path: str) -> dict:
    with open(path, "r", encoding="utf-8") as fh:
        return json.load(fh)


def write_state(path: str, data: dict) -> None:
    try:
        with open(path, "w", encoding="utf-8") as fh:
            json.dump(data, fh, ensure_ascii=False, indent=2)
    except PermissionError:
        # 以 root 覆写他人创建在 sticky /tmp 下的文件会被 fs.protected_regular 拦住，
        # 但 root 可以 unlink，删掉重建即可。
        os.unlink(path)
        with open(path, "w", encoding="utf-8") as fh:
            json.dump(data, fh, ensure_ascii=False, indent=2)
    os.chmod(path, 0o600)


# ---------------------------------------------------------------- commands

def cmd_fetch(args) -> int:
    server, proxy = args.server, args.proxy
    cfg_path = f"{args.state}.authconfig.json"

    path = (
        "/passport/v1/public/authConfig?needTicket=1&mod=1"
        f"&clientType={CLIENT_TYPE}&platform={PLATFORM}&lang={LANG}&rnd={now_ms()}"
    )
    if http_get(server, proxy, args.jar, path, cfg_path) != 0:
        print("authConfig 请求失败", file=sys.stderr)
        return 2
    cfg = json.load(open(cfg_path, encoding="utf-8"))
    if cfg.get("code") != 0:
        print(f"authConfig 返回错误: {cfg.get('code')} {cfg.get('message')}", file=sys.stderr)
        return 3

    data = cfg["data"]
    state = {
        "server": server,
        "proxy": proxy,
        "jar": args.jar,
        "pubKey": data["pubKey"],
        "pubKeyExp": int(data.get("pubKeyExp") or 65537),
        "antiReplayRand": data["antiReplayRand"],
        "csrfToken": (data.get("security") or {}).get("csrfToken", ""),
        "guid": data.get("guid", ""),
        "clientVerifyCode": data.get("clientVerifyCode", ""),
        "firstAuth": data.get("firstAuth", []),
        "domain": data.get("defaultDomain", "local"),
        "fetchedAt": now_ms(),
    }
    write_state(args.state, state)

    cap_path = (
        "/passport/v1/public/checkCode"
        f"?clientType={CLIENT_TYPE}&platform={PLATFORM}&lang={LANG}&rnd={now_ms()}"
    )
    if http_get(server, proxy, args.jar, cap_path, args.out) != 0:
        print("checkCode 请求失败", file=sys.stderr)
        return 4

    with open(args.out, "rb") as fh:
        magic = fh.read(3)
    if magic != b"\xff\xd8\xff":
        body = open(args.out, "rb").read(300).decode("utf-8", "replace")
        print(f"checkCode 未返回图片（会话可能失效）: {body}", file=sys.stderr)
        return 5

    print(f"验证码已保存: {args.out}  ({os.path.getsize(args.out)} bytes, {IMG_W}x{IMG_H})")
    print(f"会话状态已保存: {args.state}  (antiReplayRand={state['antiReplayRand'][:8]}…)")
    print("下一步: atrust-captcha.py grid --in "
          f"{args.out} --out /tmp/captcha_grid.png   # 生成带坐标网格的图，便于读出点击坐标")
    return 0


def cmd_grid(args) -> int:
    """放大后叠加网格；线位置 = 原图坐标 × 放大倍数，标注仍是原图坐标值。"""
    scale = args.scale
    W, H = IMG_W * scale, IMG_H * scale
    args_list = ["magick", args.inp, "-scale", f"{scale * 100}%"]

    for x in range(0, IMG_W + 1, args.step):
        args_list += ["-stroke", "rgba(255,0,0,0.55)", "-strokewidth", "1",
                      "-draw", f"line {x * scale},0 {x * scale},{H}"]
    for y in range(0, IMG_H + 1, args.step):
        args_list += ["-stroke", "rgba(0,90,255,0.6)", "-strokewidth", "1",
                      "-draw", f"line 0,{y * scale} {W},{y * scale}"]

    args_list += ["-stroke", "none", "-fill", "yellow", "-pointsize", "15"]
    for x in range(0, IMG_W + 1, args.step * 2):
        args_list += ["-draw", f"text {x * scale + 3},16 '{x}'"]
    for y in range(args.step, IMG_H + 1, args.step * 2):
        args_list += ["-draw", f"text 3,{y * scale - 3} '{y}'"]

    args_list += ["-crop", f"{W}x{H}+0+0", "+repage", args.out]
    if subprocess.run(args_list, capture_output=True).returncode != 0:
        print("生成网格图失败（需要 ImageMagick）", file=sys.stderr)
        return 2
    print(f"网格图已生成: {args.out}  (放大 {scale}x，红线=x 蓝线=y，标注为原图坐标)")
    return 0


def cmd_login(args) -> int:
    state = read_state(args.state)
    if getattr(args, "probe", False):
        PROBE["on"] = True
    if args.env_file:
        load_env_file(args.env_file)

    username = os.environ.get("ATRUST_USERNAME", "").strip()
    password = os.environ.get("ATRUST_PASSWORD", "")
    if not username or not password:
        print("缺少 ATRUST_USERNAME / ATRUST_PASSWORD", file=sys.stderr)
        return 2

    coords = []
    for pair in args.coords.replace(";", " ").split():
        xs, _, ys = pair.partition(",")
        coords.append([int(xs), int(ys)])
    if not coords:
        print("--coords 为空", file=sys.stderr)
        return 2

    graph_code = json.dumps(
        {"coordinates": coords, "width": IMG_W, "height": IMG_H},
        separators=(",", ":"),
    )
    enc_pwd = rsa_pkcs1_v15_encrypt_hex(
        f"{password}_{state['antiReplayRand']}".encode(), state["pubKey"], state["pubKeyExp"]
    )
    payload = {
        "username": username,
        "password": enc_pwd,
        "rememberPwd": "0",
        "graphCheckCode": graph_code,
    }

    out = "/tmp/atrust-captcha.login.json"
    pre_jar = state["jar"] + ".prepsw"
    try:
        shutil.copyfile(state["jar"], pre_jar)
    except Exception:
        pre_jar = state["jar"]
    csrf = state.get("csrfToken", "")
    for attempt in (1, 2):
        if http_post_form(state["server"], state["proxy"], state["jar"],
                          "/passport/v1/auth/psw", payload, csrf, out) != 0:
            print("auth/psw 请求失败", file=sys.stderr)
            return 3
        result = json.load(open(out, encoding="utf-8"))
        if result.get("code") in ERRS_CSRF and attempt == 1:
            new_csrf = (result.get("data") or {}).get("csrfToken", "")
            print(f"csrf token 失效，用新 token 重试（{new_csrf[:8]}…）", file=sys.stderr)
            state["csrfToken"] = new_csrf
            write_state(args.state, state)
            csrf = new_csrf
            continue
        break

    print(json.dumps(result, ensure_ascii=False, indent=2))
    if result.get("code") != 0:
        return 4

    if args.chain:
        return run_chain(state, result, args.state)

    sid = result.get("data", {}).get("sidTicket", "")
    if sid:
        print(f"\nsidTicket 已获取（{len(sid)} 字节），可用于后续 /v1/service/online", file=sys.stderr)
        with open("/tmp/atrust-sidticket.txt", "w", encoding="utf-8") as fh:
            fh.write(sid + "\n")
        os.chmod("/tmp/atrust-sidticket.txt", 0o600)
    return 0


PROBE = {"on": False}


def args_probe() -> bool:
    return PROBE["on"]


def probe_authcheck(state: dict, ticket: str, csrf: str, psw_result_data: dict | None = None) -> int:
    """一次登录内跑多种 authCheck 变体，用来定位「认证已超时」缺的是哪个令牌。"""
    server, proxy, jar = state["server"], state["proxy"], state["jar"]
    base = (f"/passport/v1/auth/authCheck?clientType={CLIENT_TYPE}"
            f"&lang={LANG}&platform={PLATFORM}")
    out = "/tmp/atrust-probe.json"
    variants = [
        ("GET 裸参数", base, []),
        ("GET +ticket", f"{base}&ticket={ticket}", []),
        ("GET +type=sdk", f"{base}&type=sdk&platformVersion=7.2.15", []),
        ("GET +type=sdk +ticket", f"{base}&type=sdk&platformVersion=7.2.15&ticket={ticket}", []),
        ("GET +type=browser", f"{base}&type=browser", []),
        ("GET token 头", base, ["-H", f"token: {ticket}"]),
        ("GET sidTicket 头", base, ["-H", f"sidTicket: {ticket}"]),
        ("GET antiReplayRand", f"{base}&antiReplayRand={state['antiReplayRand']}", []),
    ]
    for name, path, extra in variants:
        rc = curl(["-x", proxy, "-c", jar, "-b", jar] + extra + ["-o", out, f"{server}{path}"])
        body = open(out, encoding="utf-8", errors="replace").read() if rc == 0 else ""
        try:
            j = json.loads(body)
            print(f"[{name}] code={j.get('code')} msg={j.get('message')}")
        except Exception:
            print(f"[{name}] 非 JSON: {body[:80].replace(chr(10), ' ')}")

    new_rand = (psw_result_data or {}).get("antiReplayRand", "")
    pre = state["jar"] + ".prepsw"
    extra_variants = [
        ("GET +新antiReplayRand", base + f"&antiReplayRand={new_rand}", state["jar"], []),
        ("GET 用psw前jar", base, pre, []),
        ("GET psw前jar +新rand", base + f"&antiReplayRand={new_rand}", pre, []),
        ("GET 浏览器UA", base, state["jar"],
         ["-H", "User-Agent: Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36"]),
        ("GET +Referer/Origin", base, state["jar"],
         ["-H", "Referer: " + server + "/", "-H", "Origin: " + server]),
    ]
    for name, path, use_jar, extra in extra_variants:
        rc = curl(["-x", proxy, "-c", use_jar, "-b", use_jar] + extra + ["-o", out, f"{server}{path}"])
        body = open(out, encoding="utf-8", errors="replace").read() if rc == 0 else ""
        try:
            j = json.loads(body)
            print(f"[{name}] code={j.get('code')} msg={j.get('message')}")
        except Exception:
            print(f"[{name}] 非 JSON: {body[:80].replace(chr(10), ' ')}")

    for name, extra in (
        ("POST form +ticket", ["-X", "POST",
                               "-H", "Content-Type: application/x-www-form-urlencoded",
                               "-H", f"x-csrf-token: {csrf}", "-d", f"ticket={ticket}"]),
        ("POST json +ticket", ["-X", "POST", "-H", "Content-Type: application/json",
                               "-H", f"x-csrf-token: {csrf}",
                               "--data-binary", json.dumps({"ticket": ticket})]),
        ("POST 空 body +ticket 头", ["-X", "POST",
                                    "-H", "Content-Type: application/x-www-form-urlencoded",
                                    "-H", f"x-csrf-token: {csrf}",
                                    "-H", f"ticket: {ticket}", "-d", ""]),
    ):
        rc = curl(["-x", proxy, "-c", jar, "-b", jar] + extra +
                  ["-o", out, f"{server}/passport/v1/auth/authCheck"])
        body = open(out, encoding="utf-8", errors="replace").read() if rc == 0 else ""
        try:
            j = json.loads(body)
            print(f"[{name}] code={j.get('code')} msg={j.get('message')}")
        except Exception:
            print(f"[{name}] 非 JSON: {body[:80].replace(chr(10), ' ')}")
    return 0


def run_chain(state: dict, psw_result: dict, state_path: str) -> int:
    """psw 成功后继续 reportEnv(pre-login) -> authCheck -> accessCheck。"""
    server, proxy, jar = state["server"], state["proxy"], state["jar"]
    csrf = state.get("csrfToken", "")
    ticket = (psw_result.get("data") or {}).get("ticket", "")

    # 0. 登录前环境上报：不带这一步，后续 authCheck 会立刻被判「认证已超时」。
    #    报文来自前端 common.js：{ticket, deviceId, env.{endpoint.{device_id, device.type}}}
    device_id = state.get("deviceId") or hashlib.md5(
        f"{state.get('guid', '')}{secrets.token_hex(16)}".encode()
    ).hexdigest().upper()
    state["deviceId"] = device_id
    write_state(state_path, state)

    env_body = {
        "ticket": ticket,
        "deviceId": device_id,
        "env": {"endpoint": {"device_id": device_id, "device": {"type": "browser"}}},
    }
    out0 = "/tmp/atrust-reportenv.json"
    rc = curl([
        "-x", proxy, "-c", jar, "-b", jar, "-X", "POST",
        "-H", "Content-Type: application/json",
        "-H", f"x-csrf-token: {csrf}",
        "--data-binary", json.dumps(env_body, separators=(",", ":")),
        "-o", out0, f"{server}/controller/v1/public/reportEnv",
    ])
    print("=== reportEnv (pre-login) ===")
    print(open(out0, encoding="utf-8").read()[:600] if rc == 0 else f"请求失败 rc={rc}")

    if args_probe():
        return probe_authcheck(state, ticket, csrf, psw_result.get("data"))

    # 1. authCheck（GET，网关要求带标准查询参数，否则 400）
    out = "/tmp/atrust-authcheck.json"
    q = (f"?type=sdk&lang={LANG}&clientType={CLIENT_TYPE}"
         f"&platform={PLATFORM}&platformVersion=7.2.15&rnd={now_ms()}")
    if http_get(server, proxy, jar, f"/passport/v1/auth/authCheck{q}", out) != 0:
        print("authCheck 请求失败", file=sys.stderr)
        return 5
    raw = open(out, encoding="utf-8").read()
    try:
        chk = json.loads(raw)
    except json.JSONDecodeError:
        print(f"authCheck 非 JSON 响应: {raw[:300]}", file=sys.stderr)
        return 6
    print("\n=== authCheck ===")
    print(json.dumps(chk, ensure_ascii=False, indent=2)[:2000])

    sid = (chk.get("data") or {}).get("sidTicket") or chk.get("sidTicket") or ""
    if sid:
        with open("/tmp/atrust-sidticket.txt", "w", encoding="utf-8") as fh:
            fh.write(sid + "\n")
        os.chmod("/tmp/atrust-sidticket.txt", 0o600)
        print(f"\nsidTicket 已保存到 /tmp/atrust-sidticket.txt（{len(sid)} 字节）", file=sys.stderr)

    # 2. accessCheck（GET，同样带查询参数；失败再试 POST）
    for method, extra in (
        ("GET", [f"{server}/passport/v1/auth/accessCheck{q}"]),
        ("POST", ["-X", "POST", "-H", "Content-Type: application/x-www-form-urlencoded",
                  "-H", f"x-csrf-token: {csrf}", "-d", "", f"{server}/passport/v1/auth/accessCheck"]),
    ):
        out2 = "/tmp/atrust-accesscheck.json"
        rc = curl(["-x", proxy, "-c", jar, "-b", jar] + extra[:-1] + ["-o", out2, extra[-1]])
        if rc != 0:
            continue
        raw2 = open(out2, encoding="utf-8").read()
        try:
            acc = json.loads(raw2)
        except json.JSONDecodeError:
            print(f"\naccessCheck({method}) 非 JSON: {raw2[:200]}", file=sys.stderr)
            continue
        print(f"\n=== accessCheck({method}) ===")
        print(json.dumps(acc, ensure_ascii=False, indent=2)[:2000])
        return 0 if acc.get("code") == 0 else 7
    return 7


def main() -> int:
    ap = argparse.ArgumentParser(description="aTrust 点选式图形验证码客户端")
    sub = ap.add_subparsers(dest="cmd", required=True)

    def common(p):
        p.add_argument("--server", default=os.environ.get("ATRUST_SERVER", DEFAULT_SERVER))
        p.add_argument("--proxy", default=os.environ.get("ATRUST_PROXY", DEFAULT_PROXY))
        p.add_argument("--jar", default=DEFAULT_JAR)
        p.add_argument("--state", default=DEFAULT_STATE)

    f = sub.add_parser("fetch", help="建立会话并下载验证码图片")
    common(f)
    f.add_argument("--out", default="/tmp/atrust-captcha.jpg")
    f.set_defaults(func=cmd_fetch)

    g = sub.add_parser("grid", help="给验证码图加坐标网格")
    g.add_argument("--in", dest="inp", required=True)
    g.add_argument("--out", required=True)
    g.add_argument("--step", type=int, default=20, help="网格间隔（原图像素）")
    g.add_argument("--scale", type=int, default=3, help="放大倍数，默认 3")
    g.set_defaults(func=cmd_grid)

    l = sub.add_parser("login", help="带验证码坐标提交密码登录")
    common(l)
    l.add_argument("--coords", required=True, help='"x1,y1 x2,y2 x3,y3"（按提示顺序）')
    l.add_argument("--env-file", default="/etc/atrust-vpn/runtime.env")
    l.add_argument("--chain", action="store_true", help="登录成功后继续 authCheck / accessCheck")
    l.add_argument("--probe", action="store_true", help="登录后跑 authCheck 多变量探测")
    l.set_defaults(func=cmd_login)

    args = ap.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
