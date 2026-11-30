# 上游包清单：aTrust 2.5.16.20（linux/ubuntu/amd64）

本文件是**金蝶专用版**锁定的上游 aTrust 客户端包的事实清单。所有数字都是从包内
直接读出来的，不引用第三方转述；复核命令见文末。

机器可读版本：[`atrust-2.5.16.20-linux-amd64.json`](atrust-2.5.16.20-linux-amd64.json)。

> 本仓库**不分发**该包。它属于深信服，受其许可约束，请自行从官方 CDN 获取。

---

## 1. 包身份

| 项 | 值 |
| --- | --- |
| 下载地址 | `https://atrustcdn.sangfor.com/standard/linux/2.5.16.20/ubuntu/amd64/aTrustInstaller_amd64.deb` |
| 文件名 | `aTrustInstaller_amd64.deb` |
| 大小 | `144354734` B（137.7 MiB） |
| SHA-256 | `f5fb4939ef1423252d3451e9eee7c500970e114ac65bd94288b78feaaf1de0d9` |
| ETag | `"ltFxJa_6vlJY5NK37hd-MrYhjKIE"` |
| Last-Modified | `Mon, 25 Aug 2025 09:17:37 GMT` |
| Content-Type | `application/x-debian-package` |
| ar 成员 | `debian-binary` / `control.tar.gz` / `data.tar.xz` |

`ETag` 与 `Last-Modified` 用来判断 CDN 上的包有没有被静默替换：只要 `sha256`
还是这个值，包内容就没变。**版本号相同不等于内容相同**，请以 sha256 为准。

## 2. control 字段

```
Package:       cn.com.sangfor.atrust
Version:       2.5.16.20
Architecture:  amd64
Maintainer:    Sangfor Technologies
Section:       net
Priority:      optional
Installed-Size: 200000
Homepage:      http://www.sangfor.com.cn
Note:          The browser will be forcibly closed during installation.
```

两个值得注意的点：

- **没有 `Depends:` 字段**。包内不声明任何依赖，但实际运行需要 glibc、libstdc++6、
  Qt5 相关 X 库和 `/dev/net/tun`。`preinst` 会自己 `dpkg-query -W libstdc++6`
  做一次检查。装到非 Debian 系统（Arch/Fedora）时这些依赖必须手动满足。
- `Note` 是真的：`preinst` 和 `environment_check` 里有 `kill -9` firefox 的逻辑，
  安装会**强杀正在运行的 Firefox**。

## 3. 内容清单

共 **6256** 个条目。

| 位置 | 条目数 |
| --- | --- |
| `usr/share/sangfor` | 6224 |
| `opt/apps/cn.com.sangfor.atrust` | 14 |
| `usr/lib/systemd` | 8 |
| `usr/share/applications` / `usr/share/pixmaps` | 2 / 2 |

`resources/` 内部细分：

| 子目录 | 条目数 | 作用 |
| --- | --- | --- |
| `resources/app` | 6006 | Electron 前端（含 `static/assets.zip`、`web/old/jssdk`） |
| `resources/bin` | 76 | `aTrustAgent`、`libaTrustSDK.so`、`aTrustXtunnel-64`、plugins |
| `resources/lib` | 36 | 自带的 Qt5 / ICU / X 库 |
| `resources/shell` | 10 | `aTrustDaemon.sh` 等启停脚本 |

体积 Top 6（说明为什么解出来的 runtime root 那么大）：

| 文件 | 大小 |
| --- | --- |
| `aTrustTray` | 129,796,744 B |
| `resources/bin/aTrustXtunnel-64` | 26,026,920 B |
| `resources/lib/libicudata.so.55` | 25,916,520 B |
| `.../aTrustCore/libUemPlugin.so` | 21,703,616 B |
| `.../aTrustCore/libaTrustCore.so` | 18,962,736 B |
| `resources/app/static/assets.zip` | 12,934,316 B |

`aTrustTray` 一个文件就占 129 MB，而 lite 运行时根本不需要它（不需要托盘 UI），
这也是 `init-atrust-runtime.sh` 能裁到几百 MB 的原因。

## 4. SDK

| 项 | 值 |
| --- | --- |
| 库 | `resources/bin/libaTrustSDK.so` |
| 大小 | 1,645,912 B |
| 导出 `T` 符号 | 155 个 |
| `atrust_*` C API | **27 个** |
| 编译器 | `GCC: (Ubuntu 7.3.0-16ubuntu3) 7.3.0` |
| 最高 `GLIBCXX` | `3.4.22` |

