# API v1

前缀 `/api/v1`。JSON 响应结构为 `{ "code": 0, "data": ..., "msg": "" }`，失败同时使用对应 HTTP 状态码和非零 `code`。受保护接口使用 `Authorization: Bearer <token>`。

| 方法 / 路径 | 作用 | 公开 |
| --- | --- | --- |
| GET `/health` | 进程健康与版本 | 是 |
| GET `/system/status` | 是否完成首次初始化 | 是 |
| POST `/auth/setup` | 用 setupToken 创建首个管理账户 | 是 |
| POST `/auth/login` | 登录并建立会话 | 是 |
| GET `/auth/me` | 当前用户 | 否 |
| POST `/auth/logout` | 撤销当前会话 | 否 |
| GET `/system/capabilities` | 实际实现能力 | 否 |
| GET `/providers` | 邮箱端点预设及授权提示 | 否 |
| POST `/providers/discover` | 根据邮箱地址及域名 MX 辅助识别服务商 | 否 |
| GET / POST `/accounts` | 读取 / 添加邮箱账户 | 否 |
| PUT / DELETE `/accounts/{id}` | 修改 / 移除连接 | 否 |
| POST `/accounts/{id}/check` | 检查所选协议的认证和收发能力，不发信 | 否 |
| GET `/accounts/{id}/folders` | 邮件服务器文件夹 | 否 |
| POST / DELETE `/accounts/{id}/folders` | 新建 / 删除自定义服务器文件夹（禁止删除系统文件夹） | 否 |
| GET `/messages` | 统一或单账户最近邮件（支持 `?cached=true` 优先读服务端缓存并后台增量同步） | 否 |
| GET `/messages/search` | 本地缓存全文搜索（支持 `from:` / `to:` / `subject:` / `has:attachment` / `is:unread` / `is:starred`，扫描最近 5000 封） | 否 |
| GET `/messages/{id}` | 邮件正文、收件人、附件列表、退订/会议邀请/认证元数据（支持 `?cached=true` 命中缓存直出） | 否 |
| GET `/messages/{id}/raw` | 下载 RFC 822 原始 MIME `.eml` 源码（`?inline=true` 用于阅读器源码查看，最大 32 MiB） | 否 |
| PATCH `/messages/{id}/seen` | 设置已读状态 | 否 |
| POST `/messages/{id}/trash` | 移入原邮箱垃圾箱 | 否 |
| POST `/messages/{id}/archive` | 归档到原邮箱归档文件夹 | 否 |
| POST `/messages/{id}/spam` | 标记为垃圾邮件并移入垃圾邮件文件夹 | 否 |
| POST `/messages/{id}/move` | 移动到同一邮箱的指定文件夹 | 否 |
| POST `/messages/{id}/unsubscribe` | 执行 RFC 8058 一键退订或返回安全退订目标 | 否 |
| POST `/messages/{id}/rsvp` | 向会议组织者发送标准 RFC 5546 `METHOD:REPLY` `.ics` 日历回执（`ACCEPTED`/`TENTATIVE`/`DECLINED`） | 否 |
| PUT `/messages/{id}/labels` | 覆盖设置该邮件关联的自定义标签列表 | 否 |
| POST `/messages/batch` | 批量执行已读/未读/归档/垃圾邮件/垃圾箱/移动文件夹（最多 50 封） | 否 |
| DELETE `/messages/{id}` | 永久删除原邮箱垃圾箱中的一封邮件（IMAP 需 UIDPLUS） | 否 |
| GET `/messages/{id}/attachments/{part}` | 下载附件，最多 10 MiB | 否 |
| GET / POST / PUT / DELETE `/labels` | 管理跨邮箱彩色标签（含 `GET /labels/assignments` 与 `GET /labels/{id}/messages`） | 否 |
| GET / POST / PUT / DELETE `/rules` | 管理自动过滤规则，`POST /rules/run` 对最近入站邮件批量执行规则 | 否 |
| GET / POST / PUT / DELETE `/templates` | 管理常用回复模板 | 否 |
| GET `/contacts` | 历史联系人自动补全（按交互频次与人际优先排序） | 否 |
| GET `/contacts/history` | 按联系人邮箱查询跨邮箱收发往来历史（含同主题标注 `sameSubject`） | 否 |
| GET `/media/proxy` | 受鉴权且带 SSRF 防护的邮件外链图片代理（最多 10 MiB，屏蔽私网/回环并伪装常规浏览器头） | 否 |
| GET / PUT `/push/settings` | 读取 / 更新通知预览策略（默认显示发件人与主题），返回已启用原生推送平台、已注册设备与 Webhook 列表 | 否 |
| POST / PUT / DELETE `/push/webhooks` | 管理通用后台推送通道（Bark / ntfy / HTTPS Webhook，内置私网 SSRF 拦截），`POST /push/webhooks/{id}/test` 一键测试 | 否 |
| PATCH `/conversations/{id}/snooze` | 设定或取消对话的稍后处理时间（Snooze） | 否 |
| PATCH `/conversations/{id}/mute` | 静音或取消静音对话发件人 | 否 |
| POST `/conversations/history` | 分批搜索所选邮箱的历史邮件 | 否 |
| POST `/send` | 提交一次发送请求（支持 `bodyText` + 可选安全 `bodyHtml`） | 否 |
| GET `/send/{requestId}` | 查询已持久化的提交状态 | 否 |
| GET / POST / DELETE `/scheduled-sends` | 查询、创建（JSON/multipart）或取消尚未发出的定时邮件 | 否 |

