# Mail Helper realtime push server

该服务为 Gmail 和 Outlook 提供实时新邮件通知：服务端托管 OAuth Refresh Token，通过 IMAP IDLE
监听收件箱，只读取新邮件的 `From`、`Subject`、`Date` 和 UID，并通过 HarmonyOS Push Kit 发送通知。
Gmail 另提供 HTTPS 邮件中转接口，手机的同步、正文获取、附件下载、发件和邮件状态修改通过服务端
连接 Gmail IMAP/SMTP；Outlook 仍由手机直接收发。

## 本地检查

生产运行使用 Python 3.12。安装测试依赖并执行：

```bash
python3.12 -m venv .venv
.venv/bin/pip install -e '.[dev]'
.venv/bin/pytest -q
```

## 配置

```bash
cp .env.example .env
python3.12 -c 'from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())'
```

把输出写入 `TOKEN_ENCRYPTION_KEY`，再为 `INSTALLATION_HASH_SECRET` 生成至少 32 字节随机值。
OAuth Client Secret、数据库密码只能保存在 `.env` 或服务器密钥管理服务中。

HarmonyOS NEXT/5.x Push 使用 v3 REST API 和服务账号 JWT，不使用旧版 Push OAuth Client ID/Secret：

1. 在华为开发者联盟 API Console 中选择应用所属项目，创建“推送服务 API”的服务账号密钥。
2. 下载 JSON 后保存为 `server/secrets/service-account.json`，不要提交到 Git，也不要将私钥粘贴到聊天或日志中。
3. 将 JSON 中的 `project_id` 写入 `.env` 的 `HUAWEI_PUSH_PROJECT_ID`。该值必须与
   AppGallery Connect 项目设置中的项目 ID 一致。

Docker Compose 会将该文件只读挂载为
`/run/secrets/huawei-push/service-account.json`，服务端使用 PS256 生成一小时有效的 JWT。

Google OAuth Web redirect URI：`https://你的域名/v1/oauth/callback/gmail`

Microsoft 个人账户 OAuth Web redirect URI：`https://你的域名/v1/oauth/callback/outlook`

Microsoft 个人账户使用 Authorization Code + PKCE 公共客户端流程。应用注册中配置上述 HTTPS 回调和
Client ID 即可，服务端不会向 Microsoft 发送 Client Secret，避免触发 `AADSTS90023`。

## OAuth 品牌公开页面

服务端提供了无需登录即可访问的 OAuth 品牌页面：

- 应用首页：`https://你的域名/`
- 隐私权政策：`https://你的域名/privacy`

同时兼容 `/mailhelper/` 和 `/mailhelper/privacy`。联系邮箱通过 `.env` 中的
`SUPPORT_EMAIL` 配置。Google OAuth 控制台中的首页和隐私政策必须使用部署完成后可公开访问的
HTTPS 地址。

## 部署

域名必须先配置 HTTPS 并反向代理到 `api:9999`，然后执行：

```bash
docker compose up -d --build
curl https://你的域名/health/ready
```

Compose 会依次启动 MySQL、执行 Alembic 迁移、启动 API 和 IMAP IDLE Worker。当前版本只应运行一个
worker 副本，由它管理全部账户监听。

## 一次性设备注册

新设备不能直接创建安装凭证。服务启动并完成数据库迁移后，在服务器上生成一个短期、仅可使用一次的
设备注册码：

```bash
docker compose exec api python -m app.registration_codes create --minutes 30
```

命令只显示一次明文注册码。打开邮箱助手的“设置 → 通知 → 设备安全注册”，输入该注册码完成注册。
注册成功后注册码立即失效，服务端恢复为关闭公开注册状态。已有设备使用安全存储中的安装令牌更新
Push Token，不需要再次输入注册码。

如果需要更换设备或应用重装后丢失安装令牌，可以重新执行生成命令。生成新注册码时，之前尚未使用的
注册码会立即作废。

## 隐私边界

- 数据库中的 Refresh Token 和短期 Access Token 均使用 Fernet 加密。
- 安装凭证只保存 HMAC，不保存明文。
- Push payload 不包含邮件正文。
- 日志不输出 Refresh Token、Access Token、完整 Push Token 或邮件正文。
- Gmail 中转请求处理正文、内嵌图片及附件，但不将这些内容写入服务端数据库或持久化文件。
- 中转接口仅允许安装令牌所属、已授权且启用的 Gmail 账户访问。IMAP/SMTP 目的地址固定，不能作为通用代理。
- 邮件操作结果保存在 `mail_operation_receipts`，避免 HTTP 响应丢失后重复移动邮件；移除账户时随账户删除。

## Gmail HTTPS 中转

更新服务端及 App 后，已使用服务端 OAuth 的 Gmail 账户自动切换。旧的本机 OAuth 账户需要移除后
重新添加并完成服务端授权。应用必须先完成一次性设备注册。

```bash
docker compose build
docker compose run --rm migrate
docker compose up -d
```

本次数据库迁移为 `0003`。应用的 `entry/src/main/ets/config/backend-config.json` 中 `baseUrl`
应指向手机不使用 VPN 时也可访问的 HTTPS 服务地址。服务端须能连接 `imap.gmail.com:993`、
`smtp.gmail.com:465` 和 `oauth2.googleapis.com:443`。内网穿透只解决手机到服务端的访问，不能解决
服务端本身无法访问 Gmail 的问题。

Google 控制台使用 Web OAuth 客户端及 `https://你的域名/v1/oauth/callback/gmail` 回调。
首次浏览器授权仍需能访问 Google 登录页；授权完成后的邮件收发不再由手机直接访问 Gmail。

初次同步最近 30 天内最多 200 封（该窗口无邮件时取最新 200 封）；增量同步每页最多 200 个新 UID，
未处理完的 UID 留到下一次同步，不跳过。历史邮件每页默认 50 封，保留原 UID/UIDVALIDITY。
Gmail 列表同步使用 `/gmail/summaries`：每个文件夹一次请求、一个 IMAP 连接批量读取邮件头与状态，
不下载正文、内嵌图片或附件。客户端每保存 25 封刷新列表，先展示收件箱，随后同步垃圾邮件和垃圾箱。
未下载正文的邮件在首次打开详情时加载，正文及附件信息缓存到手机；后续邮件头同步不会清空这些缓存。
未加载正文前，列表不显示正文摘要，正文搜索及离线阅读仅对已缓存内容生效。
Gmail 同账户同步在同一客户端运行环境中复用正在进行的任务，避免自动/手动重复同步。
正文和内嵌图片上限为 8 MB，附件编码内容上限为 56 MB（约 40 MB 原文件），附件按需获取。

如果使用 Nginx，邮件服务代理 location 建议允许以下请求大小和等待时间，并禁止缓存：

```nginx
client_max_body_size 64m;
proxy_read_timeout 180s;
proxy_send_timeout 180s;
proxy_cache off;
```

验收：关闭手机 VPN，测试 Gmail 同步、历史加载、已读/星标、垃圾箱/归档、附件打开/导出，以及含
抄送和密送的发信；在 Gmail 网页核对操作结果。该验收需要已部署服务和真实账户。
