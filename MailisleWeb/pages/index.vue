<script setup lang="ts">
const config = useRuntimeConfig()
const { t } = useI18n()
const siteUrl = (config.public.siteUrl || 'https://mailisle.com').replace(/\/+$/, '')
const ogImage = `${siteUrl}/assets/desktop-light.jpg`

useSeoMeta({
  title: () => t(
    'Open-Source Multi-Account Email Client & Self-Hostable Gateway',
    '信屿 · 开源多端统一邮箱与可自托管 AI 邮件网关'
  ),
  description: () => t(
    'A calm, fast, open-source multi-account email client for IMAP, SMTP, JMAP, Gmail, and Outlook. Sync across iOS, macOS, Android, Windows, Linux, and Web — use the official cloud or self-host with Docker.',
    '开源、轻量、可自托管的多账号统一邮箱客户端，支持 IMAP/SMTP、JMAP、Gmail、Outlook 与 QQ/163/企业邮，覆盖 iOS、macOS、Android、Windows、Linux、鸿蒙与 Web，内置安全远程 MCP 网关。'
  ),
  ogTitle: () => t(
    'MailIsle · Open-Source Multi-Account Email Client',
    '信屿 MailIsle · 开源多端统一邮箱客户端'
  ),
  ogDescription: () => t(
    'Unified inbox for IMAP, SMTP, JMAP, Gmail & Outlook with in-place HTML translation, attachments & subscriptions hubs, offline outbox, and 60-second Docker self-hosting.',
    '统一聚合 IMAP/SMTP、JMAP、Gmail 与 Outlook，支持 HTML 原地翻译、附件中心与一键退订、远程 MCP 接入及 60 秒 Docker 自托管。'
  ),
  ogType: 'website',
  ogUrl: `${siteUrl}/`,
  ogImage,
  twitterTitle: () => t(
    'MailIsle · Open-Source Multi-Account Email Client',
    '信屿 MailIsle · 开源多端统一邮箱客户端'
  ),
  twitterDescription: () => t(
    'Unified inbox for IMAP, JMAP, Gmail & Outlook across iOS, macOS, Android, Windows, Linux & Web. Apache-2.0 open source, zero ads.',
    '开源多端统一邮箱（iOS / macOS / Android / Windows / Linux / Web），Apache-2.0 协议、零广告、可自托管。'
  ),
  twitterImage: ogImage
})

useHead({
  link: [{ rel: 'canonical', href: `${siteUrl}/` }],
  script: [
    {
      type: 'application/ld+json',
      innerHTML: JSON.stringify({
        '@context': 'https://schema.org',
        '@type': 'SoftwareApplication',
        name: 'MailIsle',
        applicationCategory: 'CommunicationApplication',
        operatingSystem: 'iOS, macOS, Android, Windows, Linux, Web',
        url: `${siteUrl}/`,
        downloadUrl: 'https://apps.apple.com/app/id6846308443',
        softwareVersion: '1.0.7',
        license: 'https://www.apache.org/licenses/LICENSE-2.0',
        offers: {
          '@type': 'Offer',
          price: '0',
          priceCurrency: 'USD'
        },
        description: 'Open-source, self-hostable multi-account email client and application gateway supporting IMAP/SMTP, JMAP, Gmail, and Outlook.'
      })
    }
  ]
})
</script>

