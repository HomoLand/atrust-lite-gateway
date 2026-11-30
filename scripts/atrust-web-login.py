#!/usr/bin/env python3
"""在 atrust-autologin 容器内驱动 Chromium 完成 aTrust 门户登录（含点选验证码、TOTP）。

参考 https://github.com/kenvix/aTrustLogin 的做法做了三处增强：

1. **会话复用（关键）**：门户支持 `tid` / `tid.sig` cookie，它代表「已通过验证码验证的
   设备」。登录成功后把整组 cookie 存盘，下次登录前先注入，服务端通常就不再要求验证码。
2. **TOTP 自动填**：给 `--totp-key` 就直接生成并填入动态口令，不用再人工输。
3. **登录后自动保存**：成功后立即回写 cookie 文件，保证下次复用。

脚本通过 remote debugging 端口接管容器里**已经在跑**的 Chromium，不新开进程，
沿用同一 profile，登录成功后的隧道行为与人工 VNC 登录一致。

关键顺序（顺序错了密码会被 Vue 重渲染清空，登录按钮点击无效）：
    注入会话 cookie -> 勾《用户协议》 -> 填账号 -> 最后填密码 -> 点登录

用法：
    python3 atrust-web-login.py --status
    python3 atrust-web-login.py                       # 注入会话并登录；必要时导出验证码后退出 10
    python3 atrust-web-login.py --coords "132,78 156,97 78,31"

退出码：
    0  已登录 / 登录成功
    10 需要验证码坐标（图已保存）
    11 需要 TOTP 但没有提供 --totp-key
    12 失败
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import json
import os
import re
import struct
import sys
import time

from selenium import webdriver
from selenium.webdriver.chrome.options import Options
from selenium.webdriver.common.action_chains import ActionChains
from selenium.webdriver.common.by import By

CAPTCHA_W, CAPTCHA_H = 272, 192
AGREE_CLASS = "ix-checkbox-checked"
DEFAULT_SESSION_FILE = "/root/.atrust-data/atrust-web-session.json"
# 会话复用只认这几个；其余（sid 等）交给服务端重新签发更稳。
REUSE_COOKIES = ("tid", "tid.sig")


# ------------------------------------------------------------------ TOTP

def totp_now(secret: str, digits: int = 6, period: int = 30) -> str:
    """RFC 6238 TOTP（HMAC-SHA1），等价 pyotp.TOTP(secret).now()。"""
    key = base64.b32decode(secret.strip().replace(" ", "").upper() + "=" * ((8 - len(secret.strip()) % 8) % 8))
    counter = int(time.time()) // period
    msg = struct.pack(">Q", counter)
    digest = hmac.new(key, msg, hashlib.sha1).digest()
    offset = digest[-1] & 0x0F
    code = struct.unpack(">I", digest[offset:offset + 4])[0] & 0x7FFFFFFF
    return str(code % (10 ** digits)).zfill(digits)


# ------------------------------------------------------------------ helpers

def attach(port: int):
    o = Options()
    o.add_experimental_option("debuggerAddress", f"127.0.0.1:{port}")
    return webdriver.Chrome(options=o)


def page_body(driver) -> str:
    try:
        return driver.find_element(By.CSS_SELECTOR, "body").text
    except Exception:
        return ""


def is_logged_in(driver) -> bool:
    url = (driver.current_url or "").lower()
    if "atrust" not in url:
        return False
    path = url.split("#", 1)[-1] if "#" in url else url
    return "login" not in path and "auth" not in path


def save_session(driver, path: str) -> int:
    host = driver.execute_script("return location.hostname")
    cookies = [c for c in driver.get_cookies() if c.get("name") in REUSE_COOKIES]
    if not cookies:
        return 0
    os.makedirs(os.path.dirname(path), exist_ok=True)
    payload = {"host": host, "saved_at": int(time.time()),
               "cookies": [{"name": c["name"], "value": c["value"]} for c in cookies]}
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(payload, fh)
    os.chmod(path, 0o600)
    return len(cookies)


def restore_session(driver, path: str) -> int:
    """把 tid / tid.sig 注进当前页面；返回注入的条数。"""
    if not os.path.exists(path):
        return 0
    with open(path, encoding="utf-8") as fh:
        payload = json.load(fh)
    host = driver.execute_script("return location.hostname") or payload.get("host", "")
    n = 0
    for c in payload.get("cookies", []):
        try:
            driver.delete_cookie(c["name"])
        except Exception:
            pass
        try:
            driver.add_cookie({"name": c["name"], "value": c["value"],
                               "domain": host, "path": "/"})
            n += 1
        except Exception:
            pass
    if n:
        driver.refresh()
        time.sleep(2.5)
    return n


def find_password_input(driver):
    for el in driver.find_elements(By.CSS_SELECTOR, "input[type='password']"):
        if el.is_displayed():
            return el
    return None


def find_username_input(driver):
    for el in driver.find_elements(By.CSS_SELECTOR, "input[type='text']"):
        ph = el.get_attribute("placeholder") or ""
        if el.is_displayed() and "请输入" in ph and "密码" not in ph:
            return el
    for el in driver.find_elements(By.CSS_SELECTOR, "input[type='text']"):
        if el.is_displayed():
            return el
    return None


def ensure_agreement(driver) -> bool:
    try:
        lbl = driver.find_element(By.CSS_SELECTOR, "label.ix-checkbox")
    except Exception:
        return False
    if AGREE_CLASS in (lbl.get_attribute("class") or ""):
        return True
    lbl.click()
    time.sleep(0.4)
    return AGREE_CLASS in (lbl.get_attribute("class") or "")


def click_login(driver) -> bool:
    for b in driver.find_elements(By.XPATH, "//button"):
        try:
            if b.is_displayed() and (b.text or "").strip().replace(" ", "") == "登录":
                b.click()
                return True
        except Exception:
            continue
    return False


def captcha_img(driver):
    els = [e for e in driver.find_elements(By.CSS_SELECTOR, ".graphcode-check--img")
           if e.is_displayed()]
    return els[0] if els else None


def wait_captcha(driver, timeout: float = 15.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        img = captcha_img(driver)
        if img is not None:
            return img
        time.sleep(0.5)
    return None


def grab_captcha(driver, out_path: str) -> str:
    img = captcha_img(driver)
    if img is None:
        return ""
    img.screenshot(out_path)
    m = re.search(r"请依次点击[^\n]*", page_body(driver))
    return m.group(0) if m else ""


def click_captcha(driver, coords: list[tuple[int, int]]) -> None:
    img = captcha_img(driver)
    if img is None:
        raise RuntimeError("验证码图片元素不存在")
    rect = img.rect
    sx = rect["width"] / CAPTCHA_W
    sy = rect["height"] / CAPTCHA_H
    # W3C: move_to_element_with_offset 的偏移相对元素可视中心
    for x, y in coords:
        dx = int(x * sx - rect["width"] / 2)
        dy = int(y * sy - rect["height"] / 2)
        ActionChains(driver).move_to_element_with_offset(img, dx, dy).click().perform()
        time.sleep(0.4)


def fill_totp(driver, code: str) -> bool:
    for el in driver.find_elements(By.CSS_SELECTOR, "input"):
        if not el.is_displayed():
            continue
        ph = (el.get_attribute("placeholder") or "") + (el.get_attribute("maxlength") or "")
        if "动态" in ph or "口令" in ph or el.get_attribute("maxlength") == "6":
            el.click()
            el.clear()
            el.send_keys(code)
            for b in driver.find_elements(By.XPATH, "//button"):
                if b.is_displayed() and (b.text or "").strip() in ("确定", "提交", "登录"):
                    b.click()
                    return True
            return True
    return False


# ------------------------------------------------------------------ main

def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=55555)
    ap.add_argument("--username", default=os.environ.get("ATRUST_USERNAME", ""))
    ap.add_argument("--password", default=os.environ.get("ATRUST_PASSWORD", ""))
    ap.add_argument("--totp-key", default=os.environ.get("ATRUST_TOTP_KEY", ""))
    ap.add_argument("--status", action="store_true")
    ap.add_argument("--coords", nargs="*", default=None)
    ap.add_argument("--captcha-out", default="/tmp/atrust-web-captcha.png")
    ap.add_argument("--session-file", default=DEFAULT_SESSION_FILE)
    ap.add_argument("--no-reuse", action="store_true", help="不注入已保存的会话 cookie")
    args = ap.parse_args()

    driver = attach(args.port)

    if args.status:
        print(f"url={driver.current_url}")
        print(f"logged_in={is_logged_in(driver)}")
        print(f"session_file={args.session_file} exists={os.path.exists(args.session_file)}")
        return 0

    if is_logged_in(driver):
        n = save_session(driver, args.session_file)
        print(f"already-logged-in (saved {n} reuse cookies)")
        return 0

    # 1. 先注入历史会话（tid/tid.sig），服务端据此可能免验证码
    if not args.no_reuse and not args.coords:
        n = restore_session(driver, args.session_file)
        if n:
            print(f"restored {n} session cookies")
            if is_logged_in(driver):
                print("login-success (session reused, no captcha)")
                return 0

    # 2. 已有坐标：直接点验证码
    if args.coords:
        flat: list[tuple[int, int]] = []
        for token in args.coords:
            for item in token.replace(";", " ").split():
                xs, _, ys = item.partition(",")
                flat.append((int(xs), int(ys)))
        click_captcha(driver, flat)
        for _ in range(20):
            time.sleep(0.5)
            if is_logged_in(driver):
                n = save_session(driver, args.session_file)
                print(f"login-success (saved {n} reuse cookies)")
                return 0
        prompt = grab_captcha(driver, args.captcha_out)
        if prompt:
            print(f"captcha-still-present {prompt} image={args.captcha_out}")
            return 10
        print("login-failed:", driver.current_url)
        return 12

    # 3. 正常登录：勾协议 -> 账号 -> 密码 -> 点登录
    #    刷新后 SPA 可能还在重渲染，填完要校验，必要时重填。
    print("agree:", ensure_agreement(driver))
    pwd_el = None
    for attempt in range(3):
        user_el = find_username_input(driver)
        if user_el and args.username and not (user_el.get_attribute("value") or ""):
            user_el.click()
            user_el.clear()
            user_el.send_keys(args.username)
        pwd_el = find_password_input(driver)
        if pwd_el is None:
            time.sleep(1.5)
            continue
        if args.password:
            pwd_el.click()
            pwd_el.clear()
            pwd_el.send_keys(args.password)
        if pwd_el.get_attribute("value"):
            break
        print(f"password empty after fill, retry {attempt + 1}")
        time.sleep(1.5)
    if pwd_el is None:
        print("password-input-not-found:", driver.current_url)
        return 12
    if not (pwd_el.get_attribute("value") or ""):
        print("password-not-set")
        return 12
    if not click_login(driver):
        print("login-button-not-found")
        return 12

    if wait_captcha(driver):
        prompt = grab_captcha(driver, args.captcha_out)
        print(f"need-captcha {prompt} image={args.captcha_out}")
        print('用 --coords "x1,y1 x2,y2 x3,y3" 重跑')
        return 10

    # 4. 可能要 TOTP
    time.sleep(1.5)
    if not is_logged_in(driver):
        body = page_body(driver)
        totp_inputs = [e for e in driver.find_elements(By.CSS_SELECTOR, "input[maxlength='6']")
                       if e.is_displayed()]
        needs_totp = bool(re.search(r"动态口令|动态密码|二次验证", body)) or bool(totp_inputs)
        if needs_totp:
            if not args.totp_key:
                print("need-totp (未提供 --totp-key):", body[:160].replace("\n", " | "))
                return 11
            code = totp_now(args.totp_key)
            print("totp:", code, "filled:", fill_totp(driver, code))
            for _ in range(20):
                time.sleep(0.5)
                if is_logged_in(driver):
                    break

    if is_logged_in(driver):
        n = save_session(driver, args.session_file)
        print(f"login-success (saved {n} reuse cookies)")
        return 0
    print("unknown-state:", driver.current_url, "|", page_body(driver)[:200].replace("\n", " | "))
    return 12


if __name__ == "__main__":
    sys.exit(main())
