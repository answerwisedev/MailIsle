<script setup lang="ts">
const config = useRuntimeConfig()
const siteUrl = (config.public.siteUrl || 'https://mailisle.com').replace(/\/+$/, '')

useSeoMeta({
  title: 'Terms of Service / 服务条款',
  description: 'MailIsle (信屿) Terms of Service covering the official cloud service, multi-platform apps, acceptable use, and open-source self-hosting.',
  ogTitle: 'Terms of Service · MailIsle / 信屿',
  ogUrl: `${siteUrl}/terms`
})

useHead({
  link: [{ rel: 'canonical', href: `${siteUrl}/terms` }]
})
</script>

<template>
  <main id="main" class="privacy wrap">
    <h1>Terms of Service · 服务条款</h1>
    <p class="lead">
      Effective Date / 生效日期: December 12, 2026 · Contact / 联系邮箱:
      <a href="mailto:feedback@answer.ac.cn">feedback@answer.ac.cn</a>
    </p>

    <section>
      <h2>1. Service Description / 服务说明</h2>
      <p>
        MailIsle (信屿) is an email client and synchronization gateway that connects to your existing third-party or self-hosted email providers (such as Gmail, Outlook, iCloud, QQ Mail, Fastmail, Zoho, or custom IMAP/SMTP/JMAP servers). MailIsle does not operate an SMTP/MX mailbox hosting service on its own.
      </p>
      <p>
        信屿是一款多邮箱聚合客户端与同步网关，用于连接你已有的第三方或自建邮箱，本身不替代外部邮件服务商的邮箱托管服务。
      </p>
    </section>

    <section>
      <h2>2. Your Account &amp; Acceptable Use / 账户与合规使用</h2>
      <p>
        You are responsible for safeguarding your MailIsle password and the credentials of mailboxes you connect. You agree not to use MailIsle to send spam, phishing, malware, or unlawful content, or to probe or disrupt the service or upstream mail providers.
      </p>
      <p>
        请妥善保管你的信屿账户密码与邮箱授权凭据，不得利用本服务发送垃圾邮件、钓鱼信息、恶意内容或进行任何违反适用法律法规的行为。
      </p>
    </section>

    <section>
      <h2>3. Third-Party Mail Providers / 第三方邮箱服务商</h2>
      <p>
        Availability, storage quotas, spam filtering, and delivery guarantees of your mailboxes are governed by your respective email providers. MailIsle treats SMTP delivery as non-idempotent and will never automatically resend an ambiguous delivery without your action.
      </p>
      <p>
        邮件的最终投递、配额与反垃圾策略由你所连接的邮箱服务商决定；对于状态不明确的发信请求，信屿不会擅自自动重发。
      </p>
    </section>

    <section>
      <h2>4. Account Termination &amp; Self-Hosting / 终止与自托管</h2>
      <p>
        You may delete your official MailIsle account at any time in the app or switch to your own self-hosted MailIsle server using our open-source codebase. We may suspend accounts that abuse the official gateway or violate these terms.
      </p>
      <p>
        你可随时在应用内注销官方账户或切换至自行部署的开源后端。若发现滥用官方服务或违反本条款的行为，我们保留暂停或终止服务的权利。
      </p>
    </section>

    <section>
      <h2>5. Disclaimer / 免责声明</h2>
      <p>
        The service is provided "as is" without warranties of any kind to the maximum extent permitted by applicable law. Please maintain backups of critical messages directly with your email provider.
      </p>
      <p>
        在适用法律允许的最大范围内，本服务按“现状”提供。重要邮件请同时保留在原邮箱服务商或做好本地归档备份。
      </p>
    </section>
  </main>
</template>
