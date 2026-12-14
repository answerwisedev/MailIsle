<div align="center">

# MailIsle

**A calm, fast, open-source & self-hostable multi-account email client and authenticated mail gateway.**

[![License](https://img.shields.io/badge/License-Apache--2.0-1f6f5f.svg)](LICENSE)
[![Website](https://img.shields.io/badge/Official%20Cloud-mailisle.com-1f6f5f.svg)](https://mailisle.com)
[![Client](https://img.shields.io/badge/Client-Flutter%20(iOS%20%7C%20Android%20%7C%20macOS%20%7C%20Windows%20%7C%20Linux%20%7C%20HarmonyOS)-02569B.svg)](MailisleClient)
[![Server](https://img.shields.io/badge/Server-Kotlin%20%2B%20Spring%20Boot-7F52FF.svg)](MailisleServer)
[![Web](https://img.shields.io/badge/Web-Nuxt%203%20SSR-00DC82.svg)](MailisleWeb)

**English** · [简体中文](README.zh-CN.md)

[Official Website](https://mailisle.com) · [GitHub](https://github.com/answerwisedev/MailIsle) · [CNB Mirror](https://cnb.cool/answer/MailIsle) · [Self-Hosting Guide](docs/cnb-deployment.md) · [Architecture](docs/architecture.md) · [API Docs](docs/api.md)

</div>

---

## Why MailIsle?

Most modern email clients either lock your data into proprietary clouds, run heavy Electron wrappers, or lack real cross-device sync for standard IMAP/SMTP mailboxes.

**MailIsle** gives you a single, calm workspace across **iOS, Android, macOS, Windows, Linux, HarmonyOS, and Web**—connecting all your **IMAP/SMTP, JMAP, Gmail, and Outlook** mailboxes through an authenticated application gateway (`MailisleServer`). Use the official cloud at [`mailisle.com`](https://mailisle.com) with instant registration, or self-host your own instance with Docker in minutes and switch servers directly on the sign-in screen.

> MailIsle is an **authenticated email client & gateway**, not an SMTP/MX mail server. Your existing providers (Gmail, iCloud, Outlook, Fastmail, QQ, 163, Stalwart, mailcow, corporate mail) continue handling mail delivery and hosting.

---

## Key Features

### Unified Multi-Account Inbox & Smart Triage
- **All Standard Protocols**: Connect Gmail, Outlook/Microsoft 365 (OAuth2 + PKCE), iCloud, Fastmail, Purelymail, Feishu, QQ, 163, Tencent Exmail, or any standard **IMAP/SMTP** and **JMAP** server with automatic MX-assisted host discovery.
- **Smart Focus Filters**: Instantly slice your unified inbox by **People**, **Notifications**, **Unread**, **Starred**, **Attachments**, **Pinned**, **Snoozed**, and custom **Colored Labels**.
- **Inbox Pin & Snooze**: Pin critical threads to the top of your inbox and snooze emails until later today, tomorrow, next week, or a custom time.
- **Thread & Correspondence Views**: Read messages in classic unified inbox mode, threaded conversations, or inspect full **contact correspondence history** across all connected mailboxes.
- **Power Organization**: Custom colored labels, automated filter rules (auto-label, mark read, archive, or trash by sender/subject/body), reusable reply templates, custom server folders, and one-click **Mark All Read**.

### In-Place Translation & On-Demand AI Assistant
- **In-Place HTML Email Translation**: Translate foreign-language emails directly inside the original HTML DOM—preserving styles, layout, links, buttons, and `cid:` inline images—with a one-tap toggle between original and translated views.
- **AI Email Summary**: Generate concise summaries, key bullet points, and actionable tasks for long emails on demand.
- **AI Reply Drafts**: Draft replies with selectable tones (polite confirmation, concise, formal, decline, follow-up) or custom instructions.
- **Privacy-First AI**: Triggered strictly on explicit user action; email contents are never logged or retained for model training.

### Desktop-Class Speed & Keyboard Productivity
- **Keyboard-First Workflow**: Full Gmail / Superhuman-style shortcuts (`↑/↓`/`J`/`K` navigate, `E` archive, `⌫` trash, `S` star, `U` read/unread, `P` pin, `B` snooze, `R`/`A`/`F` reply/all/forward, `T` translate, `C` compose, `/` search, `Shift+R` sync, `?` shortcut cheat sheet).
- **Native Desktop Ergonomics**: Hover quick actions, full right-click context menus, persisted draggable 3-pane split layout, 1–2 line snippet previews, live sidebar unread counters, **Comfortable / Compact** density toggle, and reader font-size scaling (`90%`–`130%`).
- **Mobile Gestures**: Instant swipe-to-archive with Undo snackbar, swipe to toggle read/unread, and haptic feedback.

### Rich Reading, Composing & Email Standards
- **Faithful HTML Rendering**: Clean dark/light mode adaptation, `cid:` inline images, zoomable image previews, in-app PDF & text attachment viewers, and one-tap OTP verification code copy.
- **Modern Standards Built In**: **SPF / DKIM / DMARC** authentication badges, **RFC 8058** one-click unsubscribe, **RFC 5546 `.ics`** calendar invite cards with one-click RSVP replies, `.eml` raw source export, and printable HTML export.
- **Reliable Composing**: Rich-text HTML & plain-text editor, **5-second Undo Send**, **Scheduled Send Queue**, multi-identity sender signatures, clipboard image paste & drag-and-drop attachments (up to 8 files / 10 MB), and **cross-device draft & attachment sync**.
- **Safe Non-Idempotent SMTP Delivery**: Every send tracks a unique client request ID; network timeouts retain an explicit *Pending Confirmation* state instead of silently double-sending.

### Real-Time Sync, Push Notifications & Privacy
- **Cross-Device Continuity**: Sign in on another device to sync connected mailboxes, drafts, read state, pins, snoozes, labels, rules, and templates automatically.
- **Instant Updates**: Live **IMAP IDLE** watchers, real-time change feeds, and optional native push notifications (**APNs** for iOS/macOS, **FCM** for Android, **HMS** for HarmonyOS, plus native macOS desktop banners & Dock badge).
- **Encrypted Credentials**: Mailbox passwords, app passwords, and OAuth tokens are encrypted at rest with **AES-GCM** on the server and never returned to clients or written to logs.
- **Zero Ads & Full Account Control**: No ad networks, no third-party tracking SDKs, bilingual **English / Chinese** UI, true system/light/dark themes, and permanent in-app account deletion (`Settings → Delete Account`).

---

## Repository Structure

```text
MailisleClient/  Flutter multi-platform app (iOS, Android, macOS, Windows, Linux, HarmonyOS)
MailisleServer/  Kotlin + Spring Boot authenticated mail gateway (IMAP/SMTP/JMAP, sync, push, AI/translate)
MailisleWeb/     Nuxt 3 SSR official website, legal pages, and full CSR Web mail client (/app)
deploy/          Docker Compose definitions, environment templates, and production examples
docs/            Architecture, API reference, OAuth2, mobile push, and self-hosting guides
scripts/         Local dev launchers, build helpers, and full cross-project verification scripts
```

---

## Quick Start (Self-Hosting with Docker)

Launch both `MailisleServer` (API on `:8086`) and `MailisleWeb` (Web UI on `:3000`) locally in seconds:

```sh
git clone https://github.com/answerwisedev/MailIsle.git
cd MailIsle
cp deploy/.env.example deploy/.env
cp deploy/application-local.properties.example deploy/application-local.properties
docker compose --env-file deploy/.env -f deploy/compose.yml -f deploy/compose.local.yml up -d
```

Open **`http://127.0.0.1:3000`** for the Web client (`http://127.0.0.1:8086` for the API).
For production HTTPS reverse-proxy setup, MySQL configuration, and custom image builds, see the **[Self-Hosting & Deployment Guide](docs/cnb-deployment.md)**.

---

## Local Development

### Prerequisites
- **Java 17+** (Gradle Wrapper included)
- **Node.js 22+**
- **Flutter** (version pinned in `MailisleClient/.fvmrc`)

### 1. Start the Backend (`MailisleServer`)

```sh
./scripts/server.sh
```

Listens on `http://127.0.0.1:8086` by default. On first boot it generates:
- `MailisleServer/data/setup-token` — initial admin setup token (when public registration is disabled)
- `MailisleServer/data/credentials.key` — AES-GCM encryption key (**always back this up alongside your database**)
- `MailisleServer/data/mailisle.mv.db` — local H2 database (or configure a dedicated MySQL database in `MailisleServer/config/application-local.properties`)

### 2. Start the Web Frontend (`MailisleWeb`)

```sh
cd MailisleWeb
cp .env.example .env
npm install --legacy-peer-deps
NUXT_TELEMETRY_DISABLED=1 npm run dev
```

Runs on `http://127.0.0.1:3000` and proxies API calls to `http://127.0.0.1:8086`.

### 3. Run the Flutter Client (`MailisleClient`)

```sh
./scripts/flutter.sh run -d macos --dart-define=MAILISLE_API_URL=http://127.0.0.1:8086
```

- Native clients default to the official cloud (`https://api.mailisle.com`) in release builds and allow switching to any self-hosted URL under **Server Address (Self-Hosted)** on the login screen.
- On Android emulators connecting to a local backend, use `http://10.0.2.2:8086`.

---

## Configuration & Security Notes

- Put local overrides in git-ignored `MailisleServer/config/application-local.properties` (see `application-local.properties.example`).
- Explicitly allowlist mail server domains via `mailisle.allowed-mail-hosts`, and configure exact `mailisle.cors-origins` behind HTTPS in production.
- **Back up `credentials.key` together with your database**—without the encryption key, stored mailbox credentials cannot be decrypted.
- Backend containers only need outbound network access to IMAP/SMTP/JMAP providers; **port 25 does not need to be exposed**.
- Optional integrations:
  - **Gmail / Outlook OAuth2 (PKCE)**: see [docs/oauth.md](docs/oauth.md)
  - **Mobile Push (APNs / FCM / HMS)**: see [docs/mobile-push.md](docs/mobile-push.md)
  - **Self-Hosted Mail Servers (Stalwart / mailcow)**: see [docs/self-hosted-mail.md](docs/self-hosted-mail.md)

---

## Testing & Verification

Run the full server, client, and web verification suite:

```sh
./scripts/check.sh
```

Or validate each module individually:

```sh
# Backend (isolated local GreenMail protocol tests — never touches real personal accounts)
cd MailisleServer && ./gradlew test

# Flutter client (static analysis + unit & widget tests)
cd MailisleClient && flutter analyze && flutter test

# Nuxt 3 web frontend
cd MailisleWeb && NUXT_TELEMETRY_DISABLED=1 npm run build && npm test
```

---

## Documentation & Community

- [Architecture Overview](docs/architecture.md)
- [REST API Reference](docs/api.md)
- [Self-Hosting & Deployment](docs/cnb-deployment.md)
- [OAuth2 Setup (Gmail / Outlook)](docs/oauth.md)
- [Mobile Push Notifications](docs/mobile-push.md)
- [Connecting Self-Hosted Mail Servers (Stalwart / mailcow)](docs/self-hosted-mail.md)
- [Contributing Guide](CONTRIBUTING.md) · [Security Policy](SECURITY.md) · [Third-Party Licenses](third-party/README.md)

## License

Released under the [Apache-2.0 License](LICENSE).
