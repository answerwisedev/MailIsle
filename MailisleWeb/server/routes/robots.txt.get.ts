export default defineEventHandler((event) => {
  const config = useRuntimeConfig(event)
  const siteUrl = String(config.public.siteUrl || 'https://mailisle.com').replace(/\/+$/, '')
  setResponseHeader(event, 'Content-Type', 'text/plain; charset=utf-8')
  return [
    'User-agent: *',
    'Allow: /',
    'Disallow: /app',
    `Sitemap: ${siteUrl}/sitemap.xml`,
    ''
  ].join('\n')
})
