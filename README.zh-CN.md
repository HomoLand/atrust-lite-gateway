# aTrust Lite Gateway

> English version: [README.md](README.md)

aTrust Lite Gateway 是一个 SDK-only 的深信服 aTrust 轻量网关。它只对外提供一个稳定能力：VPN 隧道连接成功后，开放一个 SOCKS5 入口。

这个项目刻意保持窄边界：不带 GUI、VNC/noVNC、浏览器自动化、邮箱验证码轮询、路由同步引擎、DNS facade 或 OpenClash 配置。这些都应该放在使用者自己的网络编排层。

## 它解决什么

- 空闲时只保留 PID 1 和一个原生 C helper。
- 只有显式发起连接时才启动 `aTrustCore`。
- 通过“请求短信 -> 用户提交验证码”的显式流程处理短信 MFA。
- SDK 登录成功并确认隧道后，才启动 `aTrustXtunnel` 和 `microsocks`。
- host 侧 SOCKS gate 只在 connected 状态打开，其它状态 fail closed。
- host 侧 watchdog 持续收敛 gate 状态，并可按配置通过已连接的 SOCKS
  endpoint 做 keepalive 探针。
- 断开连接或短信会话超时后，停止 tunnel/SOCKS 进程，回到低资源空闲态。

## 设计边界

项目只负责 aTrust 到 SOCKS 的这一段：

```text
operator -> helper API -> aTrust SDK/Core/Xtunnel -> microsocks -> host SOCKS gate
```

下游怎么使用这个 SOCKS，由使用者决定。比如：

- 路由器或代理系统可以把特定流量指向 SOCKS。
- DNS、OpenClash、规则集、路由同步可以作为独立组件接入。
- 运维面板可以通过 helper API 做状态展示和 connect/submit-sms/disconnect 操作。

这些下游集成都不进入本仓库核心。

## 仓库结构

- `scripts/atrust-sdk-helper.c`：围绕 aTrust SDK 的原生 helper。
- `scripts/atrust-lite-runtime.sh`：极简 PID 1 runtime。
- `scripts/atrust-vpn-run.sh`：Docker 容器启动器。
- `scripts/atrust-socks-gate-sync.sh`：host 侧 iptables SOCKS gate。
- `scripts/atrust-session-watchdog.py`：host 侧状态 watchdog 和可选 keepalive runner。
- `scripts/*-atrust-lite*.ps1`：Windows 工作站上的部署、连接、短信、断开和 live check 脚本。
- `docs/design.md`：设计说明、安全规则和验证模型。

## 运行要求

- 一台 Linux gateway host，具备 Docker、systemd、iptables 和 `/dev/net/tun`。
- 一个包含授权 aTrust 安装和 SDK library 的基础镜像。脚本默认使用 `hagb/docker-atrust:latest`。
- gateway host 上具备 root 或 passwordless sudo，用于部署和管理 iptables gate。
- 操作工作站具备 PowerShell 和 OpenSSH。

本仓库不分发深信服 aTrust 二进制、SDK library、许可证、凭据或任何公司专属配置。

## 快速开始

在工作站配置 SSH 目标：

```powershell
$env:ATRUST_LITE_HOST = "<gateway-host>"
$env:ATRUST_LITE_SSH_USER = "root"
$env:ATRUST_LITE_SSH_IDENTITY = "<path-to-key>"
```

部署 runtime：

```powershell
npm run deploy
```

在 gateway host 上创建 root-only runtime env：

```bash
sudo install -d -m 0700 /srv/atrust-vpn/root/.atrust-lite
sudoedit /srv/atrust-vpn/root/.atrust-lite/helper.env
```

最小 `helper.env` 示例：

```dotenv
ATRUST_SERVER=https://connect.example:443
ATRUST_USERNAME=alice
ATRUST_PASSWORD=change-me
ATRUST_HELPER_TOKEN=change-me
```

可选 keepalive 探针配置在 gateway host 的
`/etc/atrust-vpn/session-watchdog.env`：

```dotenv
ATRUST_KEEPALIVE_URLS=
ATRUST_KEEPALIVE_INTERVAL_SECONDS=300
```

除非已经验证过安全、稳定、属于使用方自己的 endpoint，否则保持
`ATRUST_KEEPALIVE_URLS` 为空。

请求短信验证码，再提交收到的验证码：

```powershell
npm run request-sms
npm run submit-sms -- -SmsCode 123456
```

验证 connected 状态：

```powershell
npm run live -- -Expect Connected
```

断开连接：

```powershell
npm run disconnect
```

## 配置变量

工作站侧：

- `ATRUST_LITE_HOST`：gateway SSH host。
- `ATRUST_LITE_SSH_USER`：gateway SSH user。
- `ATRUST_LITE_SSH_IDENTITY`：SSH private key path。

gateway/container 侧：

- `ATRUST_SERVER`：aTrust controller URL。
- `ATRUST_USERNAME` / `ATRUST_PASSWORD`：aTrust 登录凭据，放在 root-only `helper.env`。
- `ATRUST_DOMAIN`：可选，给裸用户名追加的登录域。
- `ATRUST_HELPER_TOKEN`：helper API bearer token。
- `ATRUST_PENDING_SMS_TTL_SECONDS`：短信会话 TTL。
- `ATRUST_BOOTSTRAP_DNS_PRIMARY` / `ATRUST_BOOTSTRAP_DNS_SECONDARY`：隧道建立前的 resolver。
- `ATRUST_BOOTSTRAP_HOSTS`：可选 bootstrap hosts。

脚本仍兼容 `HOMOSHELL_ATRUST_*` 工作站变量，方便从 HomoShell 集成迁移；新部署建议使用 `ATRUST_LITE_*`。

## 安全模型

- 不绕过、不削弱 MFA。
- OTP 只作为用户显式输入，不持久化。
- Docker 不直接 publish SOCKS；host gate 只在 verified connected 状态打开。
- watchdog 会在外部 session 过期后收口 stale 状态，避免留下半开的 SOCKS gate。
- `/status` 在 idle 状态不会唤醒 SDK，也不会启动 aTrust 进程。
- 公司域名、路由、DNS 规则、凭据、token 都留在运行环境，不进仓库。

## 验证

静态 invariant 测试：

```powershell
npm test
```

live 检查：

```powershell
npm run live -- -Expect Idle
npm run live -- -Expect PendingSms
npm run live -- -Expect Connected
```

## License

MIT