## 邮箱配置识别

`POST /providers/discover` 输入 `{ "email": "me@example.com" }`，不传密码或授权码。返回 `{ "provider": <邮箱预设或 null>, "source": "DOMAIN" | "MX" | "MANUAL" }`。QQ / Foxmail、163、Gmail、Outlook 常见域名及 Fastmail 使用现有固定预设；自定义域名仅在 MX 明确匹配腾讯企业邮箱、Google Workspace、Microsoft 365 时返回对应预设。

未识别、混合服务商、DNS 超时均回退手动配置。只查询域名的 DNS MX，不下载远程自动配置，不把 MX 主机直接作为收发或凭据目标。保存时仍按既有 TLS、服务器允许列表及登录检查执行。

## 邮箱账户输入

```json
{
  "name": "个人邮箱",
  "email": "me@example.com",
  "providerId": "custom",
  "protocol": "IMAP_SMTP",
  "imap": {"host": "mail.example.com", "port": 993, "security": "TLS"},
  "smtp": {"host": "mail.example.com", "port": 587, "security": "STARTTLS"},
  "username": "me@example.com",
  "authType": "PASSWORD",
  "secret": "YOUR_APP_PASSWORD",
  "identities": [{"email": "hello@example.com", "name": "我的名字", "signature": ""}],
  "signature": "Best regards,\nMe",
  "verifyConnection": true,
  "saveSentCopy": false
}
```

返回值不包含 `secret`，只含 `hasSecret`。`signature`（最多 2000 字符）保存账户级发件签名，同时同步到主发件身份；`GET /accounts/{id}/folders` 的每项文件夹增加可选 `role`（如 `inbox` / `archive` / `junk` / `trash` / `sent` / `drafts`）。更新账户时，连接与授权方式不变才可省略 `secret`。浏览器 OAuth 接入使用下方授权流程接口，刷新令牌仅留在后端。直接以 `OAUTH2` 添加并手动粘贴访问令牌的账户仍不会自动刷新。

## 列表和正文

`GET /messages?accountId=...&folder=INBOX&limit=50`；不传 accountId 时仅聚合各账户 INBOX。limit 为 1–100。结果为 `{ messages: [], failures: [{ accountId, accountName, message }] }`。客户端必须显示 failures，不能把部分失败误报为“没有邮件”。

邮件 id 是不透明标识，客户端不解析、不用 Message-ID 替代。UIDVALIDITY 变化返回 409，邮件消失返回 404。查看正文不自动修改远端已读标记，显式使用 `PATCH /messages/{id}/seen` 和 `{ "seen": true }`。

`POST /messages/{id}/trash`、`POST /messages/{id}/archive`、`POST /messages/{id}/spam` 与 `POST /messages/{id}/move`（请求体 `{ "folder": "<目标文件夹路径>" }`）按原邮箱能力执行安全移动（IMAP 优先使用 `MOVE`，否则使用 `UIDPLUS` 复制校验后定向 `UID EXPUNGE`，绝不退化为整箱 `EXPUNGE`；JMAP 更新 `mailboxIds`），成功返回 `true`。目标文件夹无法唯一识别或服务器缺少安全移动能力时返回 `422`。

`POST /messages/batch` 接受 `{ "ids": [...], "action": "MARK_READ" | "MARK_UNREAD" | "ARCHIVE" | "SPAM" | "TRASH" | "MOVE", "folder": "..." }`（单批 1–50 封，`MOVE` 时 `folder` 必填），返回 `{ "succeeded": [...], "failed": [{ "id", "message" }] }`，显式报告部分失败。

