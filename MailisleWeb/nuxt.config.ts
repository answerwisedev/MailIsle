const securityHeaders = {
  'X-Content-Type-Options': 'nosniff',
  'Referrer-Policy': 'no-referrer',
  'Permissions-Policy': 'camera=(), microphone=(), geolocation=()'
}

const noindexCsrRule = {
  ssr: false as const,
  headers: {
    'X-Robots-Tag': 'noindex, nofollow'
  }
}

export default defineNuxtConfig({
  compatibilityDate: '2025-03-01',
  devtools: { enabled: false },

  // Keep global/Tailwind CSS in external immutable /_nuxt/*.css instead of inlining into every HTML page
  features: {
    inlineStyles: false
  },

  modules: [
    '@nuxtjs/tailwindcss',
    '@pinia/nuxt'
  ],

  css: ['~/assets/css/main.css'],

  runtimeConfig: {
    apiServerBase: process.env.NUXT_API_SERVER_BASE || 'https://api.mailisle.com',
    public: {
      siteUrl: process.env.NUXT_PUBLIC_SITE_URL || 'https://mailisle.com',
      siteName: 'MailIsle',
      apiBase: process.env.NUXT_PUBLIC_API_BASE || 'https://api.mailisle.com'
    }
  },

  // Hybrid rendering: public marketing & legal pages SSR, Web Mail client workspace CSR + noindex
  routeRules: {
    '/**': { headers: securityHeaders },
    '/assets/**': { headers: { 'Cache-Control': 'public, max-age=2592000, stale-while-revalidate=86400' } },
    '/favicon.png': { headers: { 'Cache-Control': 'public, max-age=2592000' } },
    '/': { ssr: true },
    '/privacy': { ssr: true },
    '/privacy.html': { redirect: { to: '/privacy', statusCode: 301 } },
    '/terms': { ssr: true },
    '/support': { ssr: true },
    '/delete-account': { redirect: { to: '/support#delete-account', statusCode: 302 } },
    '/app': noindexCsrRule,
    '/app/**': noindexCsrRule,
    '/oauth/**': noindexCsrRule
  },

  app: {
    head: {
      htmlAttrs: { lang: 'en' },
      titleTemplate: '%s · MailIsle',
      meta: [
        { charset: 'utf-8' },
        { name: 'viewport', content: 'width=device-width, initial-scale=1' },
        { name: 'theme-color', content: '#f6f8f2' },
        { property: 'og:site_name', content: 'MailIsle' },
        { name: 'twitter:card', content: 'summary_large_image' }
      ],
      link: [
        { rel: 'icon', type: 'image/png', href: '/assets/mailisle.png' }
      ]
    }
  },

  nitro: {
    preset: 'node-server',
    compressPublicAssets: {
      gzip: true,
      brotli: true
    }
  }
})
