# 安全政策 · Security Policy

## 报告安全漏洞

信屿（MailIsle）处理邮箱凭据、OAuth 令牌和个人往来邮件，我们将安全问题视为最高优先级。

如果你发现以下类型的安全漏洞，请**不要在公开 Issue 或 Pull Request 中直接披露细节**：

- 认证、会话、权限绕过或跨账号数据泄露
- 邮箱凭据、`credentials.key`、OAuth 令牌或草稿附件的泄露风险
- SSRF、邮件主机允许列表（`mailisle.allowed-mail-hosts` / `mailisle.allowed-jmap-hosts`）绕过或 TLS 校验绕过
- HTML 邮件正文渲染导致的 XSS、外链追踪泄露或附件解析风险
- SMTP 重复投递或发信幂等性缺陷

### 上报方式

请通过仓库页面（https://cnb.cool/answer/MailIsle）联系维护者，或提交仅维护者可见的私密安全报告，并在报告中尽量包含：

1. 受影响的模块与版本号 / 提交哈希（`MailisleServer`、`MailisleWeb` 或 `MailisleClient`）
2. 最小复现步骤或概念验证（PoC）
3. 影响范围与你建议的修复方向（如有）

### 请勿提交真实敏感信息

提交任何 Issue、日志或复现材料时，请务必剔除：

- 真实邮箱密码、授权码、OAuth `client-secret`、访问/刷新令牌
- `credentials.key`、`setup-token`、`application-local.properties`、`google-services.json`
- 包含真实个人隐私的邮件正文、附件或 `.mv.db` 数据库文件

## 自托管安全基线

部署生产实例时，请遵循以下最低要求：

- 始终在 HTTPS 反向代理后运行，并配置精确的 `mailisle.cors-origins`；避免反向代理日志记录 OAuth 回调查询串及 `Referer`。
- 将 `credentials.key`、数据库文件（如 `mailisle.mv.db`）和 `application-local.properties` 一并纳入加密备份，并保持最小文件权限（`0600`，容器 UID `10001`）。
- 仅在 `mailisle.allowed-mail-hosts` / `mailisle.allowed-jmap-hosts` 中加入受信任的邮件主机，保持 `mailisle.allow-private-mail-hosts=false` 与 `mailisle.allow-insecure-mail=false`。
- 公开仓库不托管任何实例密钥或生产配置；使用 OAuth 或移动后台推送时，请使用独立申请的应用凭据。
