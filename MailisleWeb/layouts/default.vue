<template>
  <div>
    <a class="skip" href="#main">跳到正文</a>
    <header class="top wrap">
      <NuxtLink class="brand" to="/" aria-label="信屿首页">
        <img src="/assets/mailisle.png" width="40" height="40" alt="">
        <span>信屿 <small>MailIsle</small></span>
      </NuxtLink>
      <nav aria-label="主导航">
        <NuxtLink to="/#download">下载客户端</NuxtLink>
        <NuxtLink to="/#use">使用方式</NuxtLink>
        <NuxtLink to="/privacy">隐私政策</NuxtLink>
        <NuxtLink to="/support">支持</NuxtLink>
        <NuxtLink to="/app">Web 客户端</NuxtLink>
        <a href="https://github.com/answerwisedev/MailIsle" target="_blank" rel="noopener noreferrer">GitHub</a>
      </nav>
    </header>

    <slot />

    <footer class="bottom wrap">
      <NuxtLink class="brand" to="/">
        <img src="/assets/mailisle.png" width="32" height="32" alt="">
        <span>信屿 <small>MailIsle</small></span>
      </NuxtLink>
      <nav aria-label="页脚">
        <a href="https://apps.apple.com/app/id6846308443" target="_blank" rel="noopener noreferrer">App Store</a>
        <NuxtLink to="/privacy">Privacy / 隐私</NuxtLink>
        <NuxtLink to="/terms">Terms / 条款</NuxtLink>
        <NuxtLink to="/support">Support / 支持</NuxtLink>
        <NuxtLink to="/app">Web App</NuxtLink>
        <a href="https://github.com/answerwisedev/MailIsle" target="_blank" rel="noopener noreferrer">GitHub</a>
      </nav>
    </footer>
  </div>
</template>