<template>
  <main id="main">
    <section class="hero wrap" aria-labelledby="headline">
      <div class="hero-copy">
        <span class="eyebrow">{{ t('Apache-2.0 Open Source · Zero Ads · Self-Hostable', 'Apache-2.0 开源 · 零广告 · 支持自托管') }}</span>
        <h1 id="headline">
          {{ t('All your mailboxes.', '所有常用邮箱，') }}<br><em>{{ t('One calm inbox.', '一处从容收齐。') }}</em>
        </h1>
        <p>
          {{ t('Connect ', '将 ') }}<strong>{{ t('IMAP, SMTP, JMAP, Gmail, and Outlook', 'IMAP/SMTP、JMAP、Gmail、Outlook 与 QQ/163/企业邮') }}</strong>{{ t(
            ' in one fast workspace. Translate HTML emails in place, sync drafts and read state across every device, or deploy your own private gateway with Docker in 60 seconds.',
            ' 收进同一个清爽的工作台。支持 HTML 邮件原地翻译、全端同步草稿与已读状态、安全接进 Claude / Cursor（MCP），也支持 60 秒 Docker 私有部署。'
          ) }}
        </p>
        <div class="actions">
          <a class="button primary" href="https://apps.apple.com/app/id6846308443" target="_blank" rel="noopener noreferrer">
            <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
              <path d="M16.365 1.43c0 1.14-.493 2.27-1.177 3.08-.744.9-1.99 1.57-2.987 1.57-.12 0-.23-.02-.3-.03-.01-.06-.04-.22-.04-.39 0-1.15.572-2.27 1.206-2.98.804-.94 2.142-1.64 3.248-1.68.03.13.05.28.05.43zm4.565 15.71c-.03.07-.463 1.58-1.518 3.12-.945 1.34-1.94 2.71-3.43 2.71-1.517 0-1.9-.88-3.63-.88-1.698 0-2.302.91-3.67.91-1.377 0-2.332-1.26-3.428-2.8-1.287-1.82-2.323-4.63-2.323-7.28 0-4.28 2.797-6.55 5.552-6.55 1.448 0 2.675.95 3.6.95.865 0 2.222-1.01 3.902-1.01.613 0 2.886.06 4.374 2.19-.13.09-2.383 1.37-2.383 4.19 0 3.26 2.854 4.42 2.955 4.45z" />
            </svg>
            <span>App Store</span>
          </a>
          <a class="button primary" href="https://play.google.com/store/apps/details?id=ac.answer.mailisle" target="_blank" rel="noopener noreferrer">
            <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
              <path d="M3.609 1.814L13.792 12 3.61 22.186a.996.996 0 0 1-.61-.92V2.734a1 1 0 0 1 .609-.92zm10.89 10.893l2.302 2.302-10.937 6.333 8.635-8.635zm3.199-3.198l2.807 1.626a1 1 0 0 1 0 1.73l-2.808 1.626L15.206 12l2.492-2.491zM5.864 2.658L16.8 8.99l-2.302 2.302-8.634-8.634z" />
            </svg>
            <span>Google Play</span>
          </a>
          <NuxtLink class="button primary" to="/app?demo=1">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <polygon points="5 3 19 12 5 21 5 3" />
            </svg>
            <span>{{ t('Try Live Demo', '免注册在线体验') }}</span>
          </NuxtLink>
          <NuxtLink class="button" to="/app">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <circle cx="12" cy="12" r="10" />
              <line x1="2" y1="12" x2="22" y2="12" />
              <path d="M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10 15.3 15.3 0 0 1-4-10 15.3 15.3 0 0 1 4-10z" />
            </svg>
            <span>{{ t('Open Web App', '打开网页版') }}</span>
          </NuxtLink>
          <a class="button" href="https://github.com/answerwisedev/MailIsle/releases/latest" target="_blank" rel="noopener noreferrer">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4" />
              <polyline points="7 10 12 15 17 10" />
              <line x1="12" y1="15" x2="12" y2="3" />
            </svg>
            <span>{{ t('Desktop & APK', '桌面端与 APK') }}</span>
          </a>
        </div>
      </div>
      <figure class="preview">
        <div class="shot-frame">
          <picture>
            <source media="(prefers-color-scheme: dark)" srcset="/assets/desktop-dark.jpg">
            <img src="/assets/desktop-light.jpg" :alt="t('MailIsle Desktop Unified Inbox workspace', '信屿桌面端三栏统一收件箱工作台')" width="1280" height="800" loading="eager">
          </picture>
        </div>
        <figcaption>{{ t('MailIsle unified 3-pane desktop workspace (auto light & dark theme).', '信屿桌面端三栏统一工作台（自适应浅色与深色主题）。') }}</figcaption>
      </figure>
    </section>

    <section class="provider-strip wrap" :aria-label="t('Supported protocols and providers', '支持的协议与邮箱服务')">
      <span class="provider-label">{{ t('Works seamlessly with', '支持常用协议与服务') }}</span>
      <span class="provider-pill">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="2" y="4" width="20" height="16" rx="2" /><path d="m22 7-8.97 5.7a1.94 1.94 0 0 1-2.06 0L2 7" /></svg>
        Gmail (OAuth2)
      </span>
      <span class="provider-pill">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="2" y="4" width="20" height="16" rx="2" /><path d="m22 7-8.97 5.7a1.94 1.94 0 0 1-2.06 0L2 7" /></svg>
        Outlook / Microsoft 365
      </span>
      <span class="provider-pill">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 1 1 0 9Z" /></svg>
        {{ t('iCloud Mail', 'iCloud / QQ / 163 邮箱') }}
      </span>
      <span class="provider-pill">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2" /></svg>
        Fastmail &amp; Stalwart (JMAP)
      </span>
      <span class="provider-pill">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="2" y="2" width="20" height="8" rx="2" /><rect x="2" y="14" width="20" height="8" rx="2" /><line x1="6" y1="6" x2="6.01" y2="6" /><line x1="6" y1="18" x2="6.01" y2="18" /></svg>
        {{ t('Custom IMAP / SMTP', '自定义 IMAP / SMTP / 企业邮') }}
      </span>
      <span class="provider-pill">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z" /></svg>
        {{ t('Google & Apple Sign-In', 'Google 与 Apple 登录') }}
      </span>
      <span class="provider-pill">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="3" /><path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 1 1-4 0v-.09A1.65 1.65 0 0 0 9 19.4a1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 1 1 0-4h.09A1.65 1.65 0 0 0 4.6 9a1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33H9a1.65 1.65 0 0 0 1-1.51V3a2 2 0 1 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82V9c.26.604.852.997 1.51 1H21a2 2 0 1 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z" /></svg>
        {{ t('Built-in Remote MCP', '内置远程 MCP 网关') }}
      </span>
    </section>

    <section id="features" class="features wrap" :aria-label="t('Core Features', '核心特性')">
      <article class="feature-card">
        <span class="icon-badge" aria-hidden="true">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <polyline points="22 12 16 12 14 15 10 15 8 12 2 12" />
            <path d="M5.45 5.11 2 12v6a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-6l-3.45-6.89A2 2 0 0 0 16.76 4H7.24a2 2 0 0 0-1.79 1.11z" />
          </svg>
        </span>
        <h2>{{ t('Unified Multi-Account Inbox', '多邮箱统一收件箱') }}</h2>
        <p>{{ t(
          'Connect IMAP/SMTP, JMAP, Gmail, and Outlook (OAuth2 + PKCE) with MX auto-discovery. Slice mail by People, Updates, Unread, Starred, Attachments, Pinned, or Snoozed.',
          '同时接入 IMAP/SMTP、JMAP、Gmail 与 Outlook（支持 MX 自动识别与 OAuth2），按人际、通知、未读、星标、含附件、置顶、稍后提醒与跨端智能视图快速分拣。'
        ) }}</p>
      </article>

      <article class="feature-card">
        <span class="icon-badge" aria-hidden="true">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <path d="m5 8 6 6" />
            <path d="m4 14 6-6 2-3" />
            <path d="M2 5h12" />
            <path d="M7 2h1" />
            <path d="m22 22-5-10-5 10" />
            <path d="M14 18h6" />
          </svg>
        </span>
        <h2>{{ t('In-Place Translation & AI', 'HTML 原地翻译与 AI 助手') }}</h2>
        <p>{{ t(
          'Translate HTML emails directly in place without breaking layout, buttons, or inline images. Generate on-demand summaries and reply drafts with zero content retention.',
          '不破坏原始排版、按钮和内联图片，一键原地翻译外文 HTML 邮件；按需生成邮件摘要与回复草稿，不保留邮件原文。'
        ) }}</p>
      </article>

      <article class="feature-card">
        <span class="icon-badge" aria-hidden="true">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <path d="m21.44 11.05-9.19 9.19a6 6 0 0 1-8.49-8.49l8.57-8.57A4 4 0 1 1 18 8.84l-8.59 8.57a2 2 0 0 1-2.83-2.83l8.49-8.48" />
          </svg>
        </span>
        <h2>{{ t('Attachments & Subscriptions Hubs', '附件中心与一键退订') }}</h2>
        <p>{{ t(
          'Browse, preview PDFs, and download files across every mailbox from one Attachments Hub, and one-click RFC 8058 unsubscribe or bulk-clean newsletters in Subscriptions Hub.',
          '跨所有邮箱集中浏览、在线预览 PDF / DOCX / XLSX 表格与打包下载 ZIP 附件；在订阅中心通过 RFC 8058 一键退订并批量清理推广邮件。'
        ) }}</p>
      </article>

      <article class="feature-card">
        <span class="icon-badge" aria-hidden="true">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z" />
            <path d="m9 12 2 2 4-4" />
          </svg>
        </span>
        <h2>{{ t('Offline-First & Safe SMTP Delivery', '离线阅读与可靠发信') }}</h2>
        <p>{{ t(
          'Read cached messages and search locally without a connection. Queue drafts in Offline Outbox with non-idempotent SMTP protection that never auto-resends ambiguous deliveries.',
          '断网也能浏览缓存正文和本地全文检索；发信按非幂等原则严格保护，遇到网络结果不明时绝不盲目重复发送。'
        ) }}</p>
      </article>

      <article class="feature-card">
        <span class="icon-badge" aria-hidden="true">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2" />
          </svg>
        </span>
        <h2>{{ t('Instant-Open & Instant-Delete', '正文预热秒开与高效分拣') }}</h2>
        <p>
          {{ t(
            'Background body pre-warming on sync makes your very first open feel local, paired with 0ms optimistic delete/archive, hover & neighbor prefetch, native desktop tray icons, and full keyboard triage (',
            '同步时后台预热正文，首次点开即如本地般顺滑；搭配即时归档/撤回、邻近邮件预取、⌘K 命令面板、自定义拖拽分栏与完整键盘操作（'
          ) }}<code>J</code>/<code>K</code>/<code>E</code>/<code>S</code>/<code>P</code>/<code>B</code>/<code>T</code>/<code>?</code>{{ t(').', '）。') }}
        </p>
      </article>

      <article class="feature-card">
        <span class="icon-badge" aria-hidden="true">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <rect x="3" y="11" width="18" height="10" rx="2" />
            <circle cx="12" cy="5" r="2" />
            <path d="M12 7v4" />
            <line x1="8" y1="16" x2="8" y2="16" />
            <line x1="16" y1="16" x2="16" y2="16" />
          </svg>
        </span>
        <h2>{{ t('Built-in Remote MCP Server', '内置安全远程 MCP 服务端') }}</h2>
        <p>{{ t(
          'Connect ChatGPT, Claude, Gemini, Cursor, VS Code, Windsurf, Codex, n8n, or Dify to read, search, triage, and draft emails across all your mailboxes via scoped API tokens — zero mailbox passwords exposed and permanent delete always blocked.',
          '原生支持 OAuth 2.1 与按邮箱隔离的访问令牌，把常用邮箱安全接进 Claude、ChatGPT、Cursor、VS Code 或 n8n 读附件、查会话、起草回复；AI 拿不到邮箱密码、默认关闭发信、协议层永不支持永久删除。'
        ) }}</p>
      </article>
    </section>

    <section class="mobile-showcase wrap" :aria-label="t('Mobile experience', '移动端体验')">
      <div class="download-head">
        <h2 class="section-title">{{ t('Native feel on phone & desktop', '手机与桌面一致的原生体验') }}</h2>
        <p>{{ t(
          'Shared Flutter core across iOS, macOS, Android, Windows, and Linux — paired with a bilingual Nuxt 3 webmail client.',
          'iOS、macOS、Android、Windows、Linux 与鸿蒙共享一套原生 Flutter 核心，配合中英双语 Nuxt 3 网页客户端，全端无缝同步。'
        ) }}</p>
      </div>
      <div class="mobile-strip">
        <figure class="mobile-card">
          <img src="/assets/mobile-light.jpg" :alt="t('MailIsle Mobile Light Mode', '信屿移动端浅色主题')" width="460" height="920" loading="lazy">
          <figcaption>{{ t('Mobile · Light', '移动端 · 浅色') }}</figcaption>
        </figure>
        <figure class="mobile-card">
          <img src="/assets/mobile-dark.jpg" :alt="t('MailIsle Mobile Dark Mode', '信屿移动端深色主题')" width="460" height="920" loading="lazy">
          <figcaption>{{ t('Mobile · Dark', '移动端 · 深色') }}</figcaption>
        </figure>
      </div>
    </section>

    <section id="download" class="downloads wrap" aria-labelledby="download-title">
      <div class="download-head">
        <h2 id="download-title" class="section-title">{{ t('Download MailIsle', '下载信屿 MailIsle') }}</h2>
        <p>{{ t('Connect to the official cloud (', '可直接连接官方云端（') }}<code>api.mailisle.com</code>{{ t(') or point any client at your own self-hosted server.', '），也可以在任意客户端登录页切换到你自己部署的私有服务器地址。') }}</p>
      </div>
      <div class="download-grid">
        <article class="choice">
          <div class="card-head">
            <span class="icon-badge" aria-hidden="true">
              <svg viewBox="0 0 24 24" fill="currentColor">
                <path d="M16.365 1.43c0 1.14-.493 2.27-1.177 3.08-.744.9-1.99 1.57-2.987 1.57-.12 0-.23-.02-.3-.03-.01-.06-.04-.22-.04-.39 0-1.15.572-2.27 1.206-2.98.804-.94 2.142-1.64 3.248-1.68.03.13.05.28.05.43zm4.565 15.71c-.03.07-.463 1.58-1.518 3.12-.945 1.34-1.94 2.71-3.43 2.71-1.517 0-1.9-.88-3.63-.88-1.698 0-2.302.91-3.67.91-1.377 0-2.332-1.26-3.428-2.8-1.287-1.82-2.323-4.63-2.323-7.28 0-4.28 2.797-6.55 5.552-6.55 1.448 0 2.675.95 3.6.95.865 0 2.222-1.01 3.902-1.01.613 0 2.886.06 4.374 2.19-.13.09-2.383 1.37-2.383 4.19 0 3.26 2.854 4.42 2.955 4.45z" />
              </svg>
            </span>
            <h3>iOS &amp; macOS</h3>
          </div>
          <p>{{ t(
            'Native APNs push alerts, macOS desktop notification banners, Dock badge, Sign in with Apple, and swipe triage. Available on the App Store or via Homebrew: ',
            '支持原生 APNs 推送、macOS 桌面通知横幅、Dock 未读角标、Apple 一键登录与滑动整理。已在 App Store 上架，macOS 也支持 Homebrew 安装：'
          ) }}<code>brew install --cask answerwisedev/tap/mailisle</code>{{ t('.', '。') }}</p>
          <a class="button primary" href="https://apps.apple.com/app/id6846308443" target="_blank" rel="noopener noreferrer">
            <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
              <path d="M16.365 1.43c0 1.14-.493 2.27-1.177 3.08-.744.9-1.99 1.57-2.987 1.57-.12 0-.23-.02-.3-.03-.01-.06-.04-.22-.04-.39 0-1.15.572-2.27 1.206-2.98.804-.94 2.142-1.64 3.248-1.68.03.13.05.28.05.43zm4.565 15.71c-.03.07-.463 1.58-1.518 3.12-.945 1.34-1.94 2.71-3.43 2.71-1.517 0-1.9-.88-3.63-.88-1.698 0-2.302.91-3.67.91-1.377 0-2.332-1.26-3.428-2.8-1.287-1.82-2.323-4.63-2.323-7.28 0-4.28 2.797-6.55 5.552-6.55 1.448 0 2.675.95 3.6.95.865 0 2.222-1.01 3.902-1.01.613 0 2.886.06 4.374 2.19-.13.09-2.383 1.37-2.383 4.19 0 3.26 2.854 4.42 2.955 4.45z" />
            </svg>
            <span>{{ t('Download on App Store', '前往 App Store 下载') }}</span>
          </a>
        </article>

        <article class="choice">
          <div class="card-head">
            <span class="icon-badge" aria-hidden="true">
              <svg viewBox="0 0 24 24" fill="currentColor">
                <path d="M3.609 1.814L13.792 12 3.61 22.186a.996.996 0 0 1-.61-.92V2.734a1 1 0 0 1 .609-.92zm10.89 10.893l2.302 2.302-10.937 6.333 8.635-8.635zm3.199-3.198l2.807 1.626a1 1 0 0 1 0 1.73l-2.808 1.626L15.206 12l2.492-2.491zM5.864 2.658L16.8 8.99l-2.302 2.302-8.634-8.634z" />
              </svg>
            </span>
            <h3>Android</h3>
          </div>
          <p>{{ t(
            'Live on Google Play with native FCM push alerts, Material 3 adaptive UI, local PDF preview, and swipe-to-archive with Undo. Signed APKs are also published on GitHub Releases.',
            '已上架 Google Play，支持原生 FCM 推送、Material 3 自适应界面、本地 PDF 预览与滑动归档撤回；GitHub Releases 同步提供官方签名 APK 直装包。'
          ) }}</p>
          <div class="actions">
            <a class="button primary" href="https://play.google.com/store/apps/details?id=ac.answer.mailisle" target="_blank" rel="noopener noreferrer">
              <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
                <path d="M3.609 1.814L13.792 12 3.61 22.186a.996.996 0 0 1-.61-.92V2.734a1 1 0 0 1 .609-.92zm10.89 10.893l2.302 2.302-10.937 6.333 8.635-8.635zm3.199-3.198l2.807 1.626a1 1 0 0 1 0 1.73l-2.808 1.626L15.206 12l2.492-2.491zM5.864 2.658L16.8 8.99l-2.302 2.302-8.634-8.634z" />
              </svg>
              <span>{{ t('Get it on Google Play', '前往 Google Play') }}</span>
            </a>
            <a class="button" href="https://github.com/answerwisedev/MailIsle/releases/latest" target="_blank" rel="noopener noreferrer">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4" />
                <polyline points="7 10 12 15 17 10" />
                <line x1="12" y1="15" x2="12" y2="3" />
              </svg>
              <span>{{ t('Signed APK', '下载签名 APK') }}</span>
            </a>
          </div>
        </article>

        <article class="choice">
          <div class="card-head">
            <span class="icon-badge" aria-hidden="true">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
                <rect x="2" y="3" width="20" height="14" rx="2" />
                <line x1="8" y1="21" x2="16" y2="21" />
                <line x1="12" y1="17" x2="12" y2="21" />
              </svg>
            </span>
            <h3>Windows &amp; Linux</h3>
          </div>
          <p>{{ t(
            'Native desktop builds with draggable 3-pane split view, full keyboard triage, system notifications, and local SQLite cache. Grab the ',
            '原生桌面端支持可调宽三栏布局、系统通知、本地 SQLite 离线缓存与文件拖入上传。可在 GitHub Releases 直接下载 '
          ) }}<strong>{{ t('Windows Installer (.exe)', 'Windows 安装包 (.exe)') }}</strong>{{ t(', portable ', '、绿色版 ') }}<code>.zip</code>{{ t(', or Linux ', ' 或 Linux ') }}<code>.tar.gz</code>{{ t(' from GitHub Releases.', '。') }}</p>
          <a class="button" href="https://github.com/answerwisedev/MailIsle/releases/latest" target="_blank" rel="noopener noreferrer">
            <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
              <path d="M12 .5C5.65.5.5 5.65.5 12c0 5.08 3.29 9.39 7.86 10.91.58.11.79-.25.79-.56 0-.28-.01-1.02-.02-2-3.2.7-3.88-1.54-3.88-1.54-.52-1.33-1.28-1.68-1.28-1.68-1.05-.72.08-.7.08-.7 1.16.08 1.77 1.19 1.77 1.19 1.03 1.77 2.71 1.26 3.37.96.1-.75.4-1.26.73-1.55-2.56-.29-5.25-1.28-5.25-5.7 0-1.26.45-2.29 1.19-3.1-.12-.29-.52-1.46.11-3.05 0 0 .97-.31 3.18 1.18a11.05 11.05 0 0 1 5.79 0c2.21-1.49 3.18-1.18 3.18-1.18.63 1.59.23 2.76.11 3.05.74.81 1.19 1.84 1.19 3.1 0 4.43-2.69 5.41-5.26 5.69.41.36.78 1.07.78 2.15 0 1.55-.01 2.8-.01 3.18 0 .31.21.68.8.56A11.51 11.51 0 0 0 23.5 12C23.5 5.65 18.35.5 12 .5z" />
            </svg>
            <span>{{ t('Windows (.exe) & Linux Releases', '下载 Windows (.exe) 与 Linux 版本') }}</span>
          </a>
        </article>

        <article class="choice">
          <div class="card-head">
            <span class="icon-badge" aria-hidden="true">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
                <circle cx="12" cy="12" r="10" />
                <line x1="2" y1="12" x2="22" y2="12" />
                <path d="M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10 15.3 15.3 0 0 1-4-10 15.3 15.3 0 0 1 4-10z" />
              </svg>
            </span>
            <h3>{{ t('Web Client', 'Web 网页端') }}</h3>
          </div>
          <p>{{ t(
            'Run MailIsle straight in any modern browser with zero installation — complete with dark mode, English & Chinese UI toggle, keyboard shortcuts, and drag-and-drop uploads.',
            '打开浏览器即可使用，无需安装——内置深浅双主题、中英文切换、桌面分栏阅读、拖拽整理、快捷键与剪贴板粘贴截图发附件。'
          ) }}</p>
          <div class="actions">
            <NuxtLink class="button primary" to="/app?demo=1">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                <polygon points="5 3 19 12 5 21 5 3" />
              </svg>
              <span>{{ t('Try Live Demo', '免注册体验') }}</span>
            </NuxtLink>
            <NuxtLink class="button" to="/app">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                <path d="M15 3h6v6" />
                <path d="M10 14 21 3" />
                <path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6" />
              </svg>
              <span>{{ t('Launch Web App', '进入网页版') }}</span>
            </NuxtLink>
          </div>
        </article>
      </div>
    </section>

    <section class="security-band wrap" aria-labelledby="security-title">
      <div class="download-head">
        <h2 id="security-title" class="section-title">{{ t('Built for privacy & mail reliability', '为隐私安全与发信可靠而生') }}</h2>
        <p>{{ t(
          'MailIsle is an authenticated application gateway — your email providers stay authoritative, and your credentials stay encrypted.',
          '信屿是经认证的邮件应用网关，而非替代原邮箱的 MX 服务器——原邮箱服务商始终掌握权威数据，你的所有凭据全程加密保管。'
        ) }}</p>
      </div>
      <div class="security-grid">
        <article class="security-card">
          <span class="icon-badge" aria-hidden="true">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
              <rect x="3" y="11" width="18" height="11" rx="2" ry="2" />
              <path d="M7 11V7a5 5 0 0 1 10 0v4" />
            </svg>
          </span>
          <h3>{{ t('AES-GCM Encrypted', 'AES-GCM 静态加密') }}</h3>
          <p>{{ t(
            'Mailbox app passwords and OAuth tokens are encrypted at rest with AES-GCM and are never returned to clients or written to logs.',
            '邮箱授权码与 OAuth 令牌以 AES-GCM（支持密钥轮换与外部 KMS 信封加密）静态存储，绝不回传客户端或写入日志。'
          ) }}</p>
        </article>
        <article class="security-card">
          <span class="icon-badge" aria-hidden="true">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
              <path d="M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94" />
              <path d="M9.9 4.24A9.12 9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19" />
              <line x1="1" y1="1" x2="23" y2="23" />
            </svg>
          </span>
          <h3>{{ t('Trackers Blocked', '默认拦截追踪') }}</h3>
          <p>{{ t(
            'Remote tracking pixels and executable scripts are stripped before rendering; load external images only when you choose to.',
            '渲染前自动净化危险脚本，支持按需加载外部远程图片，防止营销邮件追踪你的打开行为。'
          ) }}</p>
        </article>
        <article class="security-card">
          <span class="icon-badge" aria-hidden="true">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
              <line x1="22" y1="2" x2="11" y2="13" />
              <polygon points="22 2 15 22 11 13 2 9 22 2" />
            </svg>
          </span>
          <h3>{{ t('No Duplicate Sends', '杜绝重复发信') }}</h3>
          <p>{{ t(
            'SMTP delivery is treated as non-idempotent: ambiguous network drops never trigger blind auto-resends to your recipients.',
            '将 SMTP 投递视为非幂等操作：网络异常导致结果未明时绝不盲目重试，避免收件人收到重复邮件。'
          ) }}</p>
        </article>
        <article class="security-card">
          <span class="icon-badge" aria-hidden="true">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
              <polyline points="3 6 5 6 21 6" />
              <path d="M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6m3 0V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2" />
            </svg>
          </span>
          <h3>{{ t('Instant Data Control', '数据完全可控') }}</h3>
          <p>{{ t(
            'Clear cached bodies anytime or permanently delete your MailIsle account in one step without touching your external mailboxes.',
            '随时清理服务端缓存正文或一键彻底注销信屿账号，且不会改动你原邮箱里的任何一封邮件。'
          ) }}</p>
        </article>
      </div>
    </section>

    <section id="use" class="choices">
      <div class="wrap">
        <h2 class="section-title">{{ t('Official Cloud or Self-Hosted', '开箱即用的官方云，或私有自托管') }}</h2>
        <div class="choice-grid">
          <article id="self-host" class="choice">
            <div class="card-head">
              <span class="icon-badge" aria-hidden="true">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
                  <rect x="2" y="2" width="20" height="8" rx="2" />
                  <rect x="2" y="14" width="20" height="8" rx="2" />
                  <line x1="6" y1="6" x2="6.01" y2="6" />
                  <line x1="6" y1="18" x2="6.01" y2="18" />
                </svg>
              </span>
              <h3>{{ t('Self-Host with Docker', 'Docker 一键自托管') }}</h3>
            </div>
            <p>{{ t(
              'Keep AES-GCM encrypted mailbox tokens, caches, drafts, and rules entirely on your own infrastructure. MailIsle acts as an authenticated gateway — your existing providers keep handling MX/SMTP delivery.',
              '将加密后的邮箱令牌、本地缓存、草稿与自动规则完全留在你自己的服务器上。无需自建 MX 邮局，原有邮箱服务继续负责底层收发。'
            ) }}</p>
            <pre class="code-snippet"><code>git clone https://github.com/answerwisedev/MailIsle.git