27 个 C API：

```
atrust_initial              atrust_uninitial
atrust_sync_query_status    atrust_sync_login
atrust_sync_login_by_pwd    atrust_sync_login_by_sms
atrust_sync_login_by_totp   atrust_sync_login_by_radius
atrust_sync_fetch_sms       atrust_sync_logout
atrust_common_http_request  atrust_error_string
atrust_regist_listener      atrust_clear_listener
atrust_get_app_version      atrust_get_cssdk_version
atrust_get_target_modules_version
atrust_start_tray           atrust_exit_tray
atrust_start_diagnosis      atrust_collect_log
atrust_check_update         atrust_start_update
atrust_auto_update          atrust_skip_update
atrust_get_update_status    atrust_free
```

**这里没有验证码相关的任何入口**——没有 `regetRandCode`，`atrust_sync_login_by_pwd`
也只有 user/pwd/flag/auth_type 四个参数。这是本项目要走浏览器兜底的根本原因，
详见 [`../atrust-captcha-interface.md`](../atrust-captcha-interface.md)。

`GLIBCXX_3.4.22` 是个硬约束：用比它更新的工具链编出来的 supervisor 如果引用了
更新的符号，放进 runtime root 里会起不来。`npm test` 里的 `compiled supervisor
requires GLIBC_*` 检查就是拦这个。

## 5. 运行时组件

- 插件只有 `aTrustCore` 一个。
- systemd 单元：
  - system：`aTrustDaemon.service`、`aTrustShell.service`、`aTrustTray@.service`
  - user：`aTrustShell.service`、`aTrustTray.service`
- `aTrustDaemon.service` 是 `Type=forking` + `Restart=always` +
  `RestartForceExitStatus=SIGKILL SIGSEGV SIGABRT SIGTERM SIGBUS SIGSTOP`，
  `KillMode=process`。也就是说**杀掉 daemon 会被 systemd 立刻拉起来**，
  lite 运行时里必须绕开 systemd 直接管进程，否则会和宿主 daemon 抢资源。
- 自带 `resources/lib/libxcb.so.1`。把这个目录塞进 `LD_LIBRARY_PATH` 会让
  `aTrustAgent` 优先解析包内那份 xcb 而不是系统的，这是本项目踩过的坑之一，
  处理方式见 [`../design.md`](../design.md)。

## 6. 前端（jssdk）

`resources/app/web/old/jssdk` 共 **54** 个文件，是 aTrust 客户端自带的
网页版 SDK。图形验证码的完整 HTTP 流程就是从这里的
`api.js`、`api/init.js`、`business/auth_password.js` 和 `assets/*.js` 里的
`GraphCode` 组件读出来的，不是抓包猜的。

## 7. 复核命令

不用装 dpkg（Arch 上没有），用 `ar` + `tar` 就够：

```bash
URL=https://atrustcdn.sangfor.com/standard/linux/2.5.16.20/ubuntu/amd64/aTrustInstaller_amd64.deb
EXPECT=f5fb4939ef1423252d3451e9eee7c500970e114ac65bd94288b78feaaf1de0d9

curl -fL --retry 3 -o aTrustInstaller_amd64.deb "$URL"
echo "${EXPECT}  aTrustInstaller_amd64.deb" | sha256sum -c -

# control
ar p aTrustInstaller_amd64.deb control.tar.gz | tar -xzO ./control

# 清单 / 体积
ar p aTrustInstaller_amd64.deb data.tar.xz | tar -tf - | wc -l
ar p aTrustInstaller_amd64.deb data.tar.xz | tar -tvf - | sort -k3 -n -r | head

# SDK 符号
ar p aTrustInstaller_amd64.deb data.tar.xz \
  | tar -xJ -O ./usr/share/sangfor/aTrust/resources/bin/libaTrustSDK.so > /tmp/libaTrustSDK.so
nm -D --defined-only /tmp/libaTrustSDK.so | awk '$2=="T"{print $3}' | grep '^atrust'
```

或者直接用仓库里的脚本，它把 sha256 校验和版本目录都封装好了：

```bash
bash scripts/fetch-atrust-deb.sh --version 2.5.16.20 --out ./aTrustInstaller_amd64.deb
```
