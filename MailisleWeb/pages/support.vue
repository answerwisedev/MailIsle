<script setup lang="ts">
const config = useRuntimeConfig()
const siteUrl = (config.public.siteUrl || 'https://mailisle.com').replace(/\/+$/, '')

useSeoMeta({
  title: 'Support & Account Deletion / 支持与账号注销',
  description: 'Get help with MailIsle (信屿), troubleshoot IMAP/SMTP & push notifications, or learn how to permanently delete your MailIsle account and data.',
  ogTitle: 'Support · MailIsle / 信屿',
  ogUrl: `${siteUrl}/support`
})

useHead({
  link: [{ rel: 'canonical', href: `${siteUrl}/support` }]
})
</script>

<template>
  <main id="main" class="privacy wrap">
    <h1>Support &amp; Help · 技术支持</h1>
    <p class="lead">
      Need help with MailIsle on iOS, macOS, Android, HarmonyOS, or Web? Reach us anytime at
      <a href="mailto:support@mailisle.com">support@mailisle.com</a>
      or open an issue on
      <a href="https://github.com/answerwisedev/MailIsle/issues" target="_blank" rel="noopener noreferrer">GitHub Issues</a>.
    </p>

    <section>
      <h2>Connecting Mailboxes / 连接邮箱常见问题</h2>
      <p>
        <strong>Gmail / iCloud / QQ / 163 / Fastmail:</strong> Most providers require an <em>App Password</em> (应用专用密码 / 授权码) when connecting over IMAP/SMTP. Enable IMAP in your email provider's web settings, generate an app password, and enter it in MailIsle's "Add Mailbox" dialog.
      </p>
      <p>
        <strong>Self-Hosted Gateway / 切换自托管服务器:</strong> On the sign-in screen, tap <em>Server Address / 服务地址</em> and enter your own HTTPS MailIsle server URL. Tap <em>Restore Default</em> anytime to return to the official cloud service (<code>https://api.mailisle.com</code>).
      </p>
    </section>

    <section id="delete-account">
      <h2>Delete Your Account &amp; Data / 永久注销账户与删除数据</h2>
      <p>
        You can permanently delete your MailIsle account and all associated cloud data immediately from any MailIsle app (iOS, macOS, Android, HarmonyOS, or Web):
      </p>
      <p>
        1. Open MailIsle and sign in to your account.<br>
        2. In the apps, open <strong>Settings (设置)</strong>, scroll to the bottom and tap <strong>Delete Account (注销账户)</strong>. On the web, open <strong>Account Security (账户安全)</strong>.<br>
        3. Confirm with your MailIsle password, or verify with Apple or Google if you sign in that way.<br>
        4. Click <strong>Delete Permanently (确认永久注销)</strong>.
      </p>
      <p>
        <strong>What gets deleted immediately:</strong> Your MailIsle account record, all active sessions, connected mailbox credentials and OAuth tokens, synced drafts and attachments, cached email headers/bodies, labels, automation rules, templates, push tokens, and custom webhooks. Messages stored on your external email providers (Gmail, Outlook, etc.) are never modified or deleted. Encrypted server disaster-recovery backups rotate out within 14 days.
      </p>
      <p>
        If you cannot sign in and want us to manually process a deletion request, email
        <a href="mailto:support@mailisle.com">support@mailisle.com</a>
        with your MailIsle username.
      </p>
    </section>

    <section>
      <h2>Links / 相关链接</h2>
      <p>
        <NuxtLink to="/privacy">Privacy Policy / 隐私政策</NuxtLink> ·
        <NuxtLink to="/terms">Terms of Service / 服务条款</NuxtLink> ·
        <NuxtLink to="/app">Open MailIsle Web App</NuxtLink>
      </p>
    </section>
  </main>
</template>
