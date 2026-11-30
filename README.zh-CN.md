# aTrust Lite Gateway —— 金蝶专用版

> English version: [README.md](README.md)

aTrust Lite Gateway 是一个 SDK-only 的深信服 aTrust 最小运行时。它用 Rust
supervisor 包住 aTrust SDK 登录流程，按需启动 Core/Xtunnel，并且只在 VPN
隧道连接成功后开放内置 SOCKS5 入口。

> **金蝶专用版。** 这棵树针对一个具体租户调过：金蝶 aTrust 门户在密码认证环节
> 强制点选式图形验证码。默认值在 [`profiles/kingdee.env`](profiles/kingdee.env)，
> 运维手册在 [`docs/kingdee.md`](docs/kingdee.md)。通用能力完全不变——把这两个
> 文件当不存在，就是原来的通用项目。

本仓库不分发深信服 aTrust 二进制、SDK library、许可证、凭据，或包含这些内容
的预构建镜像。两条安装路径都会在用户本地从官方 `.deb` 文件或 HTTPS 下载地址
初始化 runtime。

## 包含内容

- `scripts/atrust-lite-supervisor.rs`：Rust supervisor、helper API、短信/动态口令
  流程、aTrust Core/Xtunnel 生命周期管理、stale-session watchdog、可选隧道内
  keepalive 和内置 SOCKS5。
- `scripts/init-atrust-runtime.sh`：本地初始化器，从已授权的上游 aTrust `.deb`
  提取最小 runtime root。
- `scripts/fetch-atrust-deb.sh`：按内置目录下载锁定的上游 `.deb`，并校验字节数和
  SHA-256。
- `scripts/build-runtime-image.sh`：本地 Docker 镜像构建入口。
- `scripts/install-host-native.sh`：无 Docker 的本机安装入口。
- `scripts/Dockerfile.scratch` 和 `scripts/Dockerfile.slim`：可选镜像配方，
  只消费本地生成的 `atrust-lite-root/`。
