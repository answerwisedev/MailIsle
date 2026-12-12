<script setup lang="ts">
const config = useRuntimeConfig()
const siteUrl = (config.public.siteUrl || 'https://mailisle.com').replace(/\/+$/, '')

useSeoMeta({
  title: 'Privacy Policy / 隐私与数据',
  description: 'MailIsle (信屿) Privacy Policy: how we handle account credentials, encrypted mail tokens, local caches, push notifications, Google API Limited Use, and account deletion.',
  ogTitle: 'Privacy Policy · MailIsle / 信屿',
  ogUrl: `${siteUrl}/privacy`
})

useHead({
  link: [{ rel: 'canonical', href: `${siteUrl}/privacy` }]
})
</script>

<template>
  <main id="main" class="privacy wrap">
    <h1>Privacy Policy · 隐私与数据</h1>
    <p class="lead">
      Effective Date / 生效日期: December 12, 2026 · Operator / 运营方: Hefei Answer Zhiqi Network Technology Co., Ltd. (MailIsle) · Contact / 联系邮箱:
      <a href="mailto:feedback@answer.ac.cn">feedback@answer.ac.cn</a>
    </p>

    <section>
      <h2>1. Scope &amp; Official vs. Self-Hosted / 适用范围</h2>
      <p>
        This Privacy Policy applies to the MailIsle website (<code>mailisle.com</code>), official cloud gateway (<code>api.mailisle.com</code>), and official MailIsle apps for iOS, macOS, Android, HarmonyOS, and Web.
        If you connect the MailIsle app to your own self-hosted server, your data is governed solely by your server operator and never sent to MailIsle's official servers.
      </p>
      <p>
        本隐私政策适用于信屿官网（<code>mailisle.com</code>）、官方云服务（<code>api.mailisle.com</code>）及 iOS、macOS、Android、HarmonyOS 与 Web 官方客户端。若你在登录时切换至自托管实例，你的数据仅保存在你自己的服务器中，不会上传至信屿官方服务器。
      </p>
    </section>

    <section>
      <h2>2. Data We Process / 我们处理的数据</h2>
      <p>
        <strong>Account Information:</strong> Your chosen username and a one-way salted password hash (BCrypt) used to authenticate your MailIsle account across your devices.
      </p>
      <p>
        <strong>Connected Mailbox Data:</strong> When you connect an email account (IMAP/SMTP, JMAP, or OAuth), MailIsle processes mailbox headers, message bodies, attachments, folders, read/star/archive status, drafts, labels, rules, and templates to display, search, sync, and send mail on your behalf. Mailbox credentials and OAuth tokens are encrypted at rest on the gateway server and are never logged or returned to clients in plaintext.
      </p>
      <p>
        <strong>Push Notification Tokens:</strong> If you enable background push notifications, we store your device push token (APNs / FCM / Huawei Push Kit) or user-configured webhook URL in encrypted form solely to deliver new-mail alerts. You can disable preview text or unregister push at any time in Settings.
      </p>
      <p>
        <strong>Local Device Cache:</strong> Clients store a local SQLite cache of recent headers and bodies on your device to enable fast startup and offline reading. Signing out or deleting your account clears local data.
      </p>
      <p>
        <strong>中文摘要：</strong>当你注册并连接邮箱后，信屿会加密保存邮箱凭据与授权令牌（仅用于代你同步与收发邮件，不记入日志、不向第三方出售或用于广告画像），并在服务端与本地加密或私有存储中保留必要的邮件缓存、草稿与推送设备标识。
      </p>
    </section>

    <section>
      <h2>3. Google API Services User Data Policy (Limited Use) / Google 邮箱权限声明</h2>
      <p>
        MailIsle's use and transfer to any other app of information received from Google APIs will adhere to the
        <a href="https://developers.google.com/terms/api-services-user-data-policy" target="_blank" rel="noopener noreferrer">Google API Services User Data Policy</a>,
        including the Limited Use requirements. We do not use Gmail data for advertising, do not sell user data, and do not use email content to train AI/ML models.
      </p>
      <p>
        连接 Gmail 时，邮件权限由你在 Google 授权页面主动授予，信屿严格遵守 Google API 服务用户数据政策及 Limited Use 要求，绝不将邮件数据用于广告或 AI 模型训练。
      </p>
    </section>

    <section>
      <h2>4. Data Retention, Revocation &amp; Account Deletion / 数据保留与账号注销</h2>
      <p>
        You may remove any connected mailbox at any time inside Settings to immediately purge its encrypted credentials, OAuth grants, drafts, and cached emails from the gateway (messages on your upstream mail provider remain untouched).
      </p>
      <p>
        You may permanently delete your entire MailIsle account and all associated cloud data directly inside the app via
        <strong>Settings → Delete Account</strong> (or see step-by-step instructions on our
        <NuxtLink to="/support#delete-account">Support &amp; Account Deletion page</NuxtLink>).
        Encrypted disaster-recovery backups rotate out automatically within 14 days.
      </p>
      <p>
        你可随时在应用内「设置 → 移除邮箱连接」清理单个邮箱缓存与授权，或通过「设置 → 注销账户」立即永久删除你的信屿账号及全部云端数据（详见<NuxtLink to="/support#delete-account">账号注销指南</NuxtLink>）。加密容灾备份将在 14 天内自动滚动清除。
      </p>
    </section>

    <section>
      <h2>5. Contact Us / 联系我们</h2>
      <p>
        For privacy inquiries, data export, or deletion requests, please email
        <a href="mailto:feedback@answer.ac.cn">feedback@answer.ac.cn</a>.
      </p>
    </section>
  </main>
</template>