`DELETE /messages/{id}` 只接受原邮箱垃圾箱中的邮件，否则返回 409；服务器不支持 UIDPLUS 或 `\Deleted` 时返回 422，不退化为整箱 EXPUNGE。按已校验的 UID 定向删除，结果不明时返回错误并保留本地记录。

## 发信

`POST /send` 继续接受原有 JSON 请求。发送附件时使用 `multipart/form-data`，`message` 为相同结构的 `application/json` 部分，每个文件使用一个名为 `attachments` 的部分。每封最多 8 个附件，合计 10 MiB。重复提交同一请求标识时，邮件内容、附件顺序、文件名和字节都必须相同。相同请求返回已保存的发送状态，附件不一致返回 `409`。

成功提交的附件副本保存在后端缓存中，归档前后均可下载。若 `AttachmentView.downloadMessageId` 存在，将它用作附件下载路径的 `{id}`，否则使用 `detail.summary.id`。移除邮箱会清理所属缓存和附件副本。

```json
{
  "requestId": "4dfe7afc-807e-4379-aad4-b32beff0beb9",
  "accountId": "ACCOUNT_UUID",
  "from": "me@example.com",
  "to": ["recipient@example.com"],
  "cc": [],
  "bcc": [],
  "subject": "主题",
  "bodyText": "正文",
  "bodyHtml": "<p>可选安全 HTML 正文（自动消毒，与纯文本共同封装 multipart/alternative）</p>"
}
```

返回 `{ requestId, status, messageId, sentCopySaved }`。SENT 使用 200，其他状态使用 202。重复的相同请求返回原状态，不重新提交；同 ID 不同内容返回 409。HTTP 超时不意味着邮件未发出，应保留 requestId 查询，禁止自动换 ID 重试。

`POST /scheduled-sends`（支持 JSON 与与 `/send` 相同的 multipart 附件字段）接受 `{ message: SendInput, sendAt: <Unix ms> }`，持久化待发送记录并由后端定时任务原子认领后通过同一 `SendService` 投递；`DELETE /scheduled-sends/{id}` 仅在状态仍为 `SCHEDULED` 时允许取消，已进入 `SENDING` / `SENT` 返回 `409`。

## 同步草稿

- `GET /drafts` 返回当前登录用户的 `{ drafts: [...] }`。可传 `slot` 只查看一个编辑位置的版本。
- `GET /drafts/{id}` 返回 `{ summary, content, files }`。按 `GET /drafts/{id}/files/{fileId}?revision=...` 下载该版本的附件。版本变化时，旧的附件下载请求返回 404。
- `PUT /drafts/{id}` 保存草稿。客户端生成 UUID 草稿 ID 和本次写入的 UUID `revision`，更新时传 `expectedRevision`。附件变化时使用与发信相同的 multipart 字段，并在 `fileIds` 中按上传顺序列出文件 ID。只修改文字时可传 `reuseFiles: true` 和原文件 ID。版本冲突返回 409，客户端另存为新草稿。
- `DELETE /drafts/{id}?revision=...` 删除指定版本的正文和附件。已变更或正在等待发信结果的草稿返回 409。

从同步草稿发送时，`POST /send` 增加 `draftId`，并用该草稿的 `revision` 作为 `requestId`。后端确认版本后只提交一次。发送成功会移除该版草稿，结果待确认时其他设备仍可查看并查询原请求。

## 聊天对话

