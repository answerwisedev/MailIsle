<div align="center">

# 信屿 · MailIsle

**开源、可自托管的多邮箱聚合客户端与邮件应用网关，跨端同步、隐私优先。**

[![License](https://img.shields.io/badge/License-Apache--2.0-1f6f5f.svg)](LICENSE)
[![Website](https://img.shields.io/badge/官方云服务-mailisle.com-1f6f5f.svg)](https://mailisle.com)
[![Client](https://img.shields.io/badge/客户端-Flutter%20(iOS%20%7C%20Android%20%7C%20macOS%20%7C%20Windows%20%7C%20Linux%20%7C%20HarmonyOS)-02569B.svg)](MailisleClient)
[![Server](https://img.shields.io/badge/服务端-Kotlin%20%2B%20Spring%20Boot-7F52FF.svg)](MailisleServer)
[![Web](https://img.shields.io/badge/Web-Nuxt%203%20SSR-00DC82.svg)](MailisleWeb)

[English](README.md) · **简体中文**

[官方网站](https://mailisle.com) · [GitHub](https://github.com/answerwisedev/MailIsle) · [CNB 镜像](https://cnb.cool/answer/MailIsle) · [自托管部署](docs/cnb-deployment.md) · [系统架构](docs/architecture.md) · [API 文档](docs/api.md)

</div>

---

## 简介

**信屿（MailIsle）** 是一套跨平台多邮箱聚合客户端与应用网关，覆盖 **iOS、Android、macOS、Windows、Linux、HarmonyOS 与 Web**。它通过 `MailisleServer` 统一管理你的多个 **IMAP/SMTP、JMAP、Gmail 与 Outlook** 邮箱，跨设备同步已连接邮箱、草稿、附件、标签、置顶与阅读状态。

你可以直接使用官方云服务（[`mailisle.com`](https://mailisle.com)，开放注册并支持应用内永久注销账号），也可以用 Docker 几分钟部署自己的私有实例，在登录页随时一键切换服务器地址。

> 信屿是**经过身份认证的邮件客户端与应用网关**，并非 SMTP/MX 邮件服务器；邮件收投仍由你的既有邮箱服务商或自建邮箱（Gmail、iCloud、Outlook、Fastmail、QQ、163、Stalwart、mailcow、企业邮箱等）负责。

---

## 核心特性

### 多邮箱统一收件箱与智能分流
- **全协议接入**：支持 Gmail / Outlook（OAuth2 + PKCE）、iCloud、Fastmail、Purelymail、飞书、QQ、163、腾讯企业邮及任意标准 **IMAP/SMTP**、**JMAP** 邮箱，内置 MX 辅助自动识别。
- **智能聚焦筛选**：一键按 **人际 / 通知 / 未读 / 收藏 / 含附件 / 置顶 / 稍后提醒** 及自定义**彩色标签**筛选邮件。
- **置顶与稍后提醒（Pin & Snooze）**：将重要邮件置顶至列表顶部，或设定稍后提醒时间自动回流收件箱。
- **往来历史与线索模式**：默认经典统一收件箱，同时支持按主题线索聚合（Thread View）以及查看某个发件人跨邮箱的完整**往来历史**。
- **效率套件**：跨邮箱自定义彩色标签（Labels）、自动化过滤规则（Rules）、常用回复模板（Templates）、自定义服务器文件夹管理与**一键全部已读**。

### 邮件原位翻译与按需 AI 助手
- **HTML 原位翻译**：在原邮件 DOM 文本节点上直接翻译，完整保留原有排版样式、按钮链接与 `cid:` 内联图片，并支持「查看原文 / 查看译文」一键切换。
- **AI 邮件摘要**：按需提炼长邮件核心摘要、要点列表与待办事项。
- **AI 智能拟稿**：支持按场景语气（礼貌确认、简洁回复、正式商务、婉拒、跟进）或自定义指令生成回复草稿。
- **隐私优先**：翻译与 AI 仅在用户主动触发时调用，邮件正文不留存、不用于模型训练。

### 桌面端旗舰效率与移动端手势
- **全套键盘快捷键**：对标 Gmail / Superhuman 效率键位（`↑/↓`/`J`/`K` 切换、`E` 归档、`⌫` 删除、`S` 星标、`U` 已读未读、`P` 置顶、`B` 稍后提醒、`R`/`A`/`F` 回复/全部回复/转发、`T` 翻译、`C` 写信、`/` 搜索、`Shift+R` 刷新、`?` 快捷键面板）。
- **桌面原生交互**：行悬停快捷操作、完整右键菜单、可拖拽且持久记忆的三栏宽度、1–2 行正文摘要预览、侧边栏实时未读角标、**舒适 / 紧凑** 列表密度切换与阅读器字号缩放（`90%`–`130%`）。
- **移动端手势**：右滑标已读/未读、左滑即时归档并支持 3 秒撤销（Undo）。

### 完整阅读、写信与标准协议支持
- **高保真 HTML 阅读**：深色/浅色主题自适应、`cid:` 内联图片直接显示、图片点击缩放、应用内 PDF 与文本附件预览、验证码一键复制。
- **标准邮件特性**：**SPF / DKIM / DMARC** 发件认证标识、**RFC 8058** 一键退订、**RFC 5546 `.ics`** 会议邀请卡片与一键 RSVP 回执、导出 `.eml` 原始邮件、查看源码与邮件打印导出。
- **稳健发信体验**：支持富文本 HTML / 纯文本编辑、**5 秒发送撤回（Undo Send）**、**定时发送队列（Schedule Send）**、多发信身份签名、Web 端剪贴板截图粘贴与拖拽附件（最多 8 个 / 10 MB），以及**跨设备草稿与附件同步**。
- **非幂等发信保护**：每次发信记录唯一请求标识，网络异常时保留「待确认」状态，绝不静默重复发送。

### 实时同步、原生推送与安全边界
- **即时推送**：服务端维护 **IMAP IDLE** 长连接与实时变更流，支持可选原生后台推送（iOS/macOS **APNs**、Android **FCM**、HarmonyOS **HMS**，以及 macOS 原生桌面横幅与 Dock 未读角标）。
- **加密凭据存储**：邮箱密码、授权码与 OAuth 令牌在服务端使用 **AES-GCM** 加密保存，绝不下发至客户端或写入日志。
- **零广告零追踪**：无广告 SDK、无第三方追踪，支持 **中文 / English** 与跟随系统 / 浅色 / 深色主题，支持在「设置 → 删除账号」随时永久注销账号。

---

## 项目结构

```text
MailisleClient/  Flutter 多端原生客户端（iOS / Android / macOS / Windows / Linux / HarmonyOS）
MailisleServer/  Kotlin + Spring Boot 邮件应用网关（认证、IMAP/SMTP/JMAP、同步、推送、翻译与 AI）
MailisleWeb/     Nuxt 3 SSR 官网、隐私合规页与完整 CSR Web 邮件客户端（/app）
deploy/          Docker Compose、环境变量模板与生产配置示例
docs/            架构、API、OAuth、移动推送、自托管与自建邮件服务器接入文档
scripts/         本地启动、构建与三端一键校验脚本
```

---

## Docker Compose 快速自托管

```sh
git clone https://github.com/answerwisedev/MailIsle.git
cd MailIsle
cp deploy/.env.example deploy/.env
cp deploy/application-local.properties.example deploy/application-local.properties
docker compose --env-file deploy/.env -f deploy/compose.yml -f deploy/compose.local.yml up -d
```

启动后访问 **`http://127.0.0.1:3000`**（Web 客户端）与 **`http://127.0.0.1:8086`**（API 服务）。
生产 HTTPS 双服务部署、MySQL 接入与镜像构建见 [自托管部署指南](docs/cnb-deployment.md)。

---

## 本机开发启动

依赖：**Java 17+**（内置 Gradle Wrapper）、**Node.js 22+**、**Flutter**（版本见 `MailisleClient/.fvmrc`）。

### 1. 启动后端（`MailisleServer`）

```sh
./scripts/server.sh
```

默认监听 `http://127.0.0.1:8086`，首次启动自动生成：
- `MailisleServer/data/setup-token`：首次初始化口令（关闭开放注册时使用）
- `MailisleServer/data/credentials.key`：AES-GCM 邮箱凭据加密密钥（**必须与数据库一起备份**）
- `MailisleServer/data/mailisle.mv.db`：本地 H2 数据库（生产环境可在 `MailisleServer/config/application-local.properties` 中改接专属 MySQL）

### 2. 启动 Web 前端（`MailisleWeb`）

```sh
cd MailisleWeb
cp .env.example .env
npm install --legacy-peer-deps
NUXT_TELEMETRY_DISABLED=1 npm run dev
```

默认运行在 `http://127.0.0.1:3000`，连接 `http://127.0.0.1:8086`。

### 3. 启动 Flutter 客户端（`MailisleClient`）

```sh
./scripts/flutter.sh run -d macos --dart-define=MAILISLE_API_URL=http://127.0.0.1:8086
```

- 正式包默认连接官方云服务（`https://api.mailisle.com`），可在登录页展开「服务地址（支持自托管）」随时切换为私有实例。
- Android 模拟器访问宿主机请使用 `http://10.0.2.2:8086`。

---

## 测试与校验

```sh
./scripts/check.sh
```

或分端校验：

```sh
# 后端（使用隔离本机 GreenMail，不触碰任何真实个人邮箱）
cd MailisleServer && ./gradlew test

# Flutter 客户端
cd MailisleClient && flutter analyze && flutter test

# Nuxt 3 Web 前端
cd MailisleWeb && NUXT_TELEMETRY_DISABLED=1 npm run build && npm test
```

---

## 更多文档

- [系统架构](docs/architecture.md) · [REST API 文档](docs/api.md) · [自托管部署](docs/cnb-deployment.md)
- [Gmail / Outlook OAuth2 接入](docs/oauth.md) · [移动推送配置](docs/mobile-push.md) · [自建邮件服务器接入（Stalwart / mailcow）](docs/self-hosted-mail.md)
- [贡献指南](CONTRIBUTING.md) · [安全政策](SECURITY.md) · [第三方许可](third-party/README.md) · [Apache-2.0 许可](LICENSE)
