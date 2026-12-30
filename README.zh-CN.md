<div align="center">

<img src="docs/assets/logo.png" alt="MailIsle Logo" width="84" height="84" />

# 信屿 · MailIsle

**开源、可自托管的多邮箱聚合客户端与邮件应用网关。**

统一管理 **IMAP、SMTP、JMAP、Gmail 与 Outlook** 邮箱 —— 覆盖 **iOS、Android、macOS、Windows、Linux、HarmonyOS 与 Web**。

[![License](https://img.shields.io/badge/License-Apache--2.0-1f6f5f?style=flat-square)](LICENSE)
[![Official Cloud](https://img.shields.io/badge/在线试用-mailisle.com%2Fapp-1f6f5f?style=flat-square)](https://mailisle.com/app)
[![App Store](https://img.shields.io/badge/App%20Store-iOS%20%26%20macOS-0D96F6?style=flat-square&logo=apple&logoColor=white)](https://apps.apple.com/app/id6846308443)
[![Google Play](https://img.shields.io/badge/Google%20Play-Android-01875F?style=flat-square&logo=googleplay&logoColor=white)](https://play.google.com/store/apps/details?id=ac.answer.mailisle)
[![GitHub Release](https://img.shields.io/github/v/release/answerwisedev/MailIsle?style=flat-square&label=下载成品包&color=02569B)](https://github.com/answerwisedev/MailIsle/releases/latest)
[![Flutter](https://img.shields.io/badge/客户端-Flutter-02569B?style=flat-square&logo=flutter&logoColor=white)](MailisleClient)
[![Kotlin](https://img.shields.io/badge/服务端-Kotlin%20%2B%20Spring%20Boot-7F52FF?style=flat-square&logo=kotlin&logoColor=white)](MailisleServer)
[![Nuxt 3](https://img.shields.io/badge/Web-Nuxt%203-00DC82?style=flat-square&logo=nuxtdotjs&logoColor=white)](MailisleWeb)

[English](README.md) · **简体中文**

[App Store (iOS / macOS)](https://apps.apple.com/app/id6846308443) · [Google Play (Android)](https://play.google.com/store/apps/details?id=ac.answer.mailisle) · [在线试用 Web 端](https://mailisle.com/app) · [GitHub 下载安装包](https://github.com/answerwisedev/MailIsle/releases/latest) · [核心特性](#-核心特性) · [快速开始](#-快速开始) · [架构概览](#-架构概览) · [文档索引](#-文档索引)

<br />

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/desktop-dark.jpg" />
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/desktop-light.jpg" />
  <img alt="信屿桌面端统一收件箱" src="docs/assets/desktop-light.jpg" width="92%" />
</picture>

</div>

---

## ✨ 核心特性

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>📬 多邮箱统一收件箱</h3>
      接入 <b>IMAP/SMTP</b>、<b>JMAP</b>、<b>Gmail</b> 与 <b>Outlook</b>（OAuth2 + PKCE），支持 MX 自动识别，一键按<i>人际</i>、<i>通知</i>、<i>未读</i>、<i>收藏</i>、<i>附件</i>、<i>置顶</i>、<i>稍后提醒</i>精准筛选。
    </td>
    <td width="50%" valign="top">
      <h3>🌐 原位翻译与按需 AI 助手</h3>
      在原邮件 HTML 中<b>原位翻译</b>，完整保留样式、按钮与内联图片；按需生成 <b>AI 邮件摘要</b>与<b>多语气智能回复草稿</b>。信屿不保存这些内容；自托管服务端需先配置翻译服务（DeepL、LibreTranslate 或 OpenAI 兼容接口）才会提供翻译，所译文字只发送给你配置的服务。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🤖 内置远程 MCP Server（外部 AI 接入）</h3>
      支持 <b>ChatGPT、Claude、Gemini / Antigravity、Cursor、VS Code、Windsurf、Codex、n8n、Dify</b> 等任意标准 MCP Agent，通过 <code>/api/v1/mcp</code> 与分级权限令牌（<code>read</code> / <code>triage</code> / <code>draft</code> / 可选 <code>send</code>）安全读取、搜索、整理或起草多邮箱邮件；绝不暴露底层邮箱密码，永久禁止彻底删除。
    </td>
    <td width="50%" valign="top">
      <h3>⚡ 首次即秒开 &amp; 0ms 秒删</h3>
      服务端在 IMAP IDLE / JMAP 同步后后台静默预热新邮件正文，配合客户端 0ms 乐观删除/归档（含防回弹与失败回滚）、并发/悬停/邻近预取以及全套键盘快捷键（<code>J</code>/<code>K</code>/<code>E</code>/<code>S</code>/<code>P</code>/<code>B</code>/<code>T</code>/<code>?</code>），体验接近本地离线软件。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🖥️ 原生桌面托盘 &amp; 自动检测更新</h3>
      macOS 原生纯白单色顶栏图标与未读数显示、Windows / Linux 原生系统托盘与关窗最小化到托盘、可拖拽三栏布局、列表密度切换及启动静默检查更新。
    </td>
    <td width="50%" valign="top">
      <h3>🔄 跨设备无缝同步</h3>
      支持 Google / Apple / 账号登录，同一账号即同步所有已连接邮箱、草稿与附件、已读状态、置顶、稍后提醒、彩色标签、过滤规则与常用模板。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🛡️ 拥抱标准邮件协议</h3>
      SPF/DKIM/DMARC 认证标识、RFC 8058 一键退订、RFC 5546 <code>.ics</code> 日历邀请 RSVP、5 秒发送撤回、定时发送与防重复投递保护。
    </td>
    <td width="50%" valign="top">
      <h3>☁️ 官方云与自托管自由切换</h3>
      可直接注册使用 <a href="https://mailisle.com">mailisle.com</a> 官方云服务，也可 1 分钟 Docker 自托管并在登录页随时切换服务器地址。
    </td>
  </tr>
</table>

<div align="center">
  <table>
    <tr>
      <td align="center"><img src="docs/assets/mobile-light.jpg" alt="移动端浅色模式" width="230" /><br /><sub><b>移动端 · 浅色</b></sub></td>
      <td align="center"><img src="docs/assets/mobile-dark.jpg" alt="移动端深色模式" width="230" /><br /><sub><b>移动端 · 深色</b></sub></td>
    </tr>
  </table>
</div>

---

## 📱 平台与协议支持

| 平台 | 技术栈 | 亮点 |
| :--- | :--- | :--- |
| **iOS & macOS** | Flutter | 已上架 [App Store](https://apps.apple.com/app/id6846308443) 与 Homebrew Cask — APNs 后台推送、macOS 原生顶栏单色图标与未读角标、静默更新检测、深浅主题自适应 |
| **Android** | Flutter | 已上架 [Google Play](https://play.google.com/store/apps/details?id=ac.answer.mailisle) 与 [GitHub Release APK](https://github.com/answerwisedev/MailIsle/releases/latest) — FCM 推送支持、左滑归档 + 3 秒撤销、Material 3 响应式布局 |
| **Windows & Linux** | Flutter | [GitHub Releases](https://github.com/answerwisedev/MailIsle/releases/latest) — Windows `.exe` 安装向导与便携 `.zip`、Linux `.tar.gz`、原生系统托盘与关窗隐藏到托盘、静默更新检测 |
| **HarmonyOS** | Flutter | 原生 HMS Push Kit 推送接入与多端共享 UI |
| **Web (`/app`)** | Nuxt 3 | SSR 官网与合规页 + 中英双语全功能网页邮箱（支持 Google/Apple 登录、内置 AI / MCP 令牌管理、0ms 乐观操作与悬停预取） |

| 协议 / 服务商 | 支持情况 |
| :--- | :--- |
| **IMAP / SMTP** | 支持所有标准邮箱（iCloud、QQ、163、腾讯企业邮、飞书、Purelymail、Stalwart、mailcow 等）及 **IMAP IDLE** 实时监听 |
| **Gmail & Outlook** | 浏览器 **OAuth2 + PKCE** 授权，AES-GCM 加密存储并自动刷新令牌 |
| **JMAP** | 支持 Fastmail API 令牌与标准 HTTPS JMAP 会话 |

---

## 🏗 架构概览

> 信屿是**邮件应用网关与客户端**，而非 SMTP/MX 邮件服务器；邮件收投仍由你的既有邮箱服务商或自建邮箱负责。

```mermaid
flowchart LR
    subgraph Clients["多端客户端"]
        M["Flutter 移动端<br/>iOS · Android · HarmonyOS"]
        D["Flutter 桌面端<br/>macOS · Windows · Linux"]
        W["Nuxt 3 Web<br/>SSR 官网 + /app 网页端"]
    end

    subgraph Server["MailisleServer (Kotlin + Spring Boot)"]
        API["REST API 与实时变更流"]
        ENC["AES-GCM 加密凭据库"]
        SYNC["IMAP IDLE · 同步 · 搜索 · 推送"]
        AI["按需翻译与 AI 代理网关"]
    end

    subgraph Providers["你的邮箱服务商"]
        P1["IMAP / SMTP"]
        P2["Gmail / Outlook OAuth2"]
        P3["JMAP"]
    end

    M & D & W --> API
    API --> ENC & SYNC & AI
    SYNC --> P1 & P2 & P3
```

---

## 🚀 快速开始

### 方式一 · Docker Compose 一键自托管（推荐）

```sh
git clone https://github.com/answerwisedev/MailIsle.git
cd MailIsle
cp deploy/.env.example deploy/.env
cp deploy/application-local.properties.example deploy/application-local.properties
docker compose --env-file deploy/.env -f deploy/compose.yml -f deploy/compose.local.yml up -d
```

- **Web 端**：`http://127.0.0.1:3000`
- **后端 API**：`http://127.0.0.1:8086`

<details>
<summary><b>生产 HTTPS 反向代理（Caddy）与可选 Google / Apple 登录配置</b></summary>

<br />

```caddy
mail.example.com {
  reverse_proxy 127.0.0.1:3000
}
api.mail.example.com {
  reverse_proxy 127.0.0.1:8086
}
```

如需在自托管实例开启 **Google 登录** 与 **Apple 登录**，参考 [`deploy/application-local.properties.example`](deploy/application-local.properties.example) 配置 `MAILISLE_AUTH_SOCIAL_GOOGLE_*` 与 `MAILISLE_AUTH_SOCIAL_APPLE_*` 环境变量即可。

</details>

> 生产 HTTPS 反向代理、MySQL 接入与镜像构建见 **[docs/cnb-deployment.md](docs/cnb-deployment.md)**。

### 方式二 · 直接使用官方云服务

直接前往 **[App Store（iOS / macOS）](https://apps.apple.com/app/id6846308443)** 或 **[Google Play（Android）](https://play.google.com/store/apps/details?id=ac.answer.mailisle)** 安装，或在 macOS 使用 Homebrew 一行安装：

```sh
brew install --cask answerwisedev/tap/mailisle
```

也可在 **[GitHub Releases](https://github.com/answerwisedev/MailIsle/releases/latest)** 下载 Android / Windows / Linux 安装包，或访问 **[mailisle.com/app](https://mailisle.com/app)**（默认连接 `https://api.mailisle.com`），零广告、零追踪，支持在「设置 → 删除账号」随时永久注销。

---

## 🤖 MCP 服务与 AI Agent 接入

信屿内置标准 **Streamable HTTP MCP Server**（同时在 [`mcp/`](mcp/) 提供可独立运行的 stdio / Docker 桥接版），提供 **18 个带完整安全注解的工具**（`read` / `triage` / `draft` / 默认关闭的 `send`），具备脱敏审计日志且协议层永不支持永久删除。

- **OAuth 2.1 端点（Claude / ChatGPT 远程连接器）**：`https://api.mailisle.com/api/v1/mcp/oauth`（支持 DCR + PKCE S256 与 `https://mailisle.com/oauth/mcp` 授权同意页）
- **PAT / Streamable HTTP 端点（Cursor / VS Code / Antigravity / n8n）**：`https://api.mailisle.com/api/v1/mcp`
- **Official MCP Registry**：`io.github.answerwisedev/mailisle`

### 在 Glama 在线浏览与测试

[![MailIsle MCP Server on Glama](https://glama.ai/mcp/servers/answerwisedev/MailIsle/badges/score.svg)](https://glama.ai/mcp/servers/answerwisedev/MailIsle)
[![MailIsle Remote MCP Connector on Glama](https://glama.ai/mcp/connectors/com.mailisle.api/mail-isle/badges/score.svg)](https://glama.ai/mcp/connectors/com.mailisle.api/mail-isle)

在安装前可直接访问 **[Glama MCP Server 页面](https://glama.ai/mcp/servers/answerwisedev/MailIsle)** 或 **[Glama 远程连接器页面](https://glama.ai/mcp/connectors/com.mailisle.api/mail-isle)**：
- 浏览全部 18 个工具的定义、安全注解与质量评分
- 使用 [Glama MCP Inspector](https://glama.ai/mcp/inspector) 在线测试连接

---

## 🛠 开发者指南

<details>
<summary><b>本机开发环境启动（后端 · Web · Flutter）</b></summary>

<br />

**环境要求**：Java 17+（内置 Gradle Wrapper）、Node.js 22+、Flutter（版本见 `MailisleClient/.fvmrc`）。

```sh
# 1. 启动后端（http://127.0.0.1:8086）
./scripts/server.sh

# 2. 启动 Nuxt 3 Web 端（http://127.0.0.1:3000）
cd MailisleWeb && cp .env.example .env && npm install --legacy-peer-deps
NUXT_TELEMETRY_DISABLED=1 npm run dev

# 3. 启动 Flutter 客户端（以 macOS 为例）
./scripts/flutter.sh run -d macos --dart-define=MAILISLE_API_URL=http://127.0.0.1:8086
```

**仓库目录：**

```text
MailisleClient/   Flutter 多端原生客户端
MailisleServer/   Kotlin + Spring Boot 邮件应用网关
MailisleWeb/      Nuxt 3 SSR 官网 + /app Web 邮箱
deploy/           Docker Compose 与生产配置模板
docs/             架构、API、OAuth2、推送与自托管文档
scripts/          本地启动与三端一键校验脚本
```

</details>

<details>
<summary><b>桌面端与 Web 快捷键速查</b></summary>

<br />

| 快捷键 | 功能 | 快捷键 | 功能 |
| :---: | :--- | :---: | :--- |
| `J` / `↓` | 下一封邮件 | `K` / `↑` | 上一封邮件 |
| `E` | 归档 | `⌫` | 移入垃圾箱 |
| `S` | 标星 / 取消 | `U` | 切换已读 / 未读 |
| `P` | 置顶 / 取消 | `B` | 稍后提醒 |
| `R` / `A` / `F` | 回复 / 全部回复 / 转发 | `T` | 原位翻译 |
| `C` | 写新邮件 | `/` | 聚焦搜索 |
| `Shift + R` | 立即同步 | `?` | 查看全部快捷键 |

</details>

<details>
<summary><b>安全模型与测试校验</b></summary>

<br />

- **AES-GCM 加密**：邮箱授权码与 OAuth 令牌在服务端使用 `MailisleServer/data/credentials.key` 加密落盘，绝不返回客户端或写入日志；**请务必与数据库一并备份密钥**。
- **主机允许列表**：外连邮箱主机受 `mailisle.allowed-mail-hosts` 严格控制，无需开放 25 端口。
- **非幂等发信保护**：请求级唯一标识防止网络超时下的静默重复发送。
- **三端一键验证**（协议集成测试使用本机隔离 GreenMail，不触碰真实个人账号）：

```sh
./scripts/check.sh
```

</details>

---

## 📚 文档索引

| 文档 | 说明 |
| :--- | :--- |
| [系统架构](docs/architecture.md) | 模块边界、同步机制与存储设计 |
| [REST API 文档](docs/api.md) | 服务端完整接口规范 |
| [自托管与部署指南](docs/cnb-deployment.md) | Docker、HTTPS 代理与 MySQL 配置 |
| [OAuth2 接入指南](docs/oauth.md) | Gmail 与 Outlook PKCE 授权配置 |
| [移动推送配置](docs/mobile-push.md) | APNs、FCM 与 HMS 推送接入 |
| [自建邮件服务器接入](docs/self-hosted-mail.md) | 接入 Stalwart、mailcow 与自建域名邮 |

---

## 🤝 参与贡献与开源协议

欢迎在 [GitHub Issues](https://github.com/answerwisedev/MailIsle/issues) 提交反馈、PR 或功能建议，也可发邮件至 [support@mailisle.com](mailto:support@mailisle.com)。详见 [CONTRIBUTING.md](CONTRIBUTING.md) 与 [SECURITY.md](SECURITY.md)。

本项目基于 **[Apache-2.0 协议](LICENSE)** 开源 · [第三方许可说明](third-party/README.md)。