- `GET /conversations`：联系人列表，`participants` 只有当前邮箱；`accountId/accountName/accountEmail` 为默认发件账户，`accountIds` 为所有来源账户，`legacyConversationIds` 为按账户分组的旧草稿引用；`category` 返回智能分流结果（`PEOPLE` 人际对话 / `NOTIFICATIONS` 系统通知，凡有主动发信往来一律归为 `PEOPLE`），并附带 `snoozedUntil` 与 `muted` 偏好状态。仍包括最后主题、时间、未读数；联系人级 `blindCopy` 固定 false。
- `PATCH /conversations/{id}/snooze`（`{ "until": <Unix ms | null> }`）与 `PATCH /conversations/{id}/mute`（`{ "muted": true | false }`）：设置或取消对话稍后处理提醒与发件人静音。
- `GET /messages/{id}` 同时解析并返回可选 `unsubscribe`（`List-Unsubscribe` / `List-Unsubscribe-Post`）、`calendarInvite`（`.ics` / `text/calendar` 会议卡片元数据）与 `authStatus`（`Authentication-Results` 的 `spf`/`dkim`/`dmarc` 状态）。`POST /messages/{id}/unsubscribe` 对公网 HTTPS 且支持 RFC 8058 的发件方执行服务端一键退订（内置内网/私网 SSRF 拦截），否则返回退订目标供客户端打开。
- `POST /messages/{id}/rsvp` 接受 `{ "status": "ACCEPTED" | "TENTATIVE" | "DECLINED", "requestId": "<UUID>", "comment": "..." }`，自动解析原邀请的 `UID` 与组织者地址，构造标准 RFC 5546 `METHOD:REPLY` 的 `text/calendar; charset=UTF-8; method=REPLY` 附件，通过 `SendService` 幂等发回组织者。
- `GET /messages/{id}/raw` 读取邮件服务器上的原始 RFC 822 字节流（最大 32 MiB），默认返回 `Content-Disposition: attachment` 下载 `.eml`，传 `?inline=true` 返回 `text/plain; charset=UTF-8` 供客户端“查看原始源码”。
- `/labels`、`/rules`、`/templates` 均按当前登录 owner 隔离存储：跨邮箱标签支持按标签检索与邮件多标签绑定；自动化规则支持匹配发件人/主题/正文并执行 `ADD_LABEL` / `MARK_READ` / `ARCHIVE` / `TRASH`，且仅在命中且未处理时执行；模板支持主题与纯文本/HTML 复用。
- `GET /contacts?q=...&limit=20`：从当前 owner 的邮件联系人索引中检索并补全历史收件人（`limit` 为 1–50），返回 `{ email, name, lastAt, messageCount, category }`，人际联系人与高频往来优先。
- `GET /conversations/changes?after=<revision>`：长轮询。缓存邮件或邮箱配置在 `after` 之后变化时返回，否则约 25 秒后返回，结果为 `{ revision, live }`。不传 `after` 时立即返回当前 revision。`live=true` 表示该 owner 的全部邮箱都在通过 IMAP IDLE 推送新邮件。revision 只用于比较是否变化，服务重启后会换成新的值。
- `POST /conversations/sync`：读取各账户 INBOX 和已发送最近各 100 封，返回 `{ failures, warnings }`。同步互斥，重复进行中的调用返回 409。
- `GET /conversations/{id}`：最近 100 条消息，按时间升序，包含 `summary`、`outgoing`、`blindCopy` 和可选的已缓存 `detail`。
- `GET /conversations/{id}/messages/{messageId}` 默认读取正文并标记已读。传 `markSeen=false` 时只读取正文，优先返回可用的正文缓存。路径中的 `messageId` 是本地缓存 ID。
- `PATCH /conversations/{id}/messages/{messageId}/seen` 将邮件标为已读。服务商确认后更新缓存和未读数，成功返回 true。
- `PATCH /conversations/{id}/messages/{messageId}/starred`：`{ "starred": true | false }`，成功后返回更新的 `MessageSummary`。收藏使用邮箱的 IMAP `\Flagged`，不会改变已读状态。
- `POST /conversations/{id}/messages/{messageId}/trash`：移入该消息所属邮箱的垃圾箱，成功返回 true。仅作用于该账户副本；联系人、管理身份和持久定位符均校验。此接口不永久删除；永久删除见 `DELETE /messages/{id}`。远端操作失败或结果不明时不把本地记录隐藏。
- `POST /conversations/{id}/messages/{messageId}/archive`、`POST /conversations/{id}/messages/{messageId}/spam`、`POST /conversations/{id}/messages/{messageId}/move`（请求体 `{ "folder": "<目标文件夹路径>" }`）：在对话上下文中对指定消息执行归档、标记垃圾邮件或移动文件夹，成功返回 `true` 并从活跃对话缓存移除该消息。


对话 ID 为 `SHA-256("contact|" + email.trim().lowercase())`，同一管理身份内跨本机账户聚合，相同联系人只有一条。入站按发件人归并，出站按实际收件人分别投影；主题、抄送和密送变化不拆联系人，聊天只向当前联系人单独发送。消息仍保留真实账户和密送元数据，正文接口检查联系人归属和管理身份。SMTP 成功后先保存正文，之后出现的已发送副本更新定位符并去重。服务商改写 Message-ID 时，仅凭已持久化的同身份、同邮箱发送记录认可 `clientRequestId` 的关联；`summary.messageId` 始终保留当前实际邮件头中的值，回复使用它，不能直接把 SMTP 返回的原始 ID 当作投递后的 ID。

