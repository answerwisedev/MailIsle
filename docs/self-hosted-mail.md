# 后续接入自建邮件服务器

MailIsle 是邮件客户端及应用网关。Stalwart / mailcow 才是收信、存储和对外投递的邮件服务器，两者可以分别部署。

## 现阶段

直接连接已有邮箱的 IMAP/SMTP。MailIsle 不需要 MX 记录、不监听 25 端口，也不会为你的域名建立邮箱。

## 已有自建服务器后的步骤

1. 先在邮件服务器建立域名、邮箱及发信别名，确认其对外收投、TLS 和备份正常。
2. 将 IMAP/SMTP 主机名加入后端配置中的 `mailisle.allowed-mail-hosts`。配置列表会替换默认列表，需要保留仍在使用的其他邮箱主机。
3. 在客户端选择“自建服务器”，填写 IMAP 993/TLS、SMTP 465/TLS 或 587/STARTTLS，以及该服务器的用户凭据。
4. 如果主机有意位于私有网络，在私有配置里启用 `mailisle.allow-private-mail-hosts=true`；主机仍然需要在允许列表中。
5. 在邮件服务器先授权别名，再把这些地址加入客户端“其他发信地址”。

整个过程沿用现有 `IMAP_SMTP` 适配器和 Flutter UI。当前默认使用同一个登录名和凭据登录收发端点；如果要使用另一家 SMTP 中继的独立凭据，需要先扩展每端点授权配置。

## Stalwart JMAP

基础 JMAP 已接入：会话发现、Mailbox/get、Email/query、Email/get、Email/set、Identity/get、EmailSubmission/set 及附件下载。

1. 将实际会话主机加入 `mailisle.allowed-jmap-hosts`，保留仍在使用的 `api.fastmail.com`；默认不连接内网、不允许 HTTP。
2. 连接邮箱时展开“手动配置与更多选项”，选择“JMAP / Stalwart”，填写邮箱、HTTPS 会话地址及该用户的凭据。Fastmail 预设自动填写 `https://api.fastmail.com/jmap/session`，使用具有读取和发送权限的 API 令牌。
3. 使用用户名 / 应用密码时选择密码方式；API 令牌使用 Bearer 方式。保存前验证会话、读写能力、发信身份及收件箱、草稿、已发送角色。

API 与下载地址必须和会话地址同源；拒绝跨来源地址及重定向，避免转发凭据。正文经相同 HTML 清理，附件检查远端归属并限制实际下载字节。发送只提交一次；网络结果不明时保留 UNKNOWN，不能自动重投。移入垃圾箱不调用 destroy。

当前只连接主邮件账户；尚未实现状态游标、事件推送及完整历史同步。已通过隔离 HTTP 服务测试，不宣称已验证真实 Fastmail / Stalwart 账号。

## 独立的托管管理能力

未来的 `MailboxProvisioner` 应管理域名验证、用户/别名创建、配额与停用。它使用专门的管理凭据，与 `MailGateway` 的普通邮箱凭据分开，管理凭据不下发客户端。

修改 MX 是迁移真实收信流量，应在服务运行、历史邮件迁移和收发验证完成后另行执行。创建本项目没有改动任何现有 DNS 或邮件服务。
