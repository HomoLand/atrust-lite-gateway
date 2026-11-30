# aTrust 图形验证码接口（点选式）

某租户的 aTrust 网关在密码认证环节强制图形验证码。下文统一用
`atrust.example.com` / `user@example.com` 指代真实网关与账号（均已脱敏）。
**PC SDK 的 C API 没有任何验证码入口**（`atrust_sync_login_by_pwd` 只有
user/pwd/flag/auth_type 四个参数），所以走 SDK 只能拿到 `75500000`。本文件记录的是
绕过 SDK、直接走服务端 HTTP 接口完成「密码 + 验证码」的完整方法，已实测成功。

接口来源：aTrust 客户端自带前端 `resources/app/web/old/jssdk/`
（`api.js`、`api/init.js`、`business/auth_password.js`）与 `assets/*.js` 中的
`GraphCode` 组件，非猜测。

---

## 1. 建立会话

```
GET /passport/v1/public/authConfig?needTicket=1&mod=1&clientType=SDPClient&platform=Linux&lang=zh-CN&rnd=<毫秒时间戳>
```

响应 `Set-Cookie`：`sid`、`sid.sig`、`sid-legacy`、`sid-legacy.sig`、`straceid`、`lang`。
必须带 cookie jar 保存，后续所有请求共用。

响应 `data` 中本次用得到的关键字段：

| 字段 | 用途 |
| --- | --- |
| `pubKey` | RSA 模数（十六进制字符串，2048 bit） |
| `pubKeyExp` | `65537` |
| `antiReplayRand` | 防重放随机串，参与密码加密 |
| `security.csrfToken` | 后续 POST 必须放在 `x-csrf-token` 头 |
| `guid` / `clientVerifyCode` | 客户端标识，非验证码，勿混淆 |

`code != 0` 时直接失败，无会话则后续全部返回 `75500002 会话无效`。

## 2. 取验证码图片

```
GET /passport/v1/public/checkCode?clientType=SDPClient&platform=Linux&lang=zh-CN&rnd=<毫秒时间戳>
```

- 成功：`200` + `content-type: image/jpeg`，**272 × 192**，底部 32px 是提示条
  （例如「请依次点击 "辟" "栽" "急"」）。
- 失败：`200` + `application/json`，`{"code":75500002,"message":"会话无效"}`。

注意事项：

- **有效期约 60 秒**（前端 `GraphCode` 组件里 `(now - loadedAt) > 60000` 即判超时）。
  超时提交会得到 `75500000 "图形验证码已超时，请重试"`。
- 每次 GET 都会刷新，旧图立即失效。
- `graphCodePath = /passport/v1/public/graphCheckCodePath` 是前端硬编码的遗留字段，
  实际请求返回 404，**不要用**。

## 3. 提交密码 + 验证码

```
POST /passport/v1/auth/psw
Content-Type: application/x-www-form-urlencoded
x-csrf-token: <authConfig 的 security.csrfToken>
```

表单字段：

| 字段 | 值 |
| --- | --- |
| `username` | 如 `user@example.com` |
| `password` | `RSA_PKCS1_v1_5(密码 + "_" + antiReplayRand, pubKey, 65537)`，输出十六进制大写 |
| `rememberPwd` | `"0"` / `"1"` |
| `graphCheckCode` | `{"coordinates":[[x1,y1],[x2,y2],[x3,y3]],"width":272,"height":192}` |

- `graphCheckCode` 是**坐标 JSON 的字符串**（点选式），按提示顺序给出每个字的中心像素，
  坐标系为原图 272×192、左上角原点。
- 密码加密等价于 jsbn `RSAKey.encrypt`：`EM = 0x00 0x02 || PS(非零随机) || 0x00 || M`，
  然后 `c = M^e mod n`，左补零到 256 字节再转 hex。

### 成功响应

```json
{"code":0,"message":"密码认证成功","data":{
  "ticket":"d4b48634-..._e3223bf1-...",
  "env":{"need":true,"timing":"pre-login"},
  "nextService":"auth/authCheck",
  "nextServiceList":[{"authId":"-1","authType":"auth/authCheck"}],
  "skipSecondaryAuthStatus":1,"skipSecondaryAuthTimeout":7,
  "userName":"user","displayName":"张三"}}
```

### 常见错误码

| code | message | 含义 |
| --- | --- | --- |
| `0` | 密码认证成功 | 拿到 `ticket`，进入 `nextService` |
| `10000001` | 非法的请求 | 缺 `x-csrf-token`；响应 `data.csrfToken` 给了新的，换掉重试即可 |
| `75500000` | 图形验证码已超时，请重试 | 超过 60 秒，重新取图 |
| `75500000` | The characters has expired. Please try again | 未带坐标（SDK 路径的表现） |
| `75500002` | 会话无效 | 未建会话 / cookie 丢失 |