`POST /conversations/history` 的请求指定 `accountId`。填入 `keyword` 搜索主题和联系人，或另设 `attachmentName: true` 按附件名搜索。加载对话历史时改传 `contact` 邮箱地址。可用 `since`（含）和 `before`（不含）限制日期，两者均为 Unix 毫秒。首次查询省略 `cursor` 或传空对象；后续沿用本邮箱、本条件返回的 `cursor`。返回 `messages`、`cursor`、`more`、`warnings`。某批无匹配时仍可能有后续页。客户端逐个查询所选邮箱并合并结果。历史搜索读取收件箱和已发送的元数据，打开结果时才读取正文和更新已读状态。

列表索引最多读取最近 5000 条缓存。常规同步读取近期邮件，正文按打开的消息读取。`POST /send` 也接受 `inReplyTo` 与最多 30 个有效 Message-ID 的 `references`，用标准邮件头保留外部邮箱客户端的回复关系。

## 浏览器 OAuth

- `GET /oauth/providers`：仅返回服务商 ID、名称和 `configured`，不返回 OAuth client secret。
- `POST /oauth/flows`：`{ provider: "google" | "microsoft", email, name?, accountId? }`，返回 `{ id, authorizationUrl, expiresAt }`；必须先有 MailIsle 会话。
- `GET /oauth/flows/{id}`：仅发起者可读，返回 `{ id, status, accountId, message }`；状态为 PENDING、PROCESSING、SUCCEEDED、FAILED、CANCELLED、EXPIRED。
- `DELETE /oauth/flows/{id}`：取消尚未消费的授权。已处理中的回调不能再次消费。
- `GET /oauth/callback/{provider}?state=...&code=...`：服务商回调，无需 Bearer，但须通过 state、有效期与一次性原子消费验证。错误回调可传 `error`，原始错误与 code 不写入页面或日志。

PKCE verifier、OAuth access/refresh token 都不会传回 Flutter。浏览器完成后，客户端通过原有 Bearer 会话轮询。配置步骤与官方文档见 [OAuth 接入](oauth.md)。

## 原文正文格式

MessageDetail 新增 `contentVersion`（当前 2）。旧缓存缺失时按 0 处理，首次读取旧入站正文会从 IMAP 重新解析并缓存；离线时保留可读旧缓存，不伪造新版本。已发送但尚未归档的本地正文直接复用。

`bodyHtml` 保留安全的行内 CSS 与嵌套表格，样式表按选择器、行内及 important 优先级转换，边距和填充简写参与长属性优先级计算。过滤脚本、事件、外部 CSS 与 CSS URL。附件元数据新增可选 `contentId` 和 `inline`，用于 CID 图片匹配。客户端通过已有鉴权附件接口读取二进制，不在 HTML 中嵌入会话令牌；外部图片由用户显式允许后加载。

`MessageSummary` 增加可选的 `starred`、`inTrash`，缺省 false，旧缓存兼容。垃圾箱记录保留在本机缓存以便更新状态，但不进入联系人列表 / 聊天；用户在原邮箱恢复后重新同步可再次显示。尚未归档的 `local:` 发送记录返回 409，客户端说明等待归档。垃圾箱不能唯一识别、服务商没有安全移动能力或不支持永久星标时返回 422，不降低为永久删除。

## JMAP 与跨设备

`AccountInput.protocol` 支持 `IMAP_SMTP` / `JMAP`。JMAP 使用 `jmapUrl`，IMAP/SMTP 字段可省略；`authType=PASSWORD` 使用 Basic 用户凭据，`OAUTH2` 使用手动提供的 Bearer API 令牌。只有 IMAP/SMTP 的 Google / Microsoft 浏览器流程管理刷新令牌；JMAP API 令牌过期或撤销后需更新。

```json
{
  "name": "个人邮箱",
  "email": "person@example.test",
  "providerId": "jmap",
  "protocol": "JMAP",
  "jmapUrl": "https://mail.example.test/.well-known/jmap",
  "username": "person@example.test",
  "authType": "PASSWORD",
  "secret": "client-app-password",
  "verifyConnection": true
}
```

主机必须在 `mailisle.allowed-jmap-hosts` 中；服务发现的 API / 附件 URL 限定同源，TLS 和大小限制与普通邮箱一致。修改协议、地址、登录名或授权方式必须重填凭据。邮箱列表仅返回连接元数据，不返回凭据。

每次 `/auth/login` 建立独立会话。相同 owner 的各设备读取同一 `/accounts`、`/conversations` 和发送状态；`/auth/logout` 仅撤销当前令牌。`POST /conversations/sync` 发现已有任务时返回 `syncing=true`，不重复启动；此时可继续读共享缓存，等待下次刷新。当前是最近邮件的同步，不是完整历史；前台客户端通过 `/conversations/changes` 得到新邮件推送，移动端后台推送尚未实现。
