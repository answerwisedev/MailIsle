<script setup lang="ts">
const config = useRuntimeConfig()
const siteUrl = (config.public.siteUrl || 'https://mailisle.com').replace(/\/+$/, '')

useSeoMeta({
  title: '隐私与数据',
  description: '说明信屿 MailIsle 官网及软件的数据处理方式、Google 邮箱权限及撤销授权与删除数据流程。',
  ogTitle: '隐私与数据 · 信屿 MailIsle',
  ogUrl: `${siteUrl}/privacy`
})

useHead({
  link: [{ rel: 'canonical', href: `${siteUrl}/privacy` }]
})
</script>

<template>
  <main id="main" class="privacy wrap">
    <h1>隐私与数据</h1>
    <p class="lead">本页说明信屿官网及软件的数据处理方式。官方服务处在邀请测试准备阶段；正式开放时会公布适用的运营方、联系方式与数据保留期限。</p>
    <section>
      <h2>官网访问</h2>
      <p>官网页面没有登录表单或访问统计脚本。打开源码等外部链接后，访问由相应站点处理。</p>
    </section>
    <section>
      <h2>连接邮箱时处理的数据</h2>
      <p>信屿在你主动连接邮箱后读取邮件地址、摘要、正文、状态和附件，用于显示、搜索、同步与收发。已读、收藏和删除可以同步回邮箱服务商。信屿服务器加密保存邮箱凭据和授权令牌，并保存邮件缓存、同步草稿及附件。备份及本机缓存也可能保存这些数据。</p>
    </section>
    <section>
      <h2>Google 邮箱权限</h2>
      <p>
        连接 Gmail 时，邮件权限由你在 Google 授权界面选择。官方服务接入 Google 邮箱后将按
        <a href="https://developers.google.com/terms/api-services-user-data-policy" target="_blank" rel="noopener noreferrer">Google API 服务用户数据政策</a>
        处理数据，包括 Limited Use 要求。个人自托管使用部署者自己的 Google 应用。
      </p>
    </section>
    <section>
      <h2>撤销授权和删除数据</h2>
      <p>可以在 Google 或其他邮箱服务商的安全设置中撤销授权，也可以在信屿中移除邮箱连接。移除连接会清理关联授权和邮箱缓存；备份中的副本按实例运营者公布的规则处理。自托管实例的数据与日志由其运营者管理。</p>
    </section>
  </main>
</template>
