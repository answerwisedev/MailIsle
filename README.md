<div align="center">

<img src="docs/assets/logo.png" alt="MailIsle Logo" width="84" height="84" />

# MailIsle

**A calm, fast, open-source multi-account email client & self-hostable mail gateway.**

Unified inbox across **IMAP, SMTP, JMAP, Gmail & Outlook** — synced seamlessly on **iOS, Android, macOS, Windows, Linux, HarmonyOS, and Web**.

[![License](https://img.shields.io/badge/License-Apache--2.0-1f6f5f?style=flat-square)](LICENSE)
[![Official Cloud](https://img.shields.io/badge/Try%20Live-mailisle.com%2Fapp-1f6f5f?style=flat-square)](https://mailisle.com/app)
[![App Store](https://img.shields.io/badge/App%20Store-iOS%20%26%20macOS-0D96F6?style=flat-square&logo=apple&logoColor=white)](https://apps.apple.com/app/id6846308443)
[![Google Play](https://img.shields.io/badge/Google%20Play-Android-01875F?style=flat-square&logo=googleplay&logoColor=white)](https://play.google.com/store/apps/details?id=ac.answer.mailisle)
[![GitHub Release](https://img.shields.io/github/v/release/answerwisedev/MailIsle?style=flat-square&label=Download&color=02569B)](https://github.com/answerwisedev/MailIsle/releases/latest)
[![Flutter](https://img.shields.io/badge/Client-Flutter-02569B?style=flat-square&logo=flutter&logoColor=white)](MailisleClient)
[![Kotlin](https://img.shields.io/badge/Server-Kotlin%20%2B%20Spring%20Boot-7F52FF?style=flat-square&logo=kotlin&logoColor=white)](MailisleServer)
[![Nuxt 3](https://img.shields.io/badge/Web-Nuxt%203-00DC82?style=flat-square&logo=nuxtdotjs&logoColor=white)](MailisleWeb)

**English** · [简体中文](README.zh-CN.md)

[App Store (iOS & macOS)](https://apps.apple.com/app/id6846308443) · [Google Play (Android)](https://play.google.com/store/apps/details?id=ac.answer.mailisle) · [Try Live Web App](https://mailisle.com/app) · [GitHub Releases](https://github.com/answerwisedev/MailIsle/releases/latest) · [Features](#-features) · [Quick Start](#-quick-start) · [Architecture](#-architecture) · [Docs](#-documentation)

<br />

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/desktop-dark.jpg" />
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/desktop-light.jpg" />
  <img alt="MailIsle Desktop Unified Inbox" src="docs/assets/desktop-light.jpg" width="92%" />
</picture>

</div>

---

## ✨ Features

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>📬 Unified Multi-Account Inbox</h3>
      Connect <b>IMAP/SMTP</b>, <b>JMAP</b>, <b>Gmail</b>, and <b>Outlook</b> (OAuth2 + PKCE) with MX auto-discovery. Slice mail by <i>People</i>, <i>Notifications</i>, <i>Unread</i>, <i>Starred</i>, <i>Attachments</i>, <i>Pinned</i>, or <i>Snoozed</i>.
    </td>
    <td width="50%" valign="top">
      <h3>🌐 In-Place Translation & AI</h3>
      Translate HTML emails <b>in place</b> while keeping layout, links, and inline images intact. Generate on-demand <b>AI summaries</b> and <b>tone-aware reply drafts</b>. MailIsle stores none of this content, and a self-hosted server translates only after you configure a provider (DeepL, LibreTranslate or an OpenAI-compatible API), which then receives the text you translate.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🤖 Built-in Remote MCP Server</h3>
      Connect <b>ChatGPT, Claude, Gemini / Antigravity, Cursor, VS Code, Windsurf, Codex, n8n, or Dify</b> to read, search, extract attachment text, triage, and draft emails across all your mailboxes via Streamable HTTP MCP (OAuth 2.1 at <code>/api/v1/mcp/oauth</code> or scoped API tokens at <code>/api/v1/mcp</code>). Mailbox credentials are never exposed, every tool call is audited, and permanent deletion is always blocked.
    </td>
    <td width="50%" valign="top">
      <h3>⚡ Instant-Open &amp; Instant-Delete</h3>
      Server-side background body pre-warming on IMAP IDLE / JMAP sync makes even your very first open feel local, paired with 0ms optimistic delete/archive (with rollback &amp; undo), concurrent/hover/neighbor prefetch, and full keyboard navigation (<code>J</code>/<code>K</code>/<code>E</code>/<code>S</code>/<code>P</code>/<code>B</code>/<code>T</code>/<code>?</code>).
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🖥️ Native Desktop Tray &amp; Auto-Update</h3>
      Monochrome macOS menu bar icon with live unread count, Windows &amp; Linux native system tray with close-to-tray, draggable 3-pane split layout, density toggle, and silent startup update checks.
    </td>
    <td width="50%" valign="top">
      <h3>🔄 Cross-Device Continuity</h3>
      Sign in anywhere with Google, Apple, or username to sync connected mailboxes, drafts &amp; attachments, read state, pins, snoozes, colored labels, filter rules, and templates across mobile, desktop, and web.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🛡️ Built on Open Email Standards</h3>
      SPF/DKIM/DMARC verification badges, RFC 8058 one-click unsubscribe, RFC 5546 <code>.ics</code> calendar RSVP, 5-second Undo Send, scheduled sends, and non-idempotent SMTP protection.
    </td>
    <td width="50%" valign="top">
      <h3>☁️ Official Cloud or Self-Hosted</h3>
      Start immediately at <a href="https://mailisle.com">mailisle.com</a>, or deploy your own private server with Docker in 60 seconds and switch endpoints right on the login screen.
    </td>
  </tr>
</table>

<div align="center">
  <table>
    <tr>
      <td align="center"><img src="docs/assets/mobile-light.jpg" alt="Mobile Light Mode" width="230" /><br /><sub><b>Mobile · Light</b></sub></td>
      <td align="center"><img src="docs/assets/mobile-dark.jpg" alt="Mobile Dark Mode" width="230" /><br /><sub><b>Mobile · Dark</b></sub></td>
    </tr>
  </table>
</div>

---

## 📱 Platform & Protocol Support

| Platform | Stack | Highlights |
| :--- | :--- | :--- |
| **iOS & macOS** | Flutter | Live on the [App Store](https://apps.apple.com/app/id6846308443) & Homebrew Cask — APNs push alerts, macOS monochrome menu bar icon & unread badge, silent update checks, dark/light themes |
| **Android** | Flutter | Live on [Google Play](https://play.google.com/store/apps/details?id=ac.answer.mailisle) & [GitHub Release APK](https://github.com/answerwisedev/MailIsle/releases/latest) — FCM push support, swipe-to-archive with Undo, Material 3 adaptive UI |
| **Windows & Linux** | Flutter | [GitHub Releases](https://github.com/answerwisedev/MailIsle/releases/latest) — Windows `.exe` installer & portable `.zip`, Linux `.tar.gz`, native system tray & close-to-tray, silent update checks, full keyboard shortcuts |
| **HarmonyOS** | Flutter | Native HMS Push Kit integration & shared cross-platform UI |
| **Web (`/app`)** | Nuxt 3 | SSR landing & legal pages + full English/Chinese CSR webmail client with Google & Apple Sign-In, built-in AI / MCP token manager, optimistic actions, and hover prefetch |

| Protocol / Provider | Support |
| :--- | :--- |
| **IMAP / SMTP** | Any standard server (iCloud, QQ, 163, Tencent Exmail, Feishu, Purelymail, Stalwart, mailcow, corporate mail) + live **IMAP IDLE** |
| **Gmail & Outlook** | Browser **OAuth2 + PKCE** with AES-GCM encrypted refresh tokens |
| **JMAP** | Fastmail API token & standard HTTPS JMAP sessions |

---

## 🏗 Architecture

> MailIsle is an **authenticated mail client & gateway**, not an SMTP/MX server. Your existing email providers continue handling mail delivery and hosting.

```mermaid
flowchart LR
    subgraph Clients["Multi-Platform Clients"]
        M["Flutter Mobile<br/>iOS · Android · HarmonyOS"]
        D["Flutter Desktop<br/>macOS · Windows · Linux"]
        W["Nuxt 3 Web<br/>SSR Site + /app Webmail"]
    end

    subgraph Server["MailisleServer (Kotlin + Spring Boot)"]
        API["REST API & Real-Time Change Feed"]
        ENC["AES-GCM Credential Vault"]
        SYNC["IMAP IDLE · Sync · Search · Push"]
        AI["On-Demand Translate & AI Proxy"]
    end

    subgraph Providers["Your Email Providers"]
        P1["IMAP / SMTP"]
        P2["Gmail / Outlook OAuth2"]
        P3["JMAP"]
    end

    M & D & W --> API
    API --> ENC & SYNC & AI
    SYNC --> P1 & P2 & P3
```

---

## 🚀 Quick Start

### Option 1 · Self-Host with Docker Compose (Recommended)

```sh
git clone https://github.com/answerwisedev/MailIsle.git
cd MailIsle
cp deploy/.env.example deploy/.env
cp deploy/application-local.properties.example deploy/application-local.properties
docker compose --env-file deploy/.env -f deploy/compose.yml -f deploy/compose.local.yml up -d
```

- **Web Client**: `http://127.0.0.1:3000`
- **Backend API**: `http://127.0.0.1:8086`

<details>
<summary><b>Production HTTPS Reverse Proxy (Caddy) &amp; Optional Google/Apple Sign-In</b></summary>

<br />

```caddy
mail.example.com {
  reverse_proxy 127.0.0.1:3000
}
api.mail.example.com {
  reverse_proxy 127.0.0.1:8086
}
```

To enable **Sign in with Google** and **Sign in with Apple** on your self-hosted gateway, set the `MAILISLE_AUTH_SOCIAL_GOOGLE_*` and `MAILISLE_AUTH_SOCIAL_APPLE_*` variables documented in [`deploy/application-local.properties.example`](deploy/application-local.properties.example).

</details>

> For production HTTPS, MySQL, and custom Docker builds, see **[docs/cnb-deployment.md](docs/cnb-deployment.md)**.

### Option 2 · Use Official Cloud

Install directly from the **[App Store (iOS & macOS)](https://apps.apple.com/app/id6846308443)** or **[Google Play (Android)](https://play.google.com/store/apps/details?id=ac.answer.mailisle)**, or via Homebrew on macOS:

```sh
brew install --cask answerwisedev/tap/mailisle
```

Or download desktop/Android packages from **[GitHub Releases](https://github.com/answerwisedev/MailIsle/releases/latest)**, or sign up at **[mailisle.com/app](https://mailisle.com/app)** (default endpoint: `https://api.mailisle.com`). Zero ads, zero tracking SDKs, and permanent in-app account deletion (`Settings → Delete Account`).

---

## 🤖 MCP Server & AI Agent Integration

MailIsle ships a built-in **Streamable HTTP MCP server** (plus an installable stdio/Docker bridge in [`mcp/`](mcp/)) exposing **18 annotated tools** across all of your connected mailboxes (`read`, `triage`, `draft`, and opt-in `send`) with redacted audit logs and zero permanent deletion.

- **OAuth 2.1 Endpoint (Claude / ChatGPT Custom Connectors)**: `https://api.mailisle.com/api/v1/mcp/oauth` (DCR + PKCE S256 + consent UI at `https://mailisle.com/oauth/mcp`)
- **PAT / Streamable HTTP Endpoint (Cursor / VS Code / Antigravity / n8n)**: `https://api.mailisle.com/api/v1/mcp`
- **Official MCP Registry**: `io.github.answerwisedev/mailisle`

### Try & Inspect on Glama

[![MailIsle MCP Server on Glama](https://glama.ai/mcp/servers/answerwisedev/MailIsle/badges/score.svg)](https://glama.ai/mcp/servers/answerwisedev/MailIsle)
[![MailIsle Remote MCP Connector on Glama](https://glama.ai/mcp/connectors/com.mailisle.api/mail-isle/badges/score.svg)](https://glama.ai/mcp/connectors/com.mailisle.api/mail-isle)

Visit our **[Glama MCP Server listing](https://glama.ai/mcp/servers/answerwisedev/MailIsle)** or **[Glama Remote Connector listing](https://glama.ai/mcp/connectors/com.mailisle.api/mail-isle)** before installing to:
- browse all 18 tools, schemas, and safety annotations and check the quality score
- test the server online using [Glama MCP Inspector](https://glama.ai/mcp/inspector)

---

## 🛠 Developer Guide

<details>
<summary><b>Local Development Setup (Server · Web · Flutter)</b></summary>

<br />

**Prerequisites**: Java 17+ (Gradle Wrapper included), Node.js 22+, Flutter (pinned in `MailisleClient/.fvmrc`).

```sh
# 1. Start MailisleServer (http://127.0.0.1:8086)
./scripts/server.sh

# 2. Start MailisleWeb (http://127.0.0.1:3000)
cd MailisleWeb && cp .env.example .env && npm install --legacy-peer-deps
NUXT_TELEMETRY_DISABLED=1 npm run dev

# 3. Run Flutter client (macOS example)
./scripts/flutter.sh run -d macos --dart-define=MAILISLE_API_URL=http://127.0.0.1:8086
```

**Repository layout:**

```text
MailisleClient/   Flutter multi-platform client
MailisleServer/   Kotlin + Spring Boot authenticated mail gateway
MailisleWeb/      Nuxt 3 SSR site + /app CSR webmail
deploy/           Docker Compose & production config templates
docs/             Architecture, API, OAuth2, Push & Self-Hosting guides
scripts/          Dev launchers & cross-project verification scripts
```

</details>

<details>
<summary><b>Keyboard Shortcuts Cheat Sheet (Desktop & Web)</b></summary>

<br />

| Key | Action | Key | Action |
| :---: | :--- | :---: | :--- |
| `J` / `↓` | Next message | `K` / `↑` | Previous message |
| `E` | Archive | `⌫` | Move to Trash |
| `S` | Toggle Star | `U` | Toggle Read / Unread |
| `P` | Pin / Unpin | `B` | Snooze |
| `R` / `A` / `F` | Reply / Reply All / Forward | `T` | Translate in place |
| `C` | Compose new email | `/` | Focus search |
| `Shift + R` | Sync now | `?` | Show all shortcuts |

</details>

<details>
<summary><b>Security & Verification</b></summary>

<br />

- **AES-GCM Vault**: Mailbox passwords and OAuth tokens are encrypted at rest using `MailisleServer/data/credentials.key` and never returned to clients or logged. **Back up `credentials.key` together with your database.**
- **Explicit Host Allowlist**: Outbound mail hosts are gated by `mailisle.allowed-mail-hosts`; port 25 is never required.
- **Safe SMTP Delivery**: Client request IDs prevent duplicate sends on ambiguous network failures.
- **Full Test Suite** (protocol tests run against isolated local GreenMail, never real accounts):

```sh
./scripts/check.sh
```

</details>

---

## 📚 Documentation

| Guide | Description |
| :--- | :--- |
| [Architecture](docs/architecture.md) | System boundaries, sync model, and storage design |
| [REST API Reference](docs/api.md) | Complete server endpoint specification |
| [Self-Hosting & Deployment](docs/cnb-deployment.md) | Docker, HTTPS reverse proxy, and MySQL setup |
| [OAuth2 Integration](docs/oauth.md) | Gmail & Microsoft Outlook PKCE setup |
| [Mobile Push Notifications](docs/mobile-push.md) | APNs, FCM, and HMS push configuration |
| [Self-Hosted Mail Servers](docs/self-hosted-mail.md) | Connecting Stalwart, mailcow, and custom domains |

---

## 🤝 Contributing & License

Contributions, bug reports, and feature ideas are welcome! Open an issue on [GitHub Issues](https://github.com/answerwisedev/MailIsle/issues) or email [support@mailisle.com](mailto:support@mailisle.com). Please read [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md).

Licensed under the **[Apache-2.0 License](LICENSE)** · [Third-Party Notices](third-party/README.md).
