import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { createServer } from 'node:net'
import { test } from 'node:test'

function getFreePort() {
  return new Promise((resolve, reject) => {
    const srv = createServer()
    srv.unref()
    srv.on('error', reject)
    srv.listen(0, '127.0.0.1', () => {
      const address = srv.address()
      const port = typeof address === 'object' && address ? address.port : 0
      srv.close(() => resolve(port))
    })
  })
}

async function waitForServer(url, timeoutMs = 15000) {
  const deadline = Date.now() + timeoutMs
  while (Date.now() < deadline) {
    try {
      const res = await fetch(url)
      if (res.ok) return
    } catch {
      // retry until ready
    }
    await new Promise(resolve => setTimeout(resolve, 150))
  }
  throw new Error(`Timed out waiting for ${url}`)
}

test('MailisleWeb SSR serves landing page, privacy, SEO files, healthz and CSR app shell', async () => {
  const port = await getFreePort()
  const base = `http://127.0.0.1:${port}`
  const child = spawn(process.execPath, ['.output/server/index.mjs'], {
    env: {
      ...process.env,
      HOST: '127.0.0.1',
      PORT: String(port),
      NODE_ENV: 'production',
      NUXT_PUBLIC_SITE_URL: 'https://mailisle.com',
      NUXT_PUBLIC_API_BASE: 'https://api.mailisle.com',
      NUXT_API_SERVER_BASE: 'https://api.mailisle.com'
    },
    stdio: ['ignore', 'pipe', 'pipe']
  })

  let stderr = ''
  child.stderr.on('data', chunk => {
    stderr += chunk.toString()
  })

  try {
    await waitForServer(`${base}/healthz`)

    const health = await fetch(`${base}/healthz`)
    assert.equal(health.status, 200)
    assert.equal((await health.text()).trim(), 'ok')

    const home = await fetch(`${base}/`)
    assert.equal(home.status, 200)
    assert.equal(home.headers.get('x-content-type-options'), 'nosniff')
    const homeHtml = await home.text()
    assert.match(homeHtml, /<html[^>]*lang="en"/)
    assert.match(homeHtml, /MailIsle/)
    assert.match(homeHtml, /One calm inbox/)
    assert.match(homeHtml, /\/assets\/desktop-light\.jpg/)
    assert.match(homeHtml, /https:\/\/apps\.apple\.com\/app\/id6846308443/)
    assert.match(homeHtml, /rel="canonical"[^>]*href="https:\/\/mailisle\.com\/"/)
    assert.match(homeHtml, /application\/ld\+json/)

    // Chinese browser Accept-Language automatically serves Chinese SSR landing page
    const homeZh = await fetch(`${base}/`, { headers: { 'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8' } })
    assert.equal(homeZh.status, 200)
    const homeZhHtml = await homeZh.text()
    assert.match(homeZhHtml, /<html[^>]*lang="zh-CN"/)
    assert.match(homeZhHtml, /信屿 MailIsle/)
    assert.match(homeZhHtml, /一处从容收齐/)

    // Explicit locale cookie overrides Accept-Language
    const homeCookieEn = await fetch(`${base}/`, {
      headers: { 'Accept-Language': 'zh-CN,zh;q=0.9', Cookie: 'mailisle_locale=en' }
    })
    assert.equal(homeCookieEn.status, 200)
    const homeCookieEnHtml = await homeCookieEn.text()
    assert.match(homeCookieEnHtml, /<html[^>]*lang="en"/)
    assert.match(homeCookieEnHtml, /One calm inbox/)

    const privacy = await fetch(`${base}/privacy`)
    assert.equal(privacy.status, 200)
    const privacyHtml = await privacy.text()
    assert.match(privacyHtml, /隐私与数据/)
    assert.match(privacyHtml, /Google API/)

    const legacyPrivacy = await fetch(`${base}/privacy.html`, { redirect: 'manual' })
    assert.equal(legacyPrivacy.status, 301)
    assert.equal(legacyPrivacy.headers.get('location'), '/privacy')

    const terms = await fetch(`${base}/terms`)
    assert.equal(terms.status, 200)
    assert.match(await terms.text(), /Terms of Service/)

    const support = await fetch(`${base}/support`)
    assert.equal(support.status, 200)
    assert.match(await support.text(), /Delete Your Account/)

    const deleteRedirect = await fetch(`${base}/delete-account`, { redirect: 'manual' })
    assert.equal(deleteRedirect.status, 302)
    assert.equal(deleteRedirect.headers.get('location'), '/support#delete-account')

    const robots = await fetch(`${base}/robots.txt`)
    assert.equal(robots.status, 200)
    const robotsTxt = await robots.text()
    assert.match(robotsTxt, /Disallow: \/app/)
    assert.match(robotsTxt, /Sitemap: https:\/\/mailisle\.com\/sitemap\.xml/)

    const sitemap = await fetch(`${base}/sitemap.xml`)
    assert.equal(sitemap.status, 200)
    const sitemapXml = await sitemap.text()
    assert.match(sitemapXml, /https:\/\/mailisle\.com\//)
    assert.match(sitemapXml, /https:\/\/mailisle\.com\/privacy/)

    const appPage = await fetch(`${base}/app`)
    assert.equal(appPage.status, 200)
    assert.match(appPage.headers.get('x-robots-tag') || '', /noindex/)
  } finally {
    child.kill('SIGTERM')
    await new Promise(resolve => child.once('exit', resolve))
    if (stderr.trim()) {
      console.error(stderr)
    }
  }
})