cd MailIsle
cp deploy/.env.example deploy/.env
docker compose --env-file deploy/.env -f deploy/compose.yml -f deploy/compose.local.yml up -d</code></pre>
            <a class="button primary" href="https://github.com/answerwisedev/MailIsle" target="_blank" rel="noopener noreferrer">
              <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
                <path d="M12 .5C5.65.5.5 5.65.5 12c0 5.08 3.29 9.39 7.86 10.91.58.11.79-.25.79-.56 0-.28-.01-1.02-.02-2-3.2.7-3.88-1.54-3.88-1.54-.52-1.33-1.28-1.68-1.28-1.68-1.05-.72.08-.7.08-.7 1.16.08 1.77 1.19 1.77 1.19 1.03 1.77 2.71 1.26 3.37.96.1-.75.4-1.26.73-1.55-2.56-.29-5.25-1.28-5.25-5.7 0-1.26.45-2.29 1.19-3.1-.12-.29-.52-1.46.11-3.05 0 0 .97-.31 3.18 1.18a11.05 11.05 0 0 1 5.79 0c2.21-1.49 3.18-1.18 3.18-1.18.63 1.59.23 2.76.11 3.05.74.81 1.19 1.84 1.19 3.1 0 4.43-2.69 5.41-5.26 5.69.41.36.78 1.07.78 2.15 0 1.55-.01 2.8-.01 3.18 0 .31.21.68.8.56A11.51 11.51 0 0 0 23.5 12C23.5 5.65 18.35.5 12 .5z" />
              </svg>
              <span>{{ t('View Source on GitHub', '前往 GitHub 查看源码') }}</span>
            </a>
          </article>
          <article id="hosted" class="choice">
            <div class="card-head">
              <span class="icon-badge" aria-hidden="true">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
                  <path d="M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 1 1 0 9Z" />
                </svg>
              </span>
              <h3>{{ t('Official Cloud', '官方托管云') }}</h3>
            </div>
            <p>{{ t('Start immediately with free registration on ', '免费注册即可直接使用 ') }}<code>api.mailisle.com</code>{{ t(' — zero server maintenance required.', ' 官方节点，免去运维成本。') }}</p>
            <ul class="check-list">
              <li>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="20 6 9 17 4 12" /></svg>
                <span>{{ t('One-click Sign in with Google, Apple, or username/password', '支持 Google / Apple 快捷登录或账号密码注册') }}</span>
              </li>
              <li>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="20 6 9 17 4 12" /></svg>
                <span>{{ t('Interactive Gmail & Outlook OAuth2 + real-time IMAP IDLE', '支持 Gmail / Outlook OAuth2 授权与实时 IMAP IDLE 推送') }}</span>
              </li>
              <li>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="20 6 9 17 4 12" /></svg>
                <span>{{ t('Native APNs & FCM push notifications with zero ads', '原生 APNs / FCM 移动端推送提醒，全程零广告') }}</span>
              </li>
              <li>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="20 6 9 17 4 12" /></svg>
                <span>{{ t('Switch to your own self-hosted server URL anytime', '随时可在任意客户端无缝切换至自己的私有服务器') }}</span>
              </li>
            </ul>
            <div style="display:flex;flex-wrap:wrap;gap:10px;align-items:center;">
              <NuxtLink class="button primary" to="/app?demo=1">
                <span>{{ t('Try Live Demo (No Sign-Up)', '免注册在线体验') }}</span>
              </NuxtLink>
              <NuxtLink class="button" to="/app">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                  <path d="M15 3h4a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2h-4" />
                  <polyline points="10 17 15 12 10 7" />
                  <line x1="15" y1="12" x2="3" y2="12" />
                </svg>
                <span>{{ t('Sign Up or Sign In', '注册或登录') }}</span>
              </NuxtLink>
            </div>
            <div style="margin-top:16px;display:flex;flex-wrap:wrap;gap:10px;align-items:center;font-size:13px;">
              <a href="https://claude.ai/plugins/id/plugin_01HMhPvz1dtFa8X6GJ44GQ1r" target="_blank" rel="noopener noreferrer" style="color:var(--accent);font-weight:600;text-decoration:underline;">{{ t('Connect in Claude Directory ↗', '在 Claude 官方目录接入 ↗') }}</a>
              <span aria-hidden="true">·</span>
              <a href="https://glama.ai/mcp/connectors/com.mailisle.api/mail-isle" target="_blank" rel="noopener noreferrer" style="display:inline-flex;align-items:center;">
                <img src="https://glama.ai/mcp/connectors/com.mailisle.api/mail-isle/badges/score.svg" alt="MailIsle MCP connector on Glama" height="24" loading="lazy">
              </a>
            </div>
          </article>
        </div>
      </div>
    </section>
  </main>
</template>
