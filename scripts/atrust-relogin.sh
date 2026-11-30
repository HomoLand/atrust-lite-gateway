#!/usr/bin/env bash
# aTrust 隧道健康检查 + 自动重登（宿主侧，跑在 atrust-autologin 容器外）
#
# 依赖：容器 atrust-autologin 在跑，暴露 SOCKS5 127.0.0.1:1081。
# 凭据取自 runtime.env（默认 /etc/atrust-vpn/runtime.env），只拷进容器 /tmp 用完即删，
# 不出现在命令行参数里。
#
# 退出码：
#   0  隧道正常（或已自动恢复）
#   10 需要验证码坐标：验证码图已导出到 $CAPTCHA_OUT，按提示重跑
#   11 需要 TOTP：在 runtime.env 里补 ATRUST_TOTP_KEY
#   12 重登失败
#
# 用法：
#   bash scripts/atrust-relogin.sh            # 检查并按需重登
#   bash scripts/atrust-relogin.sh --check    # 只检查，不重登
#   bash scripts/atrust-relogin.sh --coords "132,78 156,97 78,31"

set -euo pipefail

CONTAINER="${ATRUST_CONTAINER:-atrust-autologin}"
ENV_FILE="${ATRUST_ENV_FILE:-/etc/atrust-vpn/runtime.env}"
SOCKS_HOST="${ATRUST_SOCKS_HOST:-127.0.0.1}"
SOCKS_PORT="${ATRUST_SOCKS_PORT:-1081}"
# 隧道健康检查目标（内网任意可达的 host:port），务必按自己的内网改成真实地址。
HEALTH_TARGET="${ATRUST_HEALTH_TARGET:-10.0.0.10:5432}"
CAPTCHA_OUT="${ATRUST_CAPTCHA_OUT:-/tmp/atrust-captcha-web.png}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOGIN_SCRIPT="${SCRIPT_DIR}/atrust-web-login.py"

MODE="relogin"
COORDS=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) MODE="check"; shift ;;
    --coords) COORDS="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

tunnel_ok() {
  python3 - "$SOCKS_HOST" "$SOCKS_PORT" "$HEALTH_TARGET" <<'PY'
import socket, struct, sys
sh, sp, target = sys.argv[1], int(sys.argv[2]), sys.argv[3]
host, _, port = target.partition(":")
port = int(port or 443)
try:
    s = socket.create_connection((sh, sp), 6)
    s.sendall(b"\x05\x01\x00")
    if s.recv(2) != b"\x05\x00":
        sys.exit(1)
    hb = host.encode()
    s.sendall(b"\x05\x01\x00\x03" + bytes([len(hb)]) + hb + struct.pack(">H", port))
    r = s.recv(10)
    sys.exit(0 if len(r) >= 2 and r[1] == 0 else 1)
except Exception:
    sys.exit(1)
PY
}

if tunnel_ok; then
  echo "tunnel-ok  (socks ${SOCKS_HOST}:${SOCKS_PORT} -> ${HEALTH_TARGET})"
  exit 0
fi

echo "tunnel-down (${HEALTH_TARGET} 不通)"
if [[ "$MODE" == "check" ]]; then
  exit 1
fi

if ! docker inspect -f '{{.State.Running}}' "$CONTAINER" >/dev/null 2>&1; then
  echo "容器 ${CONTAINER} 不存在" >&2
  exit 12
fi
if [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER")" != "true" ]]; then
  echo "容器 ${CONTAINER} 未运行，先 docker start ${CONTAINER}" >&2
  exit 12
fi

[[ -r "$ENV_FILE" ]] || { echo "读不到 $ENV_FILE（需要 sudo）" >&2; exit 12; }
[[ -f "$LOGIN_SCRIPT" ]] || { echo "缺少 $LOGIN_SCRIPT" >&2; exit 12; }

TMP_ENV="/tmp/.atrust-relogin-$$.env"
cleanup() {
  docker exec "$CONTAINER" rm -f /tmp/.atrust-relogin.env >/dev/null 2>&1 || true
  rm -f "$TMP_ENV"
}
trap cleanup EXIT

# 只挑需要的键，避免把整个 env 文件搬进容器
grep -E '^(ATRUST_(USERNAME|PASSWORD|TOTP_KEY))=' "$ENV_FILE" > "$TMP_ENV" || true
if ! grep -q '^ATRUST_USERNAME=' "$TMP_ENV"; then
  echo "$ENV_FILE 里没有 ATRUST_USERNAME" >&2
  exit 12
fi

docker cp "$LOGIN_SCRIPT" "$CONTAINER":/tmp/atrust-web-login.py >/dev/null
docker cp "$TMP_ENV" "$CONTAINER":/tmp/.atrust-relogin.env >/dev/null
docker exec "$CONTAINER" chmod 600 /tmp/.atrust-relogin.env >/dev/null 2>&1 || true

ARGS=(python3 /tmp/atrust-web-login.py)
if [[ -n "$COORDS" ]]; then
  ARGS+=(--coords "$COORDS")
fi

set +e
OUT="$(docker exec "$CONTAINER" sh -c 'set -a; . /tmp/.atrust-relogin.env; set +a; exec "$@"' sh "${ARGS[@]}" 2>&1)"
RC=$?
set -e
printf '%s\n' "$OUT"

case "$RC" in
  0)
    docker cp "$CONTAINER":/tmp/atrust-web-captcha.png "$CAPTCHA_OUT" >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6; do
      sleep 5
      if tunnel_ok; then echo "tunnel-restored"; exit 0; fi
    done
    echo "登录返回成功但隧道仍未起，检查客户端日志" >&2
    exit 12
    ;;
  10)
    docker cp "$CONTAINER":/tmp/atrust-web-captcha.png "$CAPTCHA_OUT" >/dev/null 2>&1 || true
    echo "需要验证码坐标：图已导出到 ${CAPTCHA_OUT}"
    echo "读出三个字和坐标后执行：bash $0 --coords \"x1,y1 x2,y2 x3,y3\""
    exit 10
    ;;
  11) echo "需要 TOTP：在 $ENV_FILE 里加 ATRUST_TOTP_KEY=<base32 密钥>" >&2; exit 11 ;;
  *)  echo "重登失败（rc=$RC）" >&2; exit 12 ;;
esac