## 4. 后续步骤

`nextService = auth/authCheck`（终端环境检测），之后才可能到 `auth/totp`。
`skipSecondaryAuthStatus: 1` 说明二次认证（动态口令）在被跳过状态
（`skipSecondaryAuthTimeout: 7`，单位分钟），即同账号近期完成过 TOTP 时可跳过。

要把 lite 网关完全做成无头，还差：

1. `auth/authCheck` 的请求体（大概率是终端环境上报）；
2. 拿到最终 `ticket` 后如何交给 `aTrustXtunnel-64` 起隧道
   —— 可能通过 `/v1/service/online`（需要 `sidTicket`）或 `passport/v1/public/ticketExchange`。

## 5. 工具

`scripts/atrust-captcha.py`：

```bash
# 建会话 + 取图（60 秒有效期）
python3 scripts/atrust-captcha.py fetch --out /tmp/cap.jpg

# 生成坐标网格图，便于读出点击位置
python3 scripts/atrust-captcha.py grid --in /tmp/cap.jpg --out /tmp/cap_grid.png --step 20

# 提交（用户名/密码取 /etc/atrust-vpn/runtime.env，或 --env-file 指定）
sudo python3 scripts/atrust-captcha.py login --coords "108,44 190,62 98,94"
```

默认代理 `socks5h://127.0.0.1:1081`（`atrust-autologin` 容器提供的隧道），
可用 `--proxy` 或环境变量 `ATRUST_PROXY` 覆盖。脚本只依赖 `curl` 和 Python 标准库。

---

## 6. 后续链路的实测结论（2026-11-30 更新）

### 6.1 登录前环境上报

`auth/psw` 会返回 `"env":{"need":true,"timing":"pre-login"}`，意味着必须先上报终端环境：

```
POST /controller/v1/public/reportEnv
Content-Type: application/json
x-csrf-token: <authConfig 的 csrfToken>

{"ticket":"<auth/psw 返回的 ticket>",
 "deviceId":"<32 位十六进制>",
 "env":{"endpoint":{"device_id":"<同上>","device":{"type":"browser"}}}}
```

返回 `{"code":0,"message":"OK"}`。报文取自前端 `common.js` 的 `_reportBrowser()`。

### 6.2 authCheck 卡住

```
GET /passport/v1/auth/authCheck?clientType=SDPClient&lang=zh-CN&platform=Linux
```

- 不带任何查询参数 → 网关直接 `400 Bad Request`（HTML），必须带查询串。
- 不带 reportEnv 或使用 `auth/psw` **之前**的 cookie → `75500001 当前认证已超时`。
- 带 reportEnv + `auth/psw` **之后**的 cookie → `75510008 失败`（事务已接通，但校验未通过）。
- 已排除的变体：`type=sdk|browser`、`ticket` 查询参数、`token`/`sidTicket` 请求头、
  新旧 `antiReplayRand`、浏览器 UA、`Referer`/`Origin`、POST 表单/JSON（POST 一律 400/404）。
- 结论：`authCheck` 依赖的核心信息不在前端 JS 里可见，推测与**客户端终端环境上报内容**
  （`device.type` 之外的真实硬件/客户端信息）有关。纯 HTTP 复刻到这里性价比已很低。

### 6.3 已落地并被验证的方案：接管真实浏览器

既然 SDK 没有验证码入口、纯 HTTP 又卡在 `authCheck`，落地做法是**驱动真实浏览器**。
脚本 `scripts/atrust-web-login.py`，在 `atrust-autologin` 容器内执行。

它通过 remote debugging 端口接管容器里**已经在跑**的 Chromium，不新开浏览器进程，
沿用同一 profile，所以登录成功后的隧道行为与人工 VNC 登录一致。

```bash
python3 atrust-web-login.py --status                          # url / logged_in
python3 atrust-web-login.py                                   # 填表点登录；出现验证码则导出图片并退出 10
python3 atrust-web-login.py --coords "132,78 156,97 78,31"     # 按序点选，集满 3 点自动提交
```

退出码：`0` 已登录/成功 · `10` 需要验证码坐标 · `11` 需要 TOTP · `12` 失败。

**实测已通过（2026-11-30 15:16）**：

| 步骤 | 结果 |
| --- | --- |
| 调 `POST /passport/v1/user/logout` 登出 | `code:0`，隧道立即断开 |
| 脚本填表 + 勾协议 + 点登录 | 出现点选验证码「请依次点击 牙 繁 救」 |
| 按坐标点击 `132,78 / 156,97 / 78,31` | 直接进入 `#/app_center`，**未要求动态口令** |
| 恢复情况 | 250 条路由、SOCKS 1081 通、HTTP 8888 通、三个库 `:5432` 全通 |

