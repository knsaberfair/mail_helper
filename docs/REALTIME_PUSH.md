# Gmail / Outlook 实时推送配置

## 当前覆盖范围

- Gmail、Outlook：服务端 OAuth2 + IMAP IDLE + HarmonyOS Push Kit。
- QQ、163、自定义 IMAP：继续使用客户端前台同步和 WorkScheduler 兜底轮询。
- 已通过旧客户端 OAuth 添加的 Gmail/Outlook 账户不会自动上传 Refresh Token；部署服务端后需要删除并重新添加一次。

## 1. AppGallery Connect

1. 在 AppGallery Connect 创建与包名 `com.mailhelper.app` 一致的 HarmonyOS 应用。
2. 开通 Push Kit，并按控制台要求完成签名证书/SHA-256 配置。
3. 下载官方 `agconnect-services.json`，保存到
   `entry/src/main/resources/rawfile/agconnect-services.json`。
4. Push 服务端凭证写入 `server/.env`：`HUAWEI_PUSH_CLIENT_ID`、
   `HUAWEI_PUSH_CLIENT_SECRET`、`HUAWEI_PUSH_PROJECT_ID`。

真实 AGC 文件已加入 `.gitignore`。模拟器通常不能取得有效 Push Token，最终验收必须使用支持 Push Kit 的
HarmonyOS NEXT 真机。

## 2. 服务端

按 [server/README.md](../server/README.md) 配置 HTTPS、MySQL、OAuth 和 Push Kit 凭证，启动后确认：

```text
GET https://你的域名/health/ready -> {"status":"ready"}
```

## 3. 鸿蒙客户端

复制配置模板：

```bash
cp entry/src/main/ets/config/backend-config.example.json \
  entry/src/main/ets/config/backend-config.json
```

将 `baseUrl` 改为服务端 HTTPS 地址。此文件不含 Secret，但作为环境配置已加入 `.gitignore`。

应用启动时会获取 Push Token 并注册设备；服务端返回的安装 Bearer Token 使用 HUKS 加密保存在本机。
Gmail/Outlook 新登录改为服务端 OAuth，HAP 内不再保存 Refresh Token 或 Client Secret。

## 4. 通知行为

- 单封通知默认显示发件人和主题。
- 同一账户 5 秒内多封新邮件合并显示，不同账户分别通知。
- 点击通知后，应用按 `accountId + UID` 增量同步并打开对应邮件；若尚未取到，则停留在对应账户收件箱。
- App 关闭时由 Push Kit 显示远程通知，不依赖应用进程存活。

## 5. 验收顺序

1. 真机卸载旧包并安装已签名 HAP，启动后允许系统通知。
2. 重新添加 Gmail 或 Outlook 账户。
3. 确认服务端 `mail_accounts.listener_status` 进入 `idle`。
4. 从其他邮箱发送测试邮件，同时保持被测 App 完全关闭。
5. 验证通知在数秒内出现，显示发件人和主题。
6. 点击通知，验证 App 拉起并打开对应邮件。
7. 连续发送多封邮件，验证 5 秒账户内聚合。