- `scripts/atrust-vpn-run.sh`：可选 Docker runtime 启动器。
- `scripts/atrust-socks-gate-sync.sh`：host 侧 fail-closed SOCKS gate。
- `scripts/atrust-captcha.py`、`scripts/atrust-web-login.py`、
  `scripts/atrust-relogin.sh`：带图形验证码的登录路径，见
  [图形验证码网关](#图形验证码网关)。
- `scripts/*-atrust-lite*.ps1`：Windows 侧部署、连接、短信、断开、镜像构建和
  live check 命令。
- `docs/design.md`：实现说明和验证规则。
- `docs/upstream/`：锁定上游包的事实清单——体积、SHA-256、control 字段、
  文件构成和 SDK 符号表。

稳定数据路径：

```text
operator script -> Rust supervisor API -> aTrust SDK/Core/Xtunnel -> embedded SOCKS5
```

## 运行要求

- 一台 Linux gateway host，具备 systemd、iptables 和 `/dev/net/tun`。
- 已授权访问上游深信服 aTrust Linux `.deb`。
- 构建/安装主机上有 Rust `rustc` 和 C linker；或者传入已编译的
  `atrust-lite-supervisor`。预编译路径不会在 gateway 上留下编译工具链。
- scratch 或本机运行的 runtime root 需要构建/安装主机提供常见 aTrust 共享库依赖，
  例如 `libx11-6`、`libxtst6`、`libproxy1v5`、`libharfbuzz0b`、`libgl1`
  等。host-native installer 会在 apt 系统上自动安装这些包；使用 URL 初始化时，
  构建主机还需要 `curl` 或 `wget`。
- 只有选择镜像部署时才需要 Docker。
- 只有使用 Windows 侧操作脚本时才需要 PowerShell 和 OpenSSH。

## 预检

安装前可以先在目标 Linux gateway 上跑 doctor：

```bash
sudo bash scripts/doctor-atrust-lite.sh \
  --atrust-deb ./aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256>
```

如果使用 URL 初始化：

```bash
sudo bash scripts/doctor-atrust-lite.sh \
  --atrust-url https://example.invalid/aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256>
```

构建和安装流程的 URL 始终由操作者传入，项目自己不会去访问网络。金蝶专用版另外
维护了一份锁定包目录（`scripts/fetch-atrust-deb.sh --list`），并在 `docs/upstream/`
里记录了该包的字节数、SHA-256 和 CDN 元信息，便于复现"这棵树是对着哪个包调出来的"。
用不用这份目录是可选的。

## 锁定的上游包

| 版本 | 平台 | 大小 | SHA-256 |
| --- | --- | --- | --- |
| `2.5.16.20` | linux/ubuntu/amd64 | 144,354,734 B | `f5fb4939ef1423252d3451e9eee7c500970e114ac65bd94288b78feaaf1de0d9` |

```bash
bash scripts/fetch-atrust-deb.sh --version 2.5.16.20 \
  --accept-upstream-license --out ./aTrustInstaller_amd64.deb
```

包元数据、文件构成和完整的 `atrust_*` 符号表：
[`docs/upstream/atrust-2.5.16.20-linux-amd64.md`](docs/upstream/atrust-2.5.16.20-linux-amd64.md)。

用这个包构建的运行时镜像已发布为 `yimiaoxiehou/atrust-lite-gateway:2.5.16.20`
（linux/amd64，压缩后 107 MB，`scratch` 基础镜像）。镜像里含裁剪过的厂商二进制，
所以拉取它等于接受深信服的许可条款，而不是本项目的；git 树本身仍然不分发任何
aTrust 二进制。

## 包校验

如果传入本地 `--atrust-deb`，doctor 会检查文件是否存在、可选的 `--sha256`
是否匹配、是否是可读取的 Debian 包，并检查包里是否包含预期的 aTrust
SDK/Core payload 路径：

- `/usr/share/sangfor/aTrust/resources/bin/aTrustAgent`
- `/usr/share/sangfor/aTrust/resources/bin/aTrustXtunnel-64`
- `/usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so`
- `/usr/share/sangfor/aTrust/resources/bin/plugins/aTrustCore/libaTrustCore.so`

如果传入 `--atrust-url`，doctor 不会下载包；它只检查 URL 必须是 HTTPS、
本机有下载工具、传入的 SHA-256 格式正确。安装和镜像构建流程会在用户本地
下载、校验 SHA-256、解包、检查必要 aTrust 文件、裁剪 GUI 资源，并在生成
runtime root 前检查共享库依赖是否完整。

## 预编译 Supervisor

GitHub Releases 可以提供从本仓库 Rust 源码构建的 `atrust-lite-supervisor`
二进制。这个 artifact 只包含开源 supervisor，不包含深信服 aTrust 二进制、SDK
library、凭据、runtime root 或镜像。

使用预编译 supervisor 可以避免在 gateway 上安装 Rust：

```bash
sudo bash scripts/install-host-native.sh \
  --atrust-deb ./aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256> \
  --supervisor-bin ./atrust-lite-supervisor \
  --accept-upstream-license
```

## 本机运行

不使用 Docker，直接安装到 gateway：

```bash
sudo bash scripts/install-host-native.sh \
  --atrust-deb ./aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256> \
  --accept-upstream-license
```

也可以用用户提供的 HTTPS URL 初始化：

```bash
sudo bash scripts/install-host-native.sh \
  --atrust-url https://example.invalid/aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256> \
  --accept-upstream-license
```

在 gateway 上填写 root-only helper 配置：

```bash
sudoedit /srv/atrust-vpn/root/.atrust-lite/helper.env
sudo systemctl restart atrust-lite-host.service
```

最小 `helper.env`：

```dotenv
ATRUST_SERVER=https://connect.example:443
ATRUST_USERNAME=alice
ATRUST_PASSWORD=change-me
ATRUST_HELPER_TOKEN=change-me
```

可选 keepalive 流量可以写在 `/etc/atrust-vpn/runtime.env`。这里应使用适合定期接收
匿名 `GET` 的内网 URL。数据面健康后，Rust supervisor 会建立 SOCKS 隧道、发送
真实请求并验证 HTTP 状态行；HTTPS 证书使用 runtime CA bundle 校验。它不跟随重定向，
也不要求 runtime 内包含 curl。

```dotenv
ATRUST_KEEPALIVE_URLS=https://internal.example.com/
ATRUST_KEEPALIVE_INTERVAL_SECONDS=60
ATRUST_KEEPALIVE_TIMEOUT_SECONDS=8
```

内置 SOCKS 默认最多接受 256 个外部客户端；未完成握手 10 秒后释放槽位，已建立的
空闲转发 120 秒后结束。可以在同一个 runtime env 文件里通过
`ATRUST_SOCKS_MAX_CLIENTS`、`ATRUST_SOCKS_HANDSHAKE_TIMEOUT_SECONDS` 和
`ATRUST_SOCKS_IO_TIMEOUT_SECONDS` 覆盖这些值。

本机安装还会启用每小时执行的日志清理 timer。已关闭的 aTrust 日志最多保留 7 天，
并限制在 256 MiB；supervisor 状态日志限制在 64 MiB。正在写入或最近 10 分钟修改的
文件不会被删除，journald 持久日志限制在 64 MiB。可以在
`/etc/atrust-vpn/runtime.env` 中通过 `ATRUST_VENDOR_LOG_MAX_BYTES`、
`ATRUST_STATE_LOG_MAX_BYTES` 和 `ATRUST_LOG_MAX_AGE_DAYS` 覆盖文件日志策略。

## 本地构建镜像

在允许访问上游 aTrust 包的机器上构建镜像：

```bash
bash scripts/build-runtime-image.sh \
  --atrust-deb ./aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256> \
  --accept-upstream-license \
  --tag atrust-lite-runtime:local
```

也可以用 URL 初始化：

```bash
bash scripts/build-runtime-image.sh \
  --atrust-url https://example.invalid/aTrustInstaller_amd64.deb \
  --sha256 <expected-sha256> \
  --accept-upstream-license
```

运行本地镜像：

```bash
sudo env ATRUST_IMAGE=atrust-lite-runtime:local bash scripts/atrust-vpn-run.sh
```

## 操作命令

在工作站配置 gateway SSH 目标：

```powershell
$env:ATRUST_LITE_HOST = "<gateway-host>"
$env:ATRUST_LITE_SSH_USER = "root"
$env:ATRUST_LITE_SSH_IDENTITY = "<path-to-key>"
```

请求短信、提交收到的验证码、验证并断开：

```powershell
npm run request-sms
npm run submit-sms -- -SmsCode <sms-code>
npm run live -- -Expect Connected
npm run disconnect
```

在 gateway 上也可以直接调用 helper API：

```bash
token="$(awk -F= '/^ATRUST_HELPER_TOKEN=/{print $2}' /srv/atrust-vpn/root/.atrust-lite/helper.env)"
curl -fsS -H "Authorization: Bearer ${token}" http://127.0.0.1:54680/status
curl -fsS -X POST -H "Authorization: Bearer ${token}" http://127.0.0.1:54680/connect
curl -fsS -X POST -H "Authorization: Bearer ${token}" \
  -d '{"smsCode":"123456"}' http://127.0.0.1:54680/submit-sms

# 动态口令（TOTP）登录
curl -fsS -X POST -H "Authorization: Bearer ${token}" \
  -d '{"totp":"123456"}' http://127.0.0.1:54680/submit-totp

# 只做诊断：返回服务端要求的二次认证方式
curl -fsS -X POST -H "Authorization: Bearer ${token}" http://127.0.0.1:54680/auth-start
```

从 Windows 触发远端本地镜像构建：

```powershell
npm run build-image -- -HostName <gateway-host> -User <ssh-user> `
  -AtrustDeb .\aTrustInstaller_amd64.deb `
  -Sha256 <expected-sha256> `
  -AcceptAtrustLicense
```

## 图形验证码网关

部分租户在密码认证环节强制**点选式图形验证码**。PC SDK 完全没有验证码入口
（`atrust_sync_login_by_pwd` 只有 user / password / flag / auth type 四个参数），
所以 SDK 路径必然停在 `75500000`，重试多少次都一样。仓库内提供两条兜底路径：

| 脚本 | 作用 |
| --- | --- |
| `scripts/atrust-captcha.py` | 纯 HTTP：`authConfig` → `checkCode` → `auth/psw`，无浏览器、无 Selenium，含 `fetch`/`grid`/`login` 子命令 |
| `scripts/atrust-web-login.py` | 通过 CDP 接管已在运行的 Chromium，复用 `tid`/`tid.sig`，填表 + 点验证码 + 按需提交 TOTP |
| `scripts/atrust-relogin.sh` | 宿主机侧自愈封装：探测 SOCKS，隧道断开时自动在容器内重跑浏览器登录 |

```bash
# 纯 HTTP：取验证码、按坐标提交
python3 scripts/atrust-captcha.py fetch --server https://atrust.example.com --out /tmp/cap.png
python3 scripts/atrust-captcha.py login --server https://atrust.example.com --coordinates "132,78 156,97 78,31"

# 浏览器辅助：复用受托设备 cookie，完全免验证码
ATRUST_USERNAME=user@example.com python3 scripts/atrust-web-login.py --cdp http://127.0.0.1:55555

# 自愈
ATRUST_HEALTH_TARGET=10.0.0.10:5432 bash scripts/atrust-relogin.sh --check
```

一旦存下 `tid` / `tid.sig`，后续登录可以完全跳过图形验证码。完整协议说明、错误码表，
以及会让登录静默失败的五个顺序坑，见
[`docs/atrust-captcha-interface.md`](docs/atrust-captcha-interface.md)。

## 故障排查

- `one of --atrust-deb or --atrust-url is required`：需要提供本地官方包或用户自带
  HTTPS URL。
- `rustc is required`：安装 Rust，或传入兼容的 `--supervisor-bin`。
- `compiled supervisor requires GLIBC_*`：用更旧兼容的 userspace 重新编译，或使用
  匹配 runtime root 的 release binary。
- keepalive 失败：确认 URL 使用 `http://` 或 `https://`，能在 aTrust 内解析、接受
  HTTP `GET`；HTTPS 目标的证书还必须受 runtime CA bundle 信任。
- host-native 模式下 Docker 被拉起：检查并停用遗留的本地 Docker 相关 unit，尤其是
  `atrust-openclash-route-sync.*`。
- `dataPlane.status` 是 `unhealthy`：检查 DNS/SOCKS 健康探测目标和 aTrust tunnel
  设备状态。

## 安全说明

- 不绕过或削弱 MFA。
- 验证码只作为显式用户输入接收，不持久化。
- 只有确认 connected 后才开放 SOCKS。
- `/status` 不能在 idle 时唤醒 SDK 或启动 aTrust 进程。
- Keepalive URL 属于本地 runtime 配置，本项目不会提交这些地址。
- 凭据、token、内部域名和路由策略都留在本地 runtime 配置。

## 验证

```powershell
npm test
```

## License

MIT
