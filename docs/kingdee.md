# 金蝶专用版（Kingdee Edition）

本仓库的默认落地目标是**金蝶 aTrust 租户**。仓库本体仍是通用的 aTrust Lite
Gateway，这个文件记录的是针对该租户做过的实测结论、默认值和运维流程。

通用能力见 [`../README.zh-CN.md`](../README.zh-CN.md)；图形验证码协议细节见
[`atrust-captcha-interface.md`](atrust-captcha-interface.md)；上游包清单见
[`upstream/atrust-2.5.16.20-linux-amd64.md`](upstream/atrust-2.5.16.20-linux-amd64.md)。

---

## 1. 与通用版的差异

| 项 | 通用版 | 金蝶专用版 |
| --- | --- | --- |
| 主认证路径 | SDK `atrust_sync_login_by_pwd` | **浏览器自动化**（SDK 路径被验证码卡死，仅作诊断） |
| 图形验证码 | 不考虑 | 强制点选式，必须处理 |
| 二次认证 | SMS / TOTP 可选 | 服务端 `skipSecondaryAuthStatus=1`，实测不索要；TOTP 能力已备好 |
| 上游包版本 | 用户自带 | 锁定 `2.5.16.20`（sha256 校验） |
| 隧道形态 | host-native 或 Docker | Docker（`atrust-autologin`） |
| 默认配置 | `helper.env` 模板 | [`../profiles/kingdee.env`](../profiles/kingdee.env) |

## 2. 为什么 SDK 路径走不通

`libaTrustSDK.so` 导出 27 个 `atrust_*` 函数，**没有任何验证码入口**，
`atrust_sync_login_by_pwd` 的签名只有 user / password / flag / auth_type 四个参数。
金蝶租户在密码环节强制图形验证码，服务端直接回：

```
code: 75500000
message: "The characters has expired. Please try again"
data: {"graphCheckCodeEnable": 1, "currentService": "auth/psw"}
```

重试没有任何意义——连续失败 10 次会锁账号。所以本项目改为在容器里跑 Chromium，
由脚本填表、点验证码，把 `tid` / `tid.sig` 这套"可信设备"凭据持久化下来，
之后重登不再需要验证码。

## 3. 认证链

```
browser(Chromium in container)
  └─ authConfig            拿 sid / sid.sig / straceid / csrfToken
     └─ checkCode          取 272×192 点选验证码（首次设备才有）
        └─ auth/psw        RSA(pwd_antiReplayRand) + coordinates
           └─ reportEnv   环境上报
              └─ authCheck
                 └─ accessCheck  → 隧道建立
```

首次之后 `tid` / `tid.sig` 命中，`checkCode` 整步被跳过。

## 4. 部署步骤

### 4.1 取上游包

```bash
bash scripts/fetch-atrust-deb.sh --version 2.5.16.20 \
  --accept-upstream-license --out ./aTrustInstaller_amd64.deb
```

脚本会校验 `sha256 = f5fb4939…e0d9` 和字节数 `144354734`，对不上直接失败。

### 4.2 初始化 runtime root

```bash
bash scripts/init-atrust-runtime.sh \
  --atrust-deb ./aTrustInstaller_amd64.deb \
  --sha256 f5fb4939ef1423252d3451e9eee7c500970e114ac65bd94288b78feaaf1de0d9 \
  --accept-upstream-license --out-root ./atrust-lite-root
```

### 4.3 起容器

```bash
docker run -d --name atrust-autologin --restart unless-stopped \
  --device /dev/net/tun --cap-add NET_ADMIN \
  -p 1081:1080 -p 8888:8888 -p 5901:5901 \
  -v /srv/atrust-autologin/root:/root \
  kenvix/docker-atrust-autologin
```

`-v /srv/atrust-autologin/root:/root` 是关键：容器可写层重建会丢，但
`/root/.atrust-data/` 和 `/root/.aTrust/` 落在宿主上就不会丢。

### 4.3b 已发布的镜像（可选）

上面那步用的是上游的 `kenvix/docker-atrust-autologin`（带 VNC/浏览器，方便过验证码）。
如果要的是**只有 SDK 的瘦运行时**，本仓库构建的镜像已发布：

