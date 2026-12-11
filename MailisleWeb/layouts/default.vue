<template>
  <div>
    <a class="skip" href="#main">跳到正文</a>
    <header class="top wrap">
      <NuxtLink class="brand" to="/" aria-label="信屿首页">
        <img src="/assets/mailisle.png" width="40" height="40" alt="">
        <span>信屿 <small>MailIsle</small></span>
      </NuxtLink>
      <nav aria-label="主导航">
        <NuxtLink to="/#use">使用方式</NuxtLink>
        <NuxtLink to="/privacy">隐私与数据</NuxtLink>
        <NuxtLink to="/app">Web 客户端</NuxtLink>
        <a href="https://cnb.cool/answer/MailIsle" target="_blank" rel="noopener noreferrer">源码</a>
      </nav>
    </header>

    <slot />

    <footer class="bottom wrap">
      <NuxtLink class="brand" to="/">
        <img src="/assets/mailisle.png" width="32" height="32" alt="">
        <span>信屿 <small>MailIsle</small></span>
      </NuxtLink>
      <nav aria-label="页脚">
        <NuxtLink to="/privacy">隐私与数据</NuxtLink>
        <NuxtLink to="/app">Web 客户端</NuxtLink>
        <a href="https://cnb.cool/answer/MailIsle" target="_blank" rel="noopener noreferrer">项目仓库</a>
      </nav>
    </footer>
  </div>
</template>
