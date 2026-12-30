<template>
  <div>
    <a class="skip" href="#main">Skip to content</a>
    <header class="top wrap">
      <NuxtLink class="brand" to="/" aria-label="MailIsle Home">
        <img src="/assets/mailisle.png" width="38" height="38" alt="MailIsle logo">
        <span>MailIsle</span>
      </NuxtLink>
      <nav aria-label="Main navigation">
        <NuxtLink to="/#features">Features</NuxtLink>
        <NuxtLink to="/#download">Download</NuxtLink>
        <NuxtLink to="/#self-host">Self-Host</NuxtLink>
        <NuxtLink to="/support">Support</NuxtLink>
        <NuxtLink to="/app">Web App</NuxtLink>
        <a href="https://github.com/answerwisedev/MailIsle" target="_blank" rel="noopener noreferrer">GitHub</a>
      </nav>
    </header>

    <slot />

    <footer class="bottom wrap">
      <NuxtLink class="brand" to="/">
        <img src="/assets/mailisle.png" width="30" height="30" alt="MailIsle logo">
        <span>MailIsle</span>
      </NuxtLink>
      <nav aria-label="Footer navigation">
        <a href="https://apps.apple.com/app/id6846308443" target="_blank" rel="noopener noreferrer">App Store</a>
        <a href="https://github.com/answerwisedev/MailIsle/releases/latest" target="_blank" rel="noopener noreferrer">Releases</a>
        <a href="https://claude.ai/plugins/id/plugin_01HMhPvz1dtFa8X6GJ44GQ1r" target="_blank" rel="noopener noreferrer">Claude Directory</a>
        <a href="https://glama.ai/mcp/connectors/com.mailisle.api/mail-isle" target="_blank" rel="noopener noreferrer">Glama MCP</a>
        <NuxtLink to="/privacy">Privacy</NuxtLink>
        <NuxtLink to="/terms">Terms</NuxtLink>
        <NuxtLink to="/support">Support</NuxtLink>
        <NuxtLink to="/app?demo=1">Live Demo</NuxtLink>
        <a href="https://github.com/answerwisedev/MailIsle" target="_blank" rel="noopener noreferrer">GitHub</a>
      </nav>
    </footer>
  </div>
</template>
