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
        softwareVersion: '1.0.0',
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
          <a class="button primary" href="https://apps.apple.com/app/id6846308443" target="_blank" rel="noopener noreferrer">App Store (iOS &amp; macOS)</a>
          <a class="button primary" href="https://play.google.com/store/apps/details?id=ac.answer.mailisle" target="_blank" rel="noopener noreferrer">Google Play (Android)</a>
          <NuxtLink class="button" to="/app">Open Web App</NuxtLink>
          <a class="button" href="https://github.com/answerwisedev/MailIsle/releases/latest" target="_blank" rel="noopener noreferrer">Desktop &amp; APK</a>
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

    <section id="features" class="features wrap" aria-label="Core Features">
      <article>
        <h2>Unified Multi-Account Inbox</h2>
        <p>Connect IMAP/SMTP, JMAP, Gmail, and Outlook (OAuth2 + PKCE) with MX auto-discovery. Slice mail by People, Updates, Unread, Starred, Attachments, Pinned, or Snoozed.</p>
      </article>
      <article>
        <h2>In-Place Translation &amp; AI</h2>
        <p>Translate HTML emails directly in place without breaking layout, buttons, or inline images. Generate on-demand summaries and reply drafts with zero content retention.</p>
      </article>
      <article>
        <h2>Attachments &amp; Subscriptions Hubs</h2>
        <p>Browse and download files across every mailbox from a single Attachments Hub, and one-click RFC 8058 unsubscribe or bulk-clean newsletters in Subscriptions Hub.</p>
      </article>
      <article>
        <h2>Offline-First &amp; Safe SMTP Delivery</h2>
        <p>Read cached messages and search locally without a connection. Queue drafts in Offline Outbox with non-idempotent SMTP protection that never auto-resends ambiguous deliveries.</p>
      </article>
      <article>
        <h2>Desktop-Class Speed</h2>
        <p>Full keyboard navigation (<code>J</code>/<code>K</code>/<code>E</code>/<code>S</code>/<code>P</code>/<code>B</code>/<code>T</code>/<code>?</code>), hover quick actions, right-click menus, draggable 3-pane split layout, and 5-second Undo Send.</p>
      </article>
      <article>
        <h2>Cross-Device Continuity</h2>
        <p>Sign in once to sync connected mailboxes, drafts and attachments, colored labels, filter rules, templates, and native push notifications across mobile, desktop, and web.</p>
      </article>
    </section>

    <section class="mobile-showcase wrap" aria-label="Mobile experience">
      <div class="download-head">
        <h2 class="section-title">Native feel on phone &amp; desktop</h2>
        <p>Shared Flutter core across iOS, macOS, Android, Windows, and Linux — paired with a Nuxt 3 webmail client.</p>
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
          <h3>iOS &amp; macOS</h3>
          <p>Native APNs push alerts, macOS desktop notification banners, Dock badge, and swipe triage. Live on the App Store or via Homebrew: <code>brew install --cask answerwisedev/tap/mailisle</code>.</p>
          <a class="button primary" href="https://apps.apple.com/app/id6846308443" target="_blank" rel="noopener noreferrer">Download on App Store</a>
        </article>
        <article class="choice">
          <h3>Android</h3>
          <p>Live on Google Play with native FCM push alerts, Material 3 adaptive UI, and swipe-to-archive with Undo. Signed APKs are also available on GitHub Releases.</p>
          <div class="actions">
            <a class="button primary" href="https://play.google.com/store/apps/details?id=ac.answer.mailisle" target="_blank" rel="noopener noreferrer">Get it on Google Play</a>
            <a class="button" href="https://github.com/answerwisedev/MailIsle/releases/latest" target="_blank" rel="noopener noreferrer">APK &amp; Desktop</a>
          </div>
        </article>
        <article class="choice">
          <h3>Web Client</h3>
          <p>Run MailIsle straight in any modern browser with zero installation — complete with dark mode, shortcuts, and drag-and-drop uploads.</p>
          <NuxtLink class="button" to="/app">Launch Web App</NuxtLink>
        </article>
      </div>
    </section>

    <section id="use" class="choices">
      <div class="wrap">
        <h2 class="section-title">Official Cloud or Self-Hosted</h2>
        <div class="choice-grid">
          <article id="self-host" class="choice">
            <h3>Self-Host with Docker</h3>
            <p>Keep AES-GCM encrypted mailbox tokens, caches, drafts, and rules entirely on your own infrastructure. MailIsle acts as an authenticated gateway — your existing providers keep handling MX/SMTP delivery.</p>
            <pre class="code-snippet"><code>git clone https://github.com/answerwisedev/MailIsle.git
cd MailIsle
cp deploy/.env.example deploy/.env
docker compose --env-file deploy/.env -f deploy/compose.yml -f deploy/compose.local.yml up -d</code></pre>
            <a class="button primary" href="https://github.com/answerwisedev/MailIsle" target="_blank" rel="noopener noreferrer">View Source on GitHub</a>
          </article>
          <article id="hosted" class="choice">
            <h3>Official Cloud</h3>
            <p>Start immediately with free registration on <code>api.mailisle.com</code>. Includes interactive Gmail &amp; Outlook OAuth2, real-time IMAP IDLE, native APNs/FCM push notifications, zero ads, and instant in-app account deletion.</p>
            <NuxtLink class="button" to="/app">Sign Up or Sign In</NuxtLink>
          </article>
        </div>
      </div>
    </section>
  </main>
</template>
