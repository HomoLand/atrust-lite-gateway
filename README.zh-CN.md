# aTrust Lite Gateway

> English version: [README.md](README.md)

aTrust Lite Gateway 是一个 SDK-only 的深信服 aTrust 最小运行时。它用
Rust supervisor 包住 aTrust SDK 登录流程，按需启动 VPN 隧道，并且只在隧道
连接成功后开放内置 SOCKS5 入口。

## 包含内容

- `scripts/atrust-lite-supervisor.rs`：Rust supervisor、helper API、短信流程、
  aTrust Core/Xtunnel 生命周期管理、stale-session watchdog，以及内置 SOCKS5
  listener。
- `scripts/Dockerfile.scratch`：可选最小镜像配方，只保留 supervisor 和 aTrust
  核心运行文件需要的内容。
- `scripts/Dockerfile.slim`：可选 Debian-based 镜像配方，用于排障和兼容。
- `scripts/atrust-vpn-run.sh`：可选 Docker runtime 启动器。
- `scripts/atrust-socks-gate-sync.sh`：host 侧 fail-closed SOCKS gate；stale
  session 收敛由 Rust supervisor 内置处理。
- `scripts/*-atrust-lite*.ps1`：Windows 侧部署、连接、短信、断开和 live check
  命令。
- `docs/design.md`：更底层的设计和验证说明。

稳定接口很小：

```text
operator script -> Rust supervisor API -> aTrust SDK/Core/Xtunnel -> embedded SOCKS5
```

Docker 只是一种部署方式。这个项目的边界是最小 aTrust runtime、helper API、
操作脚本，以及 SOCKS 暴露保护。

## 运行要求

- 一台 Linux gateway host，具备 systemd、iptables 和 `/dev/net/tun`。
- runtime 可以访问已授权的 aTrust 安装和 SDK library。
- 如使用内置 Docker runner 或镜像配方，需要 Docker。
- deploy 阶段需要 gateway 能在临时 source-image build container 内安装最新
  Rust toolchain。
- gateway host 上具备 root 或 passwordless sudo。
- 操作工作站具备 PowerShell 和 OpenSSH。

本仓库不分发深信服 aTrust 二进制、SDK library、许可证、凭据或公司专属配置。

## 快速开始

在工作站配置 gateway SSH 目标：

```powershell
$env:ATRUST_LITE_HOST = "<gateway-host>"
$env:ATRUST_LITE_SSH_USER = "root"
$env:ATRUST_LITE_SSH_IDENTITY = "<path-to-key>"
```

部署 runtime：

```powershell
npm run deploy
```

可选：基于已有授权 aTrust 镜像构建最小 runtime 镜像：

```powershell
npm run build-image -- -HostName <gateway-host> -User <ssh-user>
```

如果需要用于排障的 Debian-based 镜像，可以加 `-Flavor slim`。

使用 Docker 时，`scripts/atrust-vpn-run.sh` 读取 `ATRUST_IMAGE`；默认值仍是
`hagb/docker-atrust:latest`，用于兼容旧部署。

在 gateway host 上创建 root-only runtime env：

```bash
sudo install -d -m 0700 /srv/atrust-vpn/root/.atrust-lite
sudoedit /srv/atrust-vpn/root/.atrust-lite/helper.env
```

最小 `helper.env`：

```dotenv
ATRUST_SERVER=https://connect.example:443
ATRUST_USERNAME=alice
ATRUST_PASSWORD=change-me
ATRUST_HELPER_TOKEN=change-me
```

请求短信、提交收到的验证码，并验证隧道：

```powershell
npm run request-sms
npm run submit-sms -- -SmsCode 123456
npm run live -- -Expect Connected
```

断开连接：

```powershell
npm run disconnect
```

## 边界

本仓库不包含网络路由策略、DNS facade、OpenClash provider 同步、站点探测或
公司域名自动化。这些属于部署环境和 operator 配置，不属于公开 runtime。
