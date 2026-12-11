# Gmail / Outlook OAuth 接入

MailIsle 管理账户与邮箱授权是两套身份。先登录 MailIsle，再通过官方浏览器页面授权连接邮箱。这里实现的是授权码 + PKCE；令牌交换和刷新在后端完成，客户端只轮询授权结果。

## 配置应用

将 `MailisleServer/config/application-local.properties.example` 复制为同目录的 `application-local.properties`。真实文件已被 Git 忽略。每个服务商配置 `client-id`、`client-secret` 和 `redirect-uri` 后重启后端；未配置时客户端明确显示不可授权。

### Google

1. 在自己的 Google Cloud 项目配置 OAuth 同意页面，添加用于个人测试的邮箱。
2. 创建 Web application 类型的 OAuth 客户端，将后端回调完整加入允许的 redirect URI，例如 `http://127.0.0.1:8086/api/v1/oauth/callback/google`。
3. 在私有配置中填写 `mailisle.oauth.google.client-id`、`mailisle.oauth.google.client-secret`、`mailisle.oauth.google.redirect-uri`。

Google Auth Platform 的受众为 External / Testing 时，须显式添加测试用户；本项目请求完整邮件范围，因此测试授权及刷新令牌通常在 7 天后失效。完成个人验证后，如需长期使用，应评估切换为 In production；个人使用且用户少于 100 人可适用免验证情形，但仍可能看到未验证应用提示。这不等于通过 Google 的公开应用审核。不要仅为消除提示申请不需要的权限。[Google 受众与测试限制](https://support.google.com/cloud/answer/15549945?hl=en)、[个人使用免验证情形](https://support.google.com/cloud/answer/13464323?hl=en)。

IMAP/SMTP 使用 `https://mail.google.com/` 范围，请求离线访问并重新确认同意。个人测试、公开发布、受限范围审核与刷新令牌有效期受 Google 项目状态和策略限制，不能把测试应用当作已完成公开审核。[Google Web Server OAuth](https://developers.google.com/identity/protocols/oauth2/web-server)、[Gmail XOAUTH2 范围说明](https://developers.google.com/workspace/gmail/imap/xoauth2-protocol)。

### Microsoft

1. 在 Microsoft Entra 注册应用，按自己的邮箱类型选择组织账户或同时允许个人 Microsoft 账户。
2. 添加 Web 回调，例如 `http://localhost:8086/api/v1/oauth/callback/microsoft`，创建客户端 secret，并在其到期前更新。
3. 授予委派的 IMAP/SMTP 权限，在私有配置中填写 `mailisle.oauth.microsoft.client-id`、`mailisle.oauth.microsoft.client-secret`、`mailisle.oauth.microsoft.redirect-uri`。

请求 `offline_access`、`https://outlook.office.com/IMAP.AccessAsUser.All`、`https://outlook.office.com/SMTP.Send`；没有请求应用级邮箱权限。租户策略仍可能禁用 SMTP AUTH，成功同意 OAuth 不等于 SMTP 可用。[Microsoft 官方 IMAP/SMTP OAuth 说明](https://learn.microsoft.com/en-us/exchange/client-developer/legacy-protocols/how-to-authenticate-an-imap-pop-smtp-application-by-using-oauth)。

当前后端使用 `common` 授权端点。若同时支持 Outlook.com 与 Microsoft 365，应用账户类型应选择“任何组织目录中的账户和个人 Microsoft 账户”。控制台可在 Microsoft Graph 的“委托的权限”中声明 `IMAP.AccessAsUser.All`、`SMTP.Send` 和 `offline_access`；不要用 Graph 的 `Mail.Read` / `Mail.Send` 替代协议权限，也不要误选 Exchange 的应用级 `IMAP.AccessAsApp` / `SMTP.SendAsApp`。实际授权请求仍使用上述完整 Outlook 资源 URL，避免取得错误受众的令牌。[微软委派权限参考](https://learn.microsoft.com/en-us/graph/permissions-reference#imapaccessasuserall)。记录客户端 secret 的到期日期，提前续期，避免已经连接的邮箱突然无法刷新令牌。

生产回调应使用实际后端的 HTTPS 地址。回调由用户浏览器打开，必须能够访问该地址；手机上的 localhost 指向手机自己。回调域名与前端域名可以不同，地址必须与服务商登记及后端配置完全一致。

所有 Flutter 平台共用后端的 Web application OAuth 客户端；client secret 只装在后端，不随 Android、iOS、桌面或 Web 客户端分发。部署前还需从后端所在网络检查授权服务器、IMAP 和 SMTP 的可达性；浏览器能够打开同意页面并不能证明后端能够交换令牌或连接邮箱。

## 客户端操作

“连接邮箱” → “Gmail / Outlook：浏览器安全授权”，选择服务商和邮箱。浏览器授权完成后回到客户端，无需复制令牌。后端会验证所填写邮箱的 IMAP 和 SMTP 连接，成功才保存账户和加密刷新令牌。

重新授权已有账户时，从该账户的编辑窗口进入；邮箱地址与服务商必须与原账户一致。取消、拒绝、超时或网络错误会显示流程状态；不会直接把回调中的邮箱参数或未验证的 JWT 当作邮箱身份。

## 状态与保密

- 授权流程限时 10 分钟，随机 state 只保存摘要，PKCE verifier 加密存储；回调原子消费一次。
- 回调不依赖浏览器里的 MailIsle 登录令牌；只有发起流程的管理身份能轮询结果。浏览器地址中没有 MailIsle 会话令牌。
- 令牌不进入客户端响应、回调页面或日志。刷新提前 60 秒触发，同一账户串行刷新，并保存服务商轮换的刷新令牌。
- 邮箱凭据与数据库备份必须同时保留 `credentials.key`。移除账户会删除关联的 OAuth grant 和服务端邮件缓存。

OAuth 自动检查使用隔离的令牌交换替身，验证 state、PKCE、回调重放、加密和并发刷新。实例启用 OAuth 后，还需用该实例自己的应用验证授权流程。

## 受限代理

需要代理 Google 令牌交换时，设置 `mailisle.oauth.google-token-proxy=http://proxy.example.com:3128`。Gmail 的 IMAP/SMTP 可通过 `mailisle.gmail-mail-proxy` 单独配置，范围仅包括 `imap.gmail.com:993` 和 `smtp.gmail.com:465` 的隐式 TLS。

代理应限制来源及 CONNECT 目标并保持端到端 TLS 验证。代理 URL 不带凭据、路径或查询串。反向代理应避免记录 OAuth 回调查询串及 Referer。

## 仅部署者本人使用 Gmail

新建 Google OAuth 项目时，若只有创建者自己的 Google 账号需要连接，可以使用 [Personal mode](https://support.google.com/cloud/answer/15544987)。该模式只授权创建者账号，选择后无法将同一项目转换为供其他用户使用的 External 应用。团队测试和官方托管应分别使用自己的应用和回调。

## 官方托管的 Gmail API 切换

当前 Gmail 接入使用 IMAP/SMTP。官方托管将以 `gmail.modify` 为目标，先在单独的测试 OAuth 项目验证账户身份、收件和已发送、正文及附件、发送和回复、已读、收藏、搜索与移入垃圾箱。Gmail API 模式将由用户重新授权；需要保留现有信屿账户身份，并处理旧 IMAP 邮件定位与历史缓存。Gmail 永久删除由 Gmail 网页端完成。

`gmail.modify` 仍是 Google 受限权限。验证首页、隐私政策和回调域名后，再按实际数据处理情况提交审核。迁移期间继续保留现有入口，单独验证新入口与授权后再扩大邀请范围。 [Gmail 权限说明](https://developers.google.com/workspace/gmail/api/auth/scopes) · [应用审核](https://support.google.com/cloud/answer/13463073)
