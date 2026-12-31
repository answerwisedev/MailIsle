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
- **凭据加密与密钥轮换**：
  - 默认模式（`mailisle.key-provider=local-file`）在数据目录生成 `0600` 权限的 256 位随机密钥 `credentials.key`，并以版本化 **AES-256-GCM + AAD**（`v2:<kid>:...`）加密所有邮箱密码、OAuth 令牌和推送凭据；务必将 `credentials.key`、数据库文件与 `application-local.properties` 一并纳入加密备份。
  - **多密钥环与无停机轮换**（`mailisle.key-provider=env`）：支持通过环境变量 / Docker Secret 注入多把版本化密钥（`MAILISLE_MASTER_KEYS=k2:<base64_32B>,k1:<base64_32B>` 与 `MAILISLE_ACTIVE_KEY_ID=k2`），同时自动兼容解密历史 `credentials.key` 密文；可开启 `MAILISLE_AUTO_ROTATE_KEYS_ON_STARTUP=true` 或通过运维接口 `POST /api/v1/system/keys/rotate`（需 `MAILISLE_METRICS_TOKEN` 或本机回环）完成在线重加密后再下线旧密钥。
  - **外部 KMS 信封加密（HashiCorp Vault / OpenBao Transit）**：设置 `MAILISLE_KEY_PROVIDER=vault`（配合 `MAILISLE_VAULT_ADDR`、`MAILISLE_VAULT_TOKEN`、`MAILISLE_VAULT_TRANSIT_MOUNT`、`MAILISLE_VAULT_TRANSIT_KEY`），每次写入生成独立 256 位 DEK 并经由 Vault Transit KEK 封装（`v3:vault:...`），实现数据库与根密钥彻底物理分离。
- **AI / MCP 权限最小化**：为外部 AI Agent 创建 PAT 或完成 OAuth 2.1 授权时，默认不勾选 `send` 权限，并可按邮箱维度限制 `allowedAccountIds`（例如仅授权工作邮箱，完全隔离个人/财务邮箱）。
- 仅在 `mailisle.allowed-mail-hosts` / `mailisle.allowed-jmap-hosts` 中加入受信任的邮件主机，保持 `mailisle.allow-private-mail-hosts=false` 与 `mailisle.allow-insecure-mail=false`。
- 公开仓库不托管任何实例密钥或生产配置；使用 OAuth 或移动后台推送时，请使用独立申请的应用凭据。
