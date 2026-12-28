# API v1

前缀 `/api/v1`。JSON 响应结构为 `{ "code": 0, "data": ..., "msg": "" }`，失败同时使用对应 HTTP 状态码和非零 `code`。受保护接口使用 `Authorization: Bearer <token>`。

| 方法 / 路径 | 作用 | 公开 |
| --- | --- | --- |
| GET `/health` | 进程健康与版本 | 是 |
| GET `/system/status` | 是否完成首次初始化 | 是 |
| POST `/auth/setup` | 用 setupToken 创建首个管理账户 | 是 |
| POST `/auth/login` | 登录并建立会话 | 是 |
| POST `/auth/register` | 注册账户，需开启 `mailisle.allow-registration` | 是 |
| POST `/auth/recover` | 用一次性恢复码重设密码并登录 | 是 |
| GET `/auth/me` | 当前用户，含 `hasPassword`、`hasRecoveryCode`、`identityProviders` | 否 |
| POST `/auth/password` | 修改或首次设置密码，并撤销其他会话 | 否 |
| POST `/auth/recovery-code` | 生成新的恢复码，旧码立即失效 | 否 |
| POST `/auth/reauth/social` | 用已绑定的 Apple / Google 重新验证当前会话 | 否 |
| POST `/auth/account/delete` | 永久注销账户 | 否 |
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
| GET `/messages/search` | 本地缓存全文搜索（支持 `from:` / `to:` / `subject:` / `has:attachment` / `is:unread` / `is:starred`，支持按文件夹角色筛选，覆盖当前用户全部可见缓存） | 否 |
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
| POST `/messages/batch` | 批量执行已读/未读/归档/垃圾邮件/垃圾箱/移动文件夹/永久删除（最多 50 封） | 否 |
| GET `/accounts/{id}/trash/preview` | 读取整个远端垃圾箱，返回可删除数、受保护数和确认值 | 否 |
| POST `/accounts/{id}/trash/empty` | 二次确认后按预览范围永久删除 | 否 |
| GET / PUT `/storage/cache` | 查询索引进度与缓存用量，设置收信正文保留策略 | 否 |
| POST `/storage/cache/clear` | 确认清理本用户可重新下载的收信正文 | 否 |
| DELETE `/messages/{id}` | 永久删除原邮箱垃圾箱中的一封邮件（IMAP 需 UIDPLUS） | 否 |
| GET `/messages/{id}/attachments/{part}` | 下载附件，最多 10 MiB | 否 |
| GET / POST / PUT / DELETE `/labels` | 管理跨邮箱彩色标签（含 `GET /labels/assignments` 与 `GET /labels/{id}/messages`） | 否 |
| GET / POST / PUT / DELETE `/rules` | 管理自动过滤规则，`POST /rules/run` 手动检查收件箱最近 200 封，默认也对新来信自动执行 | 否 |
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

## 账户安全

修改密码、生成恢复码和注销账户都要再次确认身份，只有 Bearer 令牌不够。可以提交当前密码，也可以先完成一次第三方重新验证：

1. `POST /auth/reauth/social`，输入 `{ "provider": "apple" | "google" }`，返回 `{ flowId, authorizeUrl, expiresAt }`。
2. 在浏览器打开 `authorizeUrl`，再轮询 `GET /auth/social/flows/{flowId}`。`COMPLETED` 表示当前会话已验证，不返回新令牌。
3. 验证在 10 分钟内有效，只对发起它的会话生效。修改密码后立即失效。

通过 Apple / Google 创建的账户没有可用密码（`hasPassword=false`），必须走第三方验证。选错第三方账号会失败，不会新建账户。

- `/auth/password`：`{ currentPassword?, newPassword }`。
- `/auth/recovery-code`：`{ password? }`，返回 `{ recoveryCode }`。明文只返回这一次，服务端仅保存哈希。
- `/auth/recover`：`{ username, recoveryCode, newPassword }`。成功后恢复码作废，全部旧会话被撤销。
- `/auth/account/delete`：`{ password? }`。

确认密码错误返回 403，会话仍然有效；401 只表示登录失败或会话过期。

`/translate` 和 `/ai/*` 按用户限流，超出返回 429。命中缓存的翻译和摘要不计次数。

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

邮件列表的 `summary.id` 是服务商位置的不透明标识，IMAP 移动后需重新读取。对话消息的 `id` 是稳定缓存 ID。请勿互换两者或用 Message-ID 代替。摘要的 `folderRoles` 映射文件夹路径或 JMAP mailbox ID 到角色，旧缓存可能为空。会话的 `unreadCount` 仅统计可见收件箱来信，`unreadByAccount` 按账户 ID 分列计数。归档单封邮件保留服务商未读标记，归档会话则从默认角标中排除整个会话。UIDVALIDITY 变化返回 409，邮件消失返回 404。查看正文不自动修改远端已读标记，显式使用 `PATCH /messages/{id}/seen` 和 `{ "seen": true }`。

