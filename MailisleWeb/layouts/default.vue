<script setup lang="ts">
const { t, isZh, toggleLocale, syncClientLocaleAfterMount } = useI18n()

useHead({
  htmlAttrs: {
    lang: () => (isZh.value ? 'zh-CN' : 'en')
  }
})

onMounted(() => {
  syncClientLocaleAfterMount()
})
</script>

<template>
  <div>
    <a class="skip" href="#main">{{ t('Skip to content', '跳至正文') }}</a>
    <header class="top wrap">
      <NuxtLink class="brand" to="/" :aria-label="t('MailIsle Home', '信屿 MailIsle 首页')">
        <img src="/assets/mailisle.png" width="38" height="38" :alt="t('MailIsle logo', '信屿图标')">
        <span>{{ t('MailIsle', '信屿 MailIsle') }}</span>
      </NuxtLink>
      <nav :aria-label="t('Main navigation', '主导航')">
        <NuxtLink to="/#features">{{ t('Features', '核心特性') }}</NuxtLink>
        <NuxtLink to="/#download">{{ t('Download', '下载客户端') }}</NuxtLink>
        <NuxtLink to="/#self-host">{{ t('Self-Host', '私有部署') }}</NuxtLink>
        <NuxtLink to="/support">{{ t('Support', '技术支持') }}</NuxtLink>
        <NuxtLink to="/app">{{ t('Web App', '网页版') }}</NuxtLink>
        <a href="https://github.com/answerwisedev/MailIsle" target="_blank" rel="noopener noreferrer">GitHub</a>
        <button
          type="button"
          class="lang-toggle"
          :aria-label="isZh ? 'Switch to English' : '切换为中文'"
          @click="toggleLocale"
        >
          {{ isZh ? 'EN' : '中文' }}
        </button>
      </nav>
    </header>

    <slot />

    <footer class="bottom wrap">
      <NuxtLink class="brand" to="/">
        <img src="/assets/mailisle.png" width="30" height="30" :alt="t('MailIsle', '信屿')">
        <span>{{ t('MailIsle', '信屿 MailIsle') }}</span>
      </NuxtLink>
      <nav :aria-label="t('Footer navigation', '页脚导航')">
        <a href="https://apps.apple.com/app/id6846308443" target="_blank" rel="noopener noreferrer">App Store</a>
        <a href="https://github.com/answerwisedev/MailIsle/releases/latest" target="_blank" rel="noopener noreferrer">{{ t('Releases', '各端安装包') }}</a>
        <a href="https://claude.ai/plugins/id/plugin_01HMhPvz1dtFa8X6GJ44GQ1r" target="_blank" rel="noopener noreferrer">{{ t('Claude Directory', 'Claude 官方目录') }}</a>
        <a href="https://glama.ai/mcp/connectors/com.mailisle.api/mail-isle" target="_blank" rel="noopener noreferrer">Glama MCP</a>
        <NuxtLink to="/privacy">{{ t('Privacy', '隐私政策') }}</NuxtLink>
        <NuxtLink to="/terms">{{ t('Terms', '服务条款') }}</NuxtLink>
        <NuxtLink to="/support">{{ t('Support', '技术支持') }}</NuxtLink>
        <NuxtLink to="/app?demo=1">{{ t('Live Demo', '免注册体验') }}</NuxtLink>
        <a href="https://github.com/answerwisedev/MailIsle" target="_blank" rel="noopener noreferrer">GitHub</a>
      </nav>
    </footer>
  </div>
</template>