```bash
docker pull yimiaoxiehou/atrust-lite-gateway:2.5.16.20
# 或 :latest
```

| 项 | 值 |
| --- | --- |
| 镜像 | `yimiaoxiehou/atrust-lite-gateway:2.5.16.20` / `:latest` |
| 平台 | `linux/amd64` |
| 压缩体积 / 解压体积 | 107 MB / 400 MB |
| 基础镜像 | `scratch`（无 shell、无 python、无浏览器） |
| digest | `sha256:2328696a1befc01fffb34cc246dc286ba5b7e33cddfacde43efe4ccb8d658755` |
| 内容 | 裁过的 runtime root + `atrust-lite-supervisor`，GUI 资源 `resources/app`、`resources/shell` 已剔除 |

```bash
docker run -d --name atrust-lite --restart unless-stopped \
  --device /dev/net/tun --cap-add NET_ADMIN \
  --env-file /etc/atrust-vpn/runtime.env \
  -p 1080:1080 \
  yimiaoxiehou/atrust-lite-gateway:2.5.16.20
```

⚠️ 该镜像**内含深信服 aTrust 的专有二进制**，仓库本身（git）不分发它们，镜像只是
把本地 `.deb` 的裁剪结果打进去。下载/使用前请确认你的授权范围。这个瘦镜像**没有浏览器**，
所以遇到强制图形验证码时仍然要靠 4.3/4.4 的 `atrust-autologin` 容器过一次。

构建方式（本地，需要 `.deb`）：

```bash
bash scripts/build-runtime-image.sh \
  --atrust-deb ./aTrustInstaller_amd64.deb \
  --sha256 f5fb4939ef1423252d3451e9eee7c500970e114ac65bd94288b78feaaf1de0d9 \
  --accept-upstream-license \
  --tag yimiaoxiehou/atrust-lite-gateway:2.5.16.20
```

### 4.4 首次登录

首次这台设备会被判为新设备，必须过一次图形验证码。两种方式：

```bash
# A. 有 VNC：连 5901 手点
# B. 无 VNC：脚本点选
python3 scripts/atrust-captcha.py fetch --out /tmp/cap.png   # 看图读坐标
bash scripts/atrust-relogin.sh --coords "132,78 156,97 78,31"
```

成功后 `tid` / `tid.sig` 会存进 `/root/.atrust-data/atrust-web-session.json`
（宿主侧 `/srv/atrust-autologin/root/.atrust-data/`）。

### 4.5 验证

```bash
bash scripts/atrust-relogin.sh --check          # 期望 exit 0
curl -x socks5h://127.0.0.1:1081 http://10.0.0.10:5432   # 应能握手
```

`--check` 的退出码：`0` 隧道正常 · `10` 需要验证码坐标 · `11` 需要 TOTP ·
`12` 登录失败。

## 5. 自愈

把 `--check` 挂到定时任务上，隧道断了自动重登：

```bash
# /etc/systemd/system/atrust-relogin.service
[Unit]
Description=aTrust trusted-device relogin

[Service]
Type=oneshot
Environment=ATRUST_HEALTH_TARGET=<内网host:port>
ExecStart=/usr/local/sbin/atrust-relogin.sh

# /etc/systemd/system/atrust-relogin.timer
[Unit]
Description=Probe aTrust tunnel every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
```

脚本本身是幂等的：隧道正常时直接 exit 0，不会触发登录。

## 6. 已知限制

- **可信设备凭据有效期由服务端决定**。`tid` 失效后一定会重新要验证码，此时
  `--check` 会返回 `10`，需要人工过一次。
- 容器重建会丢可写层里的 `aTrust` 状态（已注册设备信息）。所以 `/root` 必须挂宿主
  卷——否则每次重建都等于新设备，永远在过验证码。
- `atrust-captcha.py` 的纯 HTTP 路径在 `authCheck` 这一步会被服务端以
  `75510008` 拒绝（环境上报内容不被接受）。它只适合用来**取验证码 / 验证密码**，
  完整的免浏览器登录没有打通，不要在这里浪费时间。
- 宿主上如果还跑着原生 aTrust 客户端，两边会抢 `/dev/net/tun` 和设备注册信息。
  二选一。