`POST /messages/{id}/trash`、`POST /messages/{id}/archive`、`POST /messages/{id}/spam` 与 `POST /messages/{id}/move`（请求体 `{ "folder": "<目标文件夹路径>" }`）按原邮箱能力执行安全移动（IMAP 优先使用 `MOVE`，否则使用 `UIDPLUS` 复制校验后定向 `UID EXPUNGE`，绝不退化为整箱 `EXPUNGE`；JMAP 更新 `mailboxIds`），成功返回 `true`。目标文件夹无法唯一识别或服务器缺少安全移动能力时返回 `422`。

`POST /messages/batch` 接受 `{ "ids": [...], "action": "MARK_READ" | "MARK_UNREAD" | "ARCHIVE" | "SPAM" | "TRASH" | "MOVE", "folder": "..." }`。每批 1–50 封，`MOVE` 要求目标文件夹。响应为 `{ succeeded, failed: [{ id, message }], undoToken, undoCount }`。仅更新成功项。`undoCount` 是可撤销的成功项数量。

邮件与对话消息的 `archive`、`trash`、`spam`、`move` 均可加 `?receipt=true` 获取 `{ ok, summary, undoToken }`，省略参数保持旧响应。位置未确认时 `undoToken` 为空。客户端只在有令牌时展示 5 秒撤销按钮。`POST /messages/undo/{token}` 无请求体，按原账户和原文件夹恢复，返回逐项成功和失败列表。令牌仅限当前用户领取一次，过期、已用或全部失效返回 409。位置变化会拒绝相应条目。请求超时后刷新核对，不要自动重试。永久删除不可撤销。

`POST /messages/batch` 的 `PERMANENT_DELETE` 需要用户单独确认。所有位置必须唯一、有效并通过原邮箱垃圾箱校验，任意一封预检失败则整批拒绝。写入期间若发生并发变化，按 `succeeded` 和 `failed` 展示实际结果，无撤销令牌。

清空时先 `GET /accounts/{id}/trash/preview`，显示账户、`count` 和 `protectedCount`，提示包含未加载的远端邮件且无法撤销。确认后 `POST /accounts/{id}/trash/empty` 并提交 `{"confirmation":"预览返回值"}`。账户版本、可删除集合或受保护数量变化返回 409，需重新预览。成功响应中的 `deleted` 表示远端已确认的删除数，`failed` 包含未确认或未执行的邮件，`protectedCount` 表示同时属于其他文件夹的 JMAP 邮件数。超时后刷新核对。

`GET /messages/search?q=...` 允许最长 500 字，按时间倒序默认返回 50 条，最多 100 条。输入 `in:archive`、`in:inbox`、`in:sent`、`in:trash`、`in:junk` 或 `in:anywhere` 选择范围。默认隐藏垃圾箱和垃圾邮件。以空白分隔多个条件，需全部满足。检查摘要、地址、附件名与已缓存的正文，不下载历史正文。

`GET /storage/cache` 返回 `messages`、`indexed`、`bodyBytes`、`reclaimableBytes`、`policy`、`removed`。字节数按有效缓存行的详情 JSON 统计，磁盘数据库还包括索引、附件等。`PUT /storage/cache` 提交 `{"retentionDays":30,"maxMiB":512}`，天数范围 0–3650，容量范围 0–1048576 MiB，两项各自为 0 时禁用。容量只计算可清理部分。`POST /storage/cache/clear` 要求 `{"confirm":true}`，返回清理后的统计和本次清理的正文数。清理不会删除远端邮件。

