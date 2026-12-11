# 信屿 · MailIsle

可自托管的多邮箱聚合客户端与邮件应用网关：按联系人整理多个邮箱的往来邮件，跨手机与电脑同步草稿与阅读状态，现有邮箱继续负责邮件收投。

> **English Summary**: MailIsle is a self-hostable multi-mailbox email client and authenticated mail gateway (`MailisleServer` in Kotlin / Spring Boot, `MailisleWeb` in Nuxt 3 SSR, and `MailisleClient` in Flutter for mobile & desktop). It groups threads by contact, syncs drafts and attachments across devices, supports IMAP/SMTP, JMAP, and Gmail/Outlook OAuth with PKCE, and encrypts stored mailbox credentials with AES-GCM.

源码仓库 [GitHub / answerwisedev/MailIsle](https://github.com/answerwisedev/MailIsle) · [CNB / answer/MailIsle](https://cnb.cool/answer/MailIsle) · [自托管部署](docs/cnb-deployment.md) · [贡献指南](CONTRIBUTING.md) · [安全政策](SECURITY.md) · [Apache-2.0](LICENSE) · [第三方许可](third-party/README.md)

## 项目结构

```text
MailisleClient/  Flutter：Android / iOS / macOS / Windows / Linux / HarmonyOS（多端原生客户端）
MailisleServer/  Kotlin + Spring Boot：身份、邮箱配置、IMAP/SMTP/JMAP 接入、发信记录
MailisleWeb/     Nuxt 3 SSR：官网、隐私说明、SEO 与完整 Web 邮件客户端（`/app`）
deploy/          Docker Compose、环境变量模板与生产配置示例
docs/            架构、API、OAuth、移动推送、自托管与自建邮件服务器接入文档
scripts/         本地启动、构建与三端一键检查脚本
```

> **Web 端说明**：`MailisleWeb/` 采用 Nuxt 3 混合渲染架构：公开官网与隐私页使用 SSR，`/app` 为独立 CSR Web 邮件客户端（支持登录初始化、联系人对话、统一收件箱与文件夹、安全 HTML 阅读与附件预览、跨设备同步草稿、Gmail/Outlook OAuth 与 IMAP/SMTP/JMAP 邮箱管理）。

## 现在可以做什么

- 首次初始化、登录和退出；原生端会话令牌存入系统凭据存储，Web 使用浏览器存储。
- 添加、编辑、移除邮箱连接；配置多个发信身份。
- 各设备连接同一实例并登录相同管理账号后，可以读取已有邮箱。支持 IMAP IDLE 的邮箱会在前台收到增量更新，走受限代理的 Gmail 使用轻量轮询，定时同步负责补漏。
- 写信和聊天草稿会自动保存并同步正文和附件。看到「草稿已同步」后，可以在另一台设备的「同步草稿」继续编辑。断网时保留本机副本，两台设备分别修改时保留两版。
- 验证 IMAP/SMTP 连接，聚合统一收件箱，浏览实际服务器文件夹。
- 查看最近邮件、HTML 样式与嵌套表格 / 纯文本正文、CID 内嵌图片及附件；外部图片按需显示，显式同步已读/未读。
- 新建、回复、回复全部与转发邮件（支持纯文本与**富文本 HTML 排版**、**常用回复模板一键插入**、Web 端**剪贴板截图粘贴与拖拽附件**、抄送 Cc / 密送 Bcc、自动携带原非内联附件与按账户/身份配置的发件签名），聊天和邮件视图均可添加附件；每封最多 8 个文件，合计不超过 10 MB。
- 发信支持 **5 秒发送撤回（Undo Send）**、**定时发送队列（Schedule Send）** 与收件人历史联系人自动补全。
- 默认聊天视图：每个联系人邮箱只显示一条对话，跨本机账户汇总往来邮件，支持 **人际对话 / 系统通知 / 稍后处理（Snooze）/ 静音（Mute）** 智能分流管理；收到验证码邮件时提供一键复制验证码。
- 阅读器内置 **RFC 8058 一键退订**、**标准 RFC 5546 `.ics` 会议邀请卡片与一键 RSVP 日历回执**、**SPF / DKIM / DMARC 发件认证标识**，以及 **导出 `.eml` / 查看原始源码（Show Original）/ 邮件打印**。
- 内置 **效率工具套件**：跨邮箱**自定义彩色标签（Labels）**、**自动化过滤规则（Rules，支持按发件人/主题/正文自动打标签、已读、归档或移入垃圾箱）** 与 **常用回复模板（Templates）**。
- 聊天直接显示内嵌与附件图片，点击可缩放；PDF、UTF-8 / 带 BOM 的 UTF-16 文本附件在应用内预览，其他文件可保存，常见 Office 文件可交给系统应用打开。外部图片需点击加载。
- 支持星标收藏、一键归档（Archive）、标记垃圾邮件（Spam/Junk）、移动到任意服务器文件夹、**新建/删除自定义文件夹**、移入垃圾箱与垃圾箱二次确认永久删除。
- 邮件视图支持组合未读、收藏、含附件、自定义标签筛选、**按主题线索聚合（Thread View）** 与**本地全文搜索（`from:` / `to:` / `subject:` / `has:attachment` / `is:unread` / `is:starred`）**，支持多选批量操作；移动端支持右滑标已读/左滑归档手势；Web 与 Flutter 桌面端均支持键盘快捷键，Web 端支持浏览器新邮件桌面通知。
- 全端（Web + Flutter 移动端/桌面端）支持 **真·全页面深色模式（跟随系统 / 浅色 / 深色）** 与 **中文 / English** 界面切换，并配备 GitHub Actions 自动 CI 与多平台 Release 构建流水线。
- 聊天回复只发给当前联系人，不自动继承抄送 / 群体回复；邮件选项可切换发件邮箱，每个账户单独保留草稿和待确认请求。
- 聊天保留 HTML 链接的文字与目标地址，也能识别正文网址；链接可点击，正文仍可选择、复制。
- 添加邮箱默认只需地址和授权码，自动填写账户名、登录名和收发设置；自定义域名通过 MX 辅助识别，支持飞书和 Purelymail 的固定预设。连接验证成功并保存后，邮箱立即列出，邮件随后同步。
- 基础交互：多邮箱下拉切换、全部 / 未读筛选、搜索清空、按日期显示会话时间；桌面宽度 800 起使用双栏，手机单栏。
- 搜索一个或多个邮箱的收件箱和已发送邮件，支持主题、联系人、附件名和日期范围。点结果定位到对应邮件，对话可继续加载更早记录。
- 邮件视图支持组合未读、收藏以及文字筛选。文字可匹配主题、发件人、收件人和抄送，范围是当前已载入的邮件。
- 聊天回复折叠重复主题，以小勾标示已提交；⌘ / Ctrl + Enter 发送、Enter 换行，成功后恢复输入焦点。
- 同步收件箱和已发送，按 Message-ID 去重；每个对话单独保存输入草稿和待确认发送请求。
- Gmail / Outlook 浏览器 OAuth 授权、PKCE 回调、加密刷新令牌和自动刷新；需先配置自己的 OAuth 应用。
- JMAP 支持 Fastmail API 令牌及 Stalwart 等服务的 HTTPS 会话地址，包含读信、图片附件、已读、收藏、移入垃圾箱和发信。使用独立的主机允许列表；真实 Fastmail / Stalwart 账户尚未联调，不把隔离 HTTP 协议测试当作真实服务验证。
- 内置 QQ 个人邮箱与腾讯企业邮箱的独立服务器预设。
- “验证真实收发”：主动发送一封给自己的验证邮件，并通过 IMAP 读取唯一标识和正文。
- 保存发信请求标识。网络中断时保留“待确认”状态，通过原请求查询，禁止自动重复投递。
- 使用 SQLite 缓存最近邮件列表；断网时能看缓存列表，正文和附件仍需后端在线。

历史搜索覆盖收件箱与已发送。聊天内永久删除、邮箱服务器部署与域名管理尚未实现。常规同步读取各账户最近收件和发件。对话默认显示未读邮件，可以向上分页查看历史；邮件视图的快速筛选作用于已经加载的列表。首次启动需要创建管理账号。

后台新邮件通知可选，默认关闭。公开版可独立构建和自托管，开启方式见 [移动推送](docs/mobile-push.md)。

## 先接 QQ / 163 跑通收发

1. 在服务商网页版开启 IMAP/SMTP，并生成客户端授权码。
2. 客户端选择“连接邮箱”，选择 QQ 或 163，填写完整邮箱地址和授权码，保留“保存前检查收信和发信连接”。
3. 保存后打开右上角“邮箱设置”，在该邮箱菜单中选择“验证真实收发（发给自己）”。
4. 点击“发送给自己并验证”。只有 SMTP 接受且 IMAP 找到匹配唯一标识的正文后，才显示验证成功。
5. 返回对话列表，或“新建对话”填写联系人，在底部输入发送。发送按钮每次提交一封邮件，回车用于换行。

不要把授权码放进聊天或版本库。OAuth 应用配置与授权步骤见 [OAuth 接入](docs/oauth.md)。

## 本机启动

需要 Java 17+、Node 22+、Flutter 3.47.9。Gradle wrapper 已随项目提供，Flutter 版本记录在 `MailisleClient/.fvmrc`。

```sh
cd MailIsle
./scripts/server.sh
```

后端默认监听 `http://127.0.0.1:8086`，首次启动会创建：

```text
MailisleServer/data/setup-token       首次初始化口令
MailisleServer/data/credentials.key   邮箱凭据加密密钥，必须与数据库一起备份
MailisleServer/data/mailisle.mv.db    本地 H2 数据库
```

另一个终端启动 Nuxt 3 Web 前端（`MailisleWeb/`）：

```sh
cd MailIsle/MailisleWeb
cp .env.example .env
npm install --legacy-peer-deps
NUXT_TELEMETRY_DISABLED=1 npm run dev
```

`MailisleWeb` 默认运行在 `http://127.0.0.1:3000`，默认连接 `http://127.0.0.1:8086`。

启动 Flutter 多端客户端（`MailisleClient/`）：

```sh
cd MailIsle
./scripts/flutter.sh run -d macos --dart-define=MAILISLE_API_URL=http://127.0.0.1:8086
# 或 Flutter Web 邮件开发版（先生成 SQLite Web 资源）
./scripts/flutter.sh pub get
./scripts/flutter.sh pub run sqflite_common_ffi_web:setup
./scripts/flutter.sh run -d web-server --web-hostname=127.0.0.1 --web-port=7357 --dart-define=MAILISLE_API_URL=http://127.0.0.1:8086
```

客户端首次使用时，用 `setup-token` 文件中的口令创建 MailIsle 登录账户，再连接真实邮箱。该登录账户与真实邮箱的密码相互独立。

Web 默认使用网页同源的 API。原生端默认使用 `http://127.0.0.1:8086`，可以在登录页填写自建实例的地址，也可以通过 `--dart-define=MAILISLE_API_URL=...` 设置构建默认值。安卓模拟器访问宿主机时使用 `http://10.0.2.2:8086`。各实例的账号和数据独立。

如果系统没有 Flutter，`scripts/flutter.sh` 会读取被 Git 忽略的 `.local/flutter-sdk-path`，内容为 SDK 根目录。

## 配置与部署

### Docker Compose 快速体验

```sh
cp deploy/.env.example deploy/.env
cp deploy/application-local.properties.example deploy/application-local.properties
docker compose --env-file deploy/.env -f deploy/compose.yml -f deploy/compose.local.yml up -d
```

启动后访问 `http://127.0.0.1:3000`（Web）与 `http://127.0.0.1:8086`（API）。生产 HTTPS 双服务部署与源码构建镜像见 [自托管部署](docs/cnb-deployment.md)。

复制 `MailisleServer/config/application-local.properties.example` 为同目录的 `application-local.properties`，在私有配置文件中覆盖参数。默认使用独立的本地 H2，不连接其他项目的生产数据库。可改用一个新建的专属 MySQL 数据库。

邮件主机必须加入 `mailisle.allowed-mail-hosts` 精确允许列表。生产环境通过 HTTPS 反向代理访问 API，配置明确的 `mailisle.cors-origins`。Docker 构建入口是 `MailisleServer/Dockerfile`；挂载 `/app/data` 与 `/app/config`，后端本身不需要开放 SMTP 25 端口。

邮箱授权码、OAuth 访问令牌和刷新令牌由后端以 AES-GCM 加密存储；客户端不缓存邮箱密码。通过浏览器授权的账户会自动刷新令牌；手动粘贴的访问令牌仍需要自行更新。本机和服务端数据库以明文保存草稿和附件，邮件头及后端正文缓存也应按个人数据保护设备和备份。

“已提交”表示 SMTP 服务器接受邮件，不保证进入收件箱。额外保存已发送副本默认关闭；仅在服务商不自动归档时开启，避免重复。

## 检查

```sh
./scripts/check.sh
```

后端协议测试使用本机临时 GreenMail，不接入或发送至真实邮箱。桌面、移动窄屏的 Flutter 流程测试使用隔离测试数据。平台构建检查见 [验证记录](docs/verification.md)。

## 后续自建邮箱

Stalwart / mailcow 可以作为标准 IMAP/SMTP 账户接入，无需重写客户端。详细边界与配置见 [自建邮件服务器接入](docs/self-hosted-mail.md)。

更多资料：[架构](docs/architecture.md) · [API](docs/api.md) · [参考与复用](docs/references.md)