关键坑（顺序错了就登不上）：

1. **必须勾《用户协议》**（`label.ix-checkbox`），且只在未勾时点，否则会来回切换把勾去掉。
2. **顺序必须是 勾协议 → 填账号 → 填密码**。勾选动作会触发 Vue 重渲染，把已填的密码清空，
   所以密码要最后填，并在点登录前校验 `value` 非空。
3. 验证码点击用 `ActionChains.move_to_element_with_offset`，W3C 语义下偏移量是
   **相对元素可视中心**，因此 `offset = 坐标 - 元素宽高/2`（本页元素就是 272×192，scale=1）。
4. 点满 3 个点后组件自动提交，不需要再点确认按钮。
5. 登录表单的账号框值可能只存本地部分（`user`），域名后缀由页面自己拼。

---

## 7. 认证流程增强（参考 kenvix/aTrustLogin）

参考 <https://github.com/kenvix/aTrustLogin> 的做法补齐了三件事，并都已实测。

### 7.1 会话复用 `tid` / `tid.sig`：免验证码（关键）

门户在验证码通过后会下发两个 cookie：

| cookie | 示例 | 含义 |
| --- | --- | --- |
| `tid` | `<tid-uuid>` | 已通过验证码的「可信设备」标识 |
| `tid.sig` | `<tid-sig>` | 对应签名 |

登录前把这组 cookie 注入浏览器，服务端就不再要求点选验证码。实测：

```
restored 2 session cookies
agree: True
password empty after fill, retry 1     # 刷新后重渲染，脚本自动重填
login-success (saved 2 reuse cookies)  # 没有出现验证码
tunnel-restored
```

会话存到 `/root/.atrust-data/atrust-web-session.json`（容器内路径，宿主侧对应
`/srv/atrust-autologin/root/.atrust-data/`，容器重建也不会丢）。
另外容器自带的 `/opt/atrust-autologin/main.py` 本来就会把全部 cookie 存进
`ATrustLoginStorage.pkl` 并在启动时还原，所以两条持久化路径互为备份。

### 7.2 TOTP 自动填充

`--totp-key <base32>` 时直接生成并填入动态口令（纯标准库 HMAC-SHA1 实现，
已用 RFC 6238 官方向量校验：`T=59 -> 94287082`、`T=1e9 -> 07081804`）。

本租户当前 `skipSecondaryAuthStatus=1`（跳过二次认证），实测登录不需要 TOTP；
但服务端随时可能恢复要求，所以能力先备好。

### 7.3 自愈脚本 `scripts/atrust-relogin.sh`

宿主侧一条命令搞定「检查 → 重登 → 恢复」：

```bash
sudo bash scripts/atrust-relogin.sh --check    # 只体检
sudo bash scripts/atrust-relogin.sh            # 掉线就自动重登
sudo bash scripts/atrust-relogin.sh --coords "x1,y1 x2,y2 x3,y3"   # 万一要验证码
```

- 健康检查 = 经 SOCKS5 `127.0.0.1:1081` 握手到内网目标（默认 `10.0.0.10:5432`，
  可用 `ATRUST_HEALTH_TARGET` 改）。
- 凭据从 `/etc/atrust-vpn/runtime.env` 只挑 `ATRUST_USERNAME/PASSWORD/TOTP_KEY`
  拷进容器 `/tmp`，用完即删，**不出现在命令行参数里**。
- 退出码与 `atrust-web-login.py` 对齐：`0` 已恢复 · `10` 需要验证码坐标 ·
  `11` 需要 TOTP · `12` 失败。

实测（15:22）：手动登出 → `--check` 报 `tunnel-down` → 直接跑自愈脚本 →
`restored 2 session cookies / login-success / tunnel-restored`，退出 0，三个库 `:5432` 全通。

### 7.4 从 README 借鉴、本次未启用的两项

- `--cookie_tid` / `--cookie_sig`：可以让容器自带的 `main.py` **自己**完成免验证码重登，
  这样连外层 watch 脚本都不需要。但生效需要重建容器（会丢掉容器可写层里已注册的
  aTrust 状态），当前隧道是好的，没有动。**新部署时建议直接带上**：
  ```
  ATRUST_OPTS='--portal_address="https://atrust.example.com" --username=... --password=... \
               --cookie_tid=<tid> --cookie_sig=<tid.sig> --keepalive 200 --interactive=True'
  ```
- `FORWARD_PORTS`：容器支持 `本地端口:内网IP:内网端口` 直接转发，比走 SOCKS 更适合
  长期连数据库。例如 `-e 'FORWARD_PORTS=15432:10.0.0.10:5432' -p 15432:15432`。