`DELETE /messages/{id}` 只接受原邮箱垃圾箱中的邮件，否则返回 409。Flutter 和 Web 在永久删除前均要求二次确认。IMAP 要求 UIDPLUS 和 `\Deleted`，只定向清除已校验的 UID。JMAP 要求邮件仅属于垃圾箱，并用 `ifInState` 防止并发变更。结果不明时保留本地记录，客户端应刷新核对，禁止自动重试。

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
- `/labels`、`/rules`、`/templates` 均按当前登录 owner 隔离存储：跨邮箱标签支持按标签检索与邮件多标签绑定；规则按 `matchFrom`、`matchSubject`、`matchBody`、`matchHasAttachment` 组合匹配，至少设置一个条件。可组合 `actionLabelId` 和 `actionMarkRead`，移动目标 `actionArchive`、`actionTrash`、`actionSpam`、`actionMoveFolder` 最多选一项。旧版 `actionType` / `actionValue` 输入仍可用。`POST /rules/run?dryRun=true` 可预览，响应含 `evaluated`、`matched`、`applied`、`errors`；模板支持主题与纯文本/HTML 复用。
- `GET /contacts?q=...&limit=20`：从当前 owner 的邮件联系人索引中检索并补全历史收件人（`limit` 为 1–50），返回 `{ email, name, lastAt, messageCount, category }`，人际联系人与高频往来优先。
- `GET /conversations/changes?after=<revision>&delta=true` 长轮询约 25 秒，返回 `revision`、`live`、`fastPolling`。首次不传 `after` 可获取当前版本。全部邮箱均有 IMAP IDLE 或 JMAP SSE 连接时 `live=true`。增量响应的 `updated` 是需覆盖的会话摘要，`removed` 是需移除的会话 ID。若版本变化且 `reset=true` 或缺少两个数组，重新读取列表。客户端完成合并后再使用新版本。
- `POST /conversations/sync` 从保存的进度同步，首次及降级时核对 INBOX 和已发送最近各 100 封。`?background=true` 复用已有任务，通过 `GET /conversations/sync` 查看 `syncing`、`revision`、`failures` 和 `warnings`。
- `PATCH /conversations/{id}/archive` 接受 `{ "archived": true }` 或 `{ "archived": false }`，成功返回 `true`。会话列表返回 `archived`。此操作只修改当前用户的联系人偏好。归档后新收到的收件箱邮件自动恢复该会话。
- `GET /conversations/{id}`：最近 100 条消息，按时间升序，包含 `summary`、`outgoing`、`blindCopy` 和可选的已缓存 `detail`。
- `GET /conversations/{id}/messages/{messageId}` 默认读取正文并标记已读。传 `markSeen=false` 时只读取正文，优先返回可用的正文缓存。路径中的 `messageId` 是本地缓存 ID。
- `PATCH /conversations/{id}/messages/{messageId}/seen` 将邮件标为已读。服务商确认后更新缓存和未读数，成功返回 true。
- `PATCH /conversations/{id}/messages/{messageId}/starred`：`{ "starred": true | false }`，成功后返回更新的 `MessageSummary`。收藏使用邮箱的 IMAP `\Flagged`，不会改变已读状态。
- `POST /conversations/{id}/messages/{messageId}/trash`：移入该消息所属邮箱的垃圾箱，成功返回 true。仅作用于该账户副本；联系人、管理身份和持久定位符均校验。此接口不永久删除；永久删除见 `DELETE /messages/{id}`。远端操作失败或结果不明时不把本地记录隐藏。
- `POST /conversations/{id}/messages/{messageId}/archive`、`POST /conversations/{id}/messages/{messageId}/spam`、`POST /conversations/{id}/messages/{messageId}/move`（请求体 `{ "folder": "<目标文件夹路径>" }`）：在对话上下文中对指定消息执行归档、标记垃圾邮件或移动文件夹，成功默认返回 `true`。归档接口可加 `?includeSummary=true` 获取更新后的摘要。归档和普通文件夹移动保留联系人历史和缓存搜索结果。垃圾箱和垃圾邮件从这两个视图隐藏，恢复到普通文件夹后重新显示。


对话 ID 为 `SHA-256("contact|" + email.trim().lowercase())`，同一管理身份内跨本机账户聚合，相同联系人只有一条。入站按发件人归并，出站按实际收件人分别投影；主题、抄送和密送变化不拆联系人，聊天只向当前联系人单独发送。消息仍保留真实账户和密送元数据，正文接口检查联系人归属和管理身份。SMTP 成功后先保存正文，之后出现的已发送副本更新定位符并去重。服务商改写 Message-ID 时，仅凭已持久化的同身份、同邮箱发送记录认可 `clientRequestId` 的关联；`summary.messageId` 始终保留当前实际邮件头中的值，回复使用它，不能直接把 SMTP 返回的原始 ID 当作投递后的 ID。

`POST /conversations/history` 的请求指定 `accountId`。填入 `keyword` 搜索主题和联系人，或另设 `attachmentName: true` 按附件名搜索。加载对话历史时改传 `contact` 邮箱地址。可用 `since`（含）和 `before`（不含）限制日期，两者均为 Unix 毫秒。首次查询省略 `cursor` 或传空对象；后续沿用本邮箱、本条件返回的 `cursor`。返回 `messages`、`cursor`、`more`、`warnings`。某批无匹配时仍可能有后续页。客户端逐个查询所选邮箱并合并结果。历史搜索读取收件箱和已发送的元数据，打开结果时才读取正文和更新已读状态。

会话列表按联系人索引聚合，单个联系人历史通过该索引分页，缓存邮件搜索分批扫描已同步的邮件，包括归档邮件。常规同步读取近期邮件，正文按打开的消息读取。`POST /send` 也接受 `inReplyTo` 与最多 30 个有效 Message-ID 的 `references`，用标准邮件头保留外部邮箱客户端的回复关系。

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

每次 `/auth/login` 建立独立会话。相同 owner 的各设备读取同一 `/accounts`、`/conversations` 和发送状态；`/auth/logout` 仅撤销当前令牌。`POST /conversations/sync` 发现已有任务时返回 `syncing=true`，不重复启动；此时可继续读共享缓存，等待下次刷新。首次同步只读取近期窗口。前台通过 `/conversations/changes` 获取变更，移动后台推送与 Webhook 按配置和注册状态投递。
