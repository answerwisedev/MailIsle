<script setup lang="ts">
const config = useRuntimeConfig()
const siteUrl = (config.public.siteUrl || 'https://mailisle.com').replace(/\/+$/, '')

useSeoMeta({
  title: '多个邮箱，一个收件箱',
  description: '信屿 MailIsle 是可自托管的邮件客户端。把多个邮箱的往来按联系人整理，在手机和电脑上继续读信和写信。',
  ogTitle: '信屿 MailIsle · 多个邮箱，一个收件箱',
  ogDescription: '信屿 MailIsle 是可自托管的邮件客户端。把多个邮箱的往来按联系人整理，在手机和电脑上继续读信和写信。',
  ogType: 'website',
  ogUrl: `${siteUrl}/`
})

useHead({
  link: [{ rel: 'canonical', href: `${siteUrl}/` }],
  script: [
    {
      type: 'application/ld+json',
      innerHTML: JSON.stringify({
        '@context': 'https://schema.org',
        '@type': 'SoftwareApplication',
        name: '信屿 MailIsle',
        applicationCategory: 'CommunicationApplication',
        operatingSystem: 'Web, Android, iOS, macOS, Windows, Linux, HarmonyOS',
        url: `${siteUrl}/`,
        description: '可自托管的多邮箱聚合邮件客户端，按联系人整理往来邮件并支持跨设备草稿同步。'
      })
    }
  ]
})
</script>

<template>
  <main id="main">
    <section class="hero wrap" aria-labelledby="headline">
      <div class="hero-copy">
        <h1 id="headline">多个邮箱，<br><em>一个收件箱。</em></h1>
        <p>把工作与生活里的邮件按联系人整理。先看未读，需要时再加载历史。在手机和电脑之间继续同一封草稿。</p>
        <div class="actions">
          <a class="button primary" href="https://apps.apple.com/app/id6846308443" target="_blank" rel="noopener noreferrer">App Store 下载 (iOS / macOS)</a>
          <NuxtLink class="button" to="/app">进入 Web 版</NuxtLink>
          <NuxtLink class="button" to="/#download">更多平台</NuxtLink>
        </div>
      </div>
      <figure class="preview">
        <div class="window">
          <div class="window-head">
            <img src="/assets/mailisle.png" alt="" width="24" height="24">
            <span>信屿</span>
            <span class="window-mode">全部邮箱</span>
          </div>
          <div class="inbox">
            <div class="inbox-list">
              <strong>对话</strong>
              <div class="contact active">
                <span class="avatar forest">林</span>
                <span>林一<span class="snippet">周四的展览安排</span></span>
                <i aria-label="未读" />
              </div>
              <div class="contact">
                <span class="avatar stone">程</span>
                <span>程宁<span class="snippet">行程已确认</span></span>
              </div>
              <div class="contact">
                <span class="avatar clay">周</span>
                <span>周然<span class="snippet">发你一份草图</span></span>
              </div>
            </div>
            <div class="thread">
              <div class="thread-head">
                <strong>林一</strong>
                <span>周四的展览安排</span>
              </div>
              <span class="day">今天</span>
              <div class="message incoming">我把展览时间整理好了，周四下午两点见。</div>
              <div class="message outgoing">收到，到时见。</div>
              <div class="composer">写邮件…</div>
            </div>
          </div>
        </div>
        <figcaption>界面示意，内容为虚构邮件。</figcaption>
      </figure>
    </section>

    <section class="features wrap" aria-label="常用功能">
      <article>
        <h2>按联系人阅读</h2>
        <p>同一个人的往来集中在一个对话。首屏先显示未读，往上翻可以逐页查看历史。</p>
      </article>
      <article>
        <h2>跨邮箱找信</h2>
        <p>按主题、联系人、附件名和日期搜索收件与已发邮件，点击结果定位原信。</p>
      </article>
      <article>
        <h2>跨设备续写</h2>
        <p>在同一个实例登录，草稿正文和附件同步后可在另一台设备接着写。</p>
      </article>
    </section>

    <section id="download" class="downloads wrap" aria-labelledby="download-title">
      <div class="download-head">
        <h2 id="download-title" class="section-title">下载客户端</h2>
        <p>支持官方云服务与自托管服务器随时切换，零广告、零第三方追踪。</p>
      </div>
      <div class="download-grid">
        <article class="choice">
          <h3>iOS &amp; macOS</h3>
          <p>原生 APNs 推送、macOS 桌面通知横幅与 Dock 未读角标，已在 Apple App Store 正式上架。</p>
          <a class="button primary" href="https://apps.apple.com/app/id6846308443" target="_blank" rel="noopener noreferrer">前往 App Store 下载</a>
        </article>
        <article class="choice">
          <h3>Android / Windows / Linux</h3>
          <p>提供已签名的 Android APK（内置 FCM 推送）、Windows 与 Linux 桌面安装包及服务端 JAR。</p>
          <a class="button" href="https://github.com/answerwisedev/MailIsle/releases/latest" target="_blank" rel="noopener noreferrer">GitHub Releases 下载</a>
        </article>
        <article class="choice">
          <h3>Web 网页客户端</h3>
          <p>无需安装，在任意现代浏览器打开即用，与手机和桌面端实时同步草稿与已读状态。</p>
          <NuxtLink class="button" to="/app">打开 Web 版</NuxtLink>
        </article>
      </div>
    </section>

    <section id="use" class="choices">
      <div class="wrap">
        <h2 class="section-title">选择使用方式</h2>
        <div class="choice-grid">
          <article id="self-host" class="choice">
            <h3>自托管</h3>
            <p>在自己的服务器运行客户端和邮件网关，管理邮箱凭据、邮件缓存、草稿和备份。可以连接现有 IMAP/SMTP 邮箱，OAuth 由实例运营者配置。</p>
            <a class="button primary" href="https://github.com/answerwisedev/MailIsle" target="_blank" rel="noopener noreferrer">查看源码与部署文档</a>
          </article>
          <article id="hosted" class="choice">
            <h3>官方云服务 / Official Cloud</h3>
            <p>免费注册 MailIsle 官方云服务即可直接连接你的现有邮箱，跨 iOS、macOS、Android、HarmonyOS 与 Web 自动同步草稿与新邮件通知；随时也可在登录页切换至自托管服务器。</p>
            <NuxtLink class="button" to="/app">注册或登录 Web 版</NuxtLink>
          </article>
        </div>
      </div>
    </section>
  </main>
</template>
