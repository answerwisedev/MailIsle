<script setup lang="ts">
const config = useRuntimeConfig()
const siteUrl = (config.public.siteUrl || 'https://mailisle.com').replace(/\/+$/, '')
const ogImage = `${siteUrl}/assets/desktop-light.jpg`

useSeoMeta({
  title: 'Open-Source Multi-Account Email Client & Self-Hostable Gateway',
  description: 'A calm, fast, open-source multi-account email client for IMAP, SMTP, JMAP, Gmail, and Outlook. Sync across iOS, macOS, Android, Windows, Linux, and Web — use the official cloud or self-host with Docker.',
  ogTitle: 'MailIsle · Open-Source Multi-Account Email Client',
  ogDescription: 'Unified inbox for IMAP, SMTP, JMAP, Gmail & Outlook with in-place HTML translation, attachments & subscriptions hubs, offline outbox, and 60-second Docker self-hosting.',
  ogType: 'website',
  ogUrl: `${siteUrl}/`,
  ogImage,
  twitterTitle: 'MailIsle · Open-Source Multi-Account Email Client',
  twitterDescription: 'Unified inbox for IMAP, JMAP, Gmail & Outlook across iOS, macOS, Android, Windows, Linux & Web. Apache-2.0 open source, zero ads.',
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
        <span class="eyebrow">Apache-2.0 Open Source · Zero Ads · Self-Hostable</span>
        <h1 id="headline">All your mailboxes.<br><em>One calm inbox.</em></h1>
        <p>
          Connect <strong>IMAP, SMTP, JMAP, Gmail, and Outlook</strong> in one fast workspace.
          Translate HTML emails in place, sync drafts and read state across every device, or deploy your own private gateway with Docker in 60 seconds.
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
            <span>Try Live Demo</span>
          </NuxtLink>
          <NuxtLink class="button" to="/app">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <circle cx="12" cy="12" r="10" />
              <line x1="2" y1="12" x2="22" y2="12" />
              <path d="M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10 15.3 15.3 0 0 1-4-10 15.3 15.3 0 0 1 4-10z" />
            </svg>
            <span>Open Web App</span>
          </NuxtLink>
          <a class="button" href="https://github.com/answerwisedev/MailIsle/releases/latest" target="_blank" rel="noopener noreferrer">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4" />
              <polyline points="7 10 12 15 17 10" />
              <line x1="12" y1="15" x2="12" y2="3" />
            </svg>
            <span>Desktop &amp; APK</span>
          </a>
        </div>
      </div>
      <figure class="preview">
        <div class="shot-frame">
          <picture>
            <source media="(prefers-color-scheme: dark)" srcset="/assets/desktop-dark.jpg">
            <img src="/assets/desktop-light.jpg" alt="MailIsle Desktop Unified Inbox workspace" width="1280" height="800" loading="eager">
          </picture>
        </div>
        <figcaption>MailIsle unified 3-pane desktop workspace (auto light &amp; dark theme).</figcaption>
      </figure>
    </section>

    <section class="provider-strip wrap" aria-label="Supported protocols and providers">
      <span class="provider-label">Works seamlessly with</span>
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
        iCloud Mail
      </span>
      <span class="provider-pill">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2" /></svg>
        Fastmail &amp; Stalwart (JMAP)
      </span>
      <span class="provider-pill">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="2" y="2" width="20" height="8" rx="2" /><rect x="2" y="14" width="20" height="8" rx="2" /><line x1="6" y1="6" x2="6.01" y2="6" /><line x1="6" y1="18" x2="6.01" y2="18" /></svg>
        Custom IMAP / SMTP
      </span>
      <span class="provider-pill">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z" /></svg>
        Google &amp; Apple Sign-In
      </span>
      <span class="provider-pill">
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="3" /><path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 1 1-4 0v-.09A1.65 1.65 0 0 0 9 19.4a1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 1 1 0-4h.09A1.65 1.65 0 0 0 4.6 9a1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33H9a1.65 1.65 0 0 0 1-1.51V3a2 2 0 1 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82V9c.26.604.852.997 1.51 1H21a2 2 0 1 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z" /></svg>
        Built-in Remote MCP
      </span>
    </section>

    <section id="features" class="features wrap" aria-label="Core Features">
      <article class="feature-card">
        <span class="icon-badge" aria-hidden="true">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <polyline points="22 12 16 12 14 15 10 15 8 12 2 12" />
            <path d="M5.45 5.11 2 12v6a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-6l-3.45-6.89A2 2 0 0 0 16.76 4H7.24a2 2 0 0 0-1.79 1.11z" />
          </svg>
        </span>
        <h2>Unified Multi-Account Inbox</h2>
        <p>Connect IMAP/SMTP, JMAP, Gmail, and Outlook (OAuth2 + PKCE) with MX auto-discovery. Slice mail by People, Updates, Unread, Starred, Attachments, Pinned, or Snoozed.</p>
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
        <h2>In-Place Translation &amp; AI</h2>
        <p>Translate HTML emails directly in place without breaking layout, buttons, or inline images. Generate on-demand summaries and reply drafts with zero content retention.</p>
      </article>

      <article class="feature-card">
        <span class="icon-badge" aria-hidden="true">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <path d="m21.44 11.05-9.19 9.19a6 6 0 0 1-8.49-8.49l8.57-8.57A4 4 0 1 1 18 8.84l-8.59 8.57a2 2 0 0 1-2.83-2.83l8.49-8.48" />
          </svg>
        </span>
        <h2>Attachments &amp; Subscriptions Hubs</h2>
        <p>Browse, preview PDFs, and download files across every mailbox from one Attachments Hub, and one-click RFC 8058 unsubscribe or bulk-clean newsletters in Subscriptions Hub.</p>
      </article>

      <article class="feature-card">
        <span class="icon-badge" aria-hidden="true">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z" />
            <path d="m9 12 2 2 4-4" />
          </svg>
        </span>
        <h2>Offline-First &amp; Safe SMTP Delivery</h2>
        <p>Read cached messages and search locally without a connection. Queue drafts in Offline Outbox with non-idempotent SMTP protection that never auto-resends ambiguous deliveries.</p>
      </article>

      <article class="feature-card">
        <span class="icon-badge" aria-hidden="true">
          <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2" />
          </svg>
        </span>
        <h2>Instant-Open &amp; Instant-Delete</h2>
        <p>Background body pre-warming on sync makes your very first open feel local, paired with 0ms optimistic delete/archive, hover &amp; neighbor prefetch, native desktop tray icons, and full keyboard triage (<code>J</code>/<code>K</code>/<code>E</code>/<code>S</code>/<code>P</code>/<code>B</code>/<code>T</code>/<code>?</code>).</p>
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
        <h2>Built-in Remote MCP Server</h2>
        <p>Connect ChatGPT, Claude, Gemini, Cursor, VS Code, Windsurf, Codex, n8n, or Dify to read, search, triage, and draft emails across all your mailboxes via scoped API tokens — zero mailbox passwords exposed and permanent delete always blocked.</p>
      </article>
    </section>

    <section class="mobile-showcase wrap" aria-label="Mobile experience">
      <div class="download-head">
        <h2 class="section-title">Native feel on phone &amp; desktop</h2>
        <p>Shared Flutter core across iOS, macOS, Android, Windows, and Linux — paired with a bilingual Nuxt 3 webmail client.</p>
      </div>
      <div class="mobile-strip">
        <figure class="mobile-card">
          <img src="/assets/mobile-light.jpg" alt="MailIsle Mobile Light Mode" width="460" height="920" loading="lazy">
          <figcaption>Mobile · Light</figcaption>
        </figure>
        <figure class="mobile-card">
          <img src="/assets/mobile-dark.jpg" alt="MailIsle Mobile Dark Mode" width="460" height="920" loading="lazy">
          <figcaption>Mobile · Dark</figcaption>
        </figure>
      </div>
    </section>

    <section id="download" class="downloads wrap" aria-labelledby="download-title">
      <div class="download-head">
        <h2 id="download-title" class="section-title">Download MailIsle</h2>
        <p>Connect to the official cloud (<code>api.mailisle.com</code>) or point any client at your own self-hosted server.</p>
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
          <p>Native APNs push alerts, macOS desktop notification banners, Dock badge, Sign in with Apple, and swipe triage. Available on the App Store or via Homebrew: <code>brew install --cask answerwisedev/tap/mailisle</code>.</p>
          <a class="button primary" href="https://apps.apple.com/app/id6846308443" target="_blank" rel="noopener noreferrer">
            <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
              <path d="M16.365 1.43c0 1.14-.493 2.27-1.177 3.08-.744.9-1.99 1.57-2.987 1.57-.12 0-.23-.02-.3-.03-.01-.06-.04-.22-.04-.39 0-1.15.572-2.27 1.206-2.98.804-.94 2.142-1.64 3.248-1.68.03.13.05.28.05.43zm4.565 15.71c-.03.07-.463 1.58-1.518 3.12-.945 1.34-1.94 2.71-3.43 2.71-1.517 0-1.9-.88-3.63-.88-1.698 0-2.302.91-3.67.91-1.377 0-2.332-1.26-3.428-2.8-1.287-1.82-2.323-4.63-2.323-7.28 0-4.28 2.797-6.55 5.552-6.55 1.448 0 2.675.95 3.6.95.865 0 2.222-1.01 3.902-1.01.613 0 2.886.06 4.374 2.19-.13.09-2.383 1.37-2.383 4.19 0 3.26 2.854 4.42 2.955 4.45z" />
            </svg>
            <span>Download on App Store</span>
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
          <p>Live on Google Play with native FCM push alerts, Material 3 adaptive UI, local PDF preview, and swipe-to-archive with Undo. Signed APKs are also published on GitHub Releases.</p>
          <div class="actions">
            <a class="button primary" href="https://play.google.com/store/apps/details?id=ac.answer.mailisle" target="_blank" rel="noopener noreferrer">
              <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
                <path d="M3.609 1.814L13.792 12 3.61 22.186a.996.996 0 0 1-.61-.92V2.734a1 1 0 0 1 .609-.92zm10.89 10.893l2.302 2.302-10.937 6.333 8.635-8.635zm3.199-3.198l2.807 1.626a1 1 0 0 1 0 1.73l-2.808 1.626L15.206 12l2.492-2.491zM5.864 2.658L16.8 8.99l-2.302 2.302-8.634-8.634z" />
              </svg>
              <span>Get it on Google Play</span>
            </a>
            <a class="button" href="https://github.com/answerwisedev/MailIsle/releases/latest" target="_blank" rel="noopener noreferrer">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4" />
                <polyline points="7 10 12 15 17 10" />
                <line x1="12" y1="15" x2="12" y2="3" />
              </svg>
              <span>Signed APK</span>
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
          <p>Native desktop builds with draggable 3-pane split view, full keyboard triage, system notifications, and local SQLite cache. Grab the <strong>Windows Installer (.exe)</strong>, portable <code>.zip</code>, or Linux <code>.tar.gz</code> from GitHub Releases.</p>
          <a class="button" href="https://github.com/answerwisedev/MailIsle/releases/latest" target="_blank" rel="noopener noreferrer">
            <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
              <path d="M12 .5C5.65.5.5 5.65.5 12c0 5.08 3.29 9.39 7.86 10.91.58.11.79-.25.79-.56 0-.28-.01-1.02-.02-2-3.2.7-3.88-1.54-3.88-1.54-.52-1.33-1.28-1.68-1.28-1.68-1.05-.72.08-.7.08-.7 1.16.08 1.77 1.19 1.77 1.19 1.03 1.77 2.71 1.26 3.37.96.1-.75.4-1.26.73-1.55-2.56-.29-5.25-1.28-5.25-5.7 0-1.26.45-2.29 1.19-3.1-.12-.29-.52-1.46.11-3.05 0 0 .97-.31 3.18 1.18a11.05 11.05 0 0 1 5.79 0c2.21-1.49 3.18-1.18 3.18-1.18.63 1.59.23 2.76.11 3.05.74.81 1.19 1.84 1.19 3.1 0 4.43-2.69 5.41-5.26 5.69.41.36.78 1.07.78 2.15 0 1.55-.01 2.8-.01 3.18 0 .31.21.68.8.56A11.51 11.51 0 0 0 23.5 12C23.5 5.65 18.35.5 12 .5z" />
            </svg>
            <span>Windows (.exe) &amp; Linux Releases</span>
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
            <h3>Web Client</h3>
          </div>
          <p>Run MailIsle straight in any modern browser with zero installation — complete with dark mode, English &amp; Chinese UI toggle, keyboard shortcuts, and drag-and-drop uploads.</p>
          <NuxtLink class="button primary" to="/app?demo=1">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <polygon points="5 3 19 12 5 21 5 3" />
            </svg>
            <span>Try Live Demo</span>
          </NuxtLink>
          <NuxtLink class="button" to="/app">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
              <path d="M15 3h6v6" />
              <path d="M10 14 21 3" />
              <path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6" />
            </svg>
            <span>Launch Web App</span>
          </NuxtLink>
        </article>
      </div>
    </section>

    <section class="security-band wrap" aria-labelledby="security-title">
      <div class="download-head">
        <h2 id="security-title" class="section-title">Built for privacy &amp; mail reliability</h2>
        <p>MailIsle is an authenticated application gateway — your email providers stay authoritative, and your credentials stay encrypted.</p>
      </div>
      <div class="security-grid">
        <article class="security-card">
          <span class="icon-badge" aria-hidden="true">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
              <rect x="3" y="11" width="18" height="11" rx="2" ry="2" />
              <path d="M7 11V7a5 5 0 0 1 10 0v4" />
            </svg>
          </span>
          <h3>AES-GCM Encrypted</h3>
          <p>Mailbox app passwords and OAuth tokens are encrypted at rest with AES-GCM and are never returned to clients or written to logs.</p>
        </article>
        <article class="security-card">
          <span class="icon-badge" aria-hidden="true">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
              <path d="M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94" />
              <path d="M9.9 4.24A9.12 9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19" />
              <line x1="1" y1="1" x2="23" y2="23" />
            </svg>
          </span>
          <h3>Trackers Blocked</h3>
          <p>Remote tracking pixels and executable scripts are stripped before rendering; load external images only when you choose to.</p>
        </article>
        <article class="security-card">
          <span class="icon-badge" aria-hidden="true">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
              <line x1="22" y1="2" x2="11" y2="13" />
              <polygon points="22 2 15 22 11 13 2 9 22 2" />
            </svg>
          </span>
          <h3>No Duplicate Sends</h3>
          <p>SMTP delivery is treated as non-idempotent: ambiguous network drops never trigger blind auto-resends to your recipients.</p>
        </article>
        <article class="security-card">
          <span class="icon-badge" aria-hidden="true">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
              <polyline points="3 6 5 6 21 6" />
              <path d="M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6m3 0V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2" />
            </svg>
          </span>
          <h3>Instant Data Control</h3>
          <p>Clear cached bodies anytime or permanently delete your MailIsle account in one step without touching your external mailboxes.</p>
        </article>
      </div>
    </section>

    <section id="use" class="choices">
      <div class="wrap">
        <h2 class="section-title">Official Cloud or Self-Hosted</h2>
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
              <h3>Self-Host with Docker</h3>
            </div>
            <p>Keep AES-GCM encrypted mailbox tokens, caches, drafts, and rules entirely on your own infrastructure. MailIsle acts as an authenticated gateway — your existing providers keep handling MX/SMTP delivery.</p>
            <pre class="code-snippet"><code>git clone https://github.com/answerwisedev/MailIsle.git
cd MailIsle
cp deploy/.env.example deploy/.env
docker compose --env-file deploy/.env -f deploy/compose.yml -f deploy/compose.local.yml up -d</code></pre>
            <a class="button primary" href="https://github.com/answerwisedev/MailIsle" target="_blank" rel="noopener noreferrer">
              <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
                <path d="M12 .5C5.65.5.5 5.65.5 12c0 5.08 3.29 9.39 7.86 10.91.58.11.79-.25.79-.56 0-.28-.01-1.02-.02-2-3.2.7-3.88-1.54-3.88-1.54-.52-1.33-1.28-1.68-1.28-1.68-1.05-.72.08-.7.08-.7 1.16.08 1.77 1.19 1.77 1.19 1.03 1.77 2.71 1.26 3.37.96.1-.75.4-1.26.73-1.55-2.56-.29-5.25-1.28-5.25-5.7 0-1.26.45-2.29 1.19-3.1-.12-.29-.52-1.46.11-3.05 0 0 .97-.31 3.18 1.18a11.05 11.05 0 0 1 5.79 0c2.21-1.49 3.18-1.18 3.18-1.18.63 1.59.23 2.76.11 3.05.74.81 1.19 1.84 1.19 3.1 0 4.43-2.69 5.41-5.26 5.69.41.36.78 1.07.78 2.15 0 1.55-.01 2.8-.01 3.18 0 .31.21.68.8.56A11.51 11.51 0 0 0 23.5 12C23.5 5.65 18.35.5 12 .5z" />
              </svg>
              <span>View Source on GitHub</span>
            </a>
          </article>
          <article id="hosted" class="choice">
            <div class="card-head">
              <span class="icon-badge" aria-hidden="true">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
                  <path d="M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 1 1 0 9Z" />
                </svg>
              </span>
              <h3>Official Cloud</h3>
            </div>
            <p>Start immediately with free registration on <code>api.mailisle.com</code> — zero server maintenance required.</p>
            <ul class="check-list">
              <li>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="20 6 9 17 4 12" /></svg>
                <span>One-click Sign in with Google, Apple, or username/password</span>
              </li>
              <li>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="20 6 9 17 4 12" /></svg>
                <span>Interactive Gmail &amp; Outlook OAuth2 + real-time IMAP IDLE</span>
              </li>
              <li>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="20 6 9 17 4 12" /></svg>
                <span>Native APNs &amp; FCM push notifications with zero ads</span>
              </li>
              <li>
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><polyline points="20 6 9 17 4 12" /></svg>
                <span>Switch to your own self-hosted server URL anytime</span>
              </li>
            </ul>
            <div style="display:flex;flex-wrap:wrap;gap:10px;align-items:center;">
              <NuxtLink class="button primary" to="/app?demo=1">
                <span>Try Live Demo (No Sign-Up)</span>
              </NuxtLink>
              <NuxtLink class="button" to="/app">
                <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">
                  <path d="M15 3h4a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2h-4" />
                  <polyline points="10 17 15 12 10 7" />
                  <line x1="15" y1="12" x2="3" y2="12" />
                </svg>
                <span>Sign Up or Sign In</span>
              </NuxtLink>
            </div>
            <div style="margin-top:16px;display:flex;flex-wrap:wrap;gap:10px;align-items:center;font-size:13px;">
              <a href="https://claude.ai/plugins/id/plugin_01HMhPvz1dtFa8X6GJ44GQ1r" target="_blank" rel="noopener noreferrer" style="color:var(--accent);font-weight:600;text-decoration:underline;">Connect in Claude Directory ↗</a>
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
