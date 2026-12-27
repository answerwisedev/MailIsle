import { tr } from './i18n.ts'

export interface SanitizeHtmlOptions {
  allowExternalImages?: boolean
  cidMap?: Record<string, string>
}

export interface SanitizeHtmlResult {
  html: string
  blockedExternalImages: number
}

const DANGEROUS_TAG_BLOCKS = /<(script|style|iframe|object|embed|applet|form|input|button|textarea|select|meta|link|base)\b[^>]*>[\s\S]*?<\/\1>/gi
const DANGEROUS_VOID_TAGS = /<(script|iframe|object|embed|applet|form|input|button|textarea|select|meta|link|base)\b[^>]*\/?>/gi
const EVENT_HANDLER_ATTRS = /\s+on[a-z]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)/gi
const JS_URL_ATTRS = /(\s(?:href|src|action|xlink:href)\s*=\s*)(?:"\s*(?:javascript|vbscript|data:(?!image\/(?:png|jpe?g|gif|webp|bmp);))[^"]*"|'\s*(?:javascript|vbscript|data:(?!image\/(?:png|jpe?g|gif|webp|bmp);))[^']*'|(?:javascript|vbscript):[^\s>]+)/gi
const CSS_URL_EXPR = /url\s*\([^)]*\)|expression\s*\([^)]*\)/gi

function normalizeCid(raw: string): string {
  return raw.replace(/^cid:/i, '').replace(/^<|>$/g, '').trim().toLowerCase()
}

function escapeAttr(value: string): string {
  return value
    .replace(/&/g, '&amp;')
    .replace(/"/g, '&quot;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
}

/**
 * Defense-in-depth HTML sanitizer for email bodies.
 * Strips executable markup/events, blocks remote tracking images unless explicitly enabled,
 * rewrites cid: images to authenticated blob URLs, and hardens external links.
 */
export function sanitizeMailHtml(rawHtml: string, options: SanitizeHtmlOptions = {}): SanitizeHtmlResult {
  if (!rawHtml || !rawHtml.trim()) {
    return { html: '', blockedExternalImages: 0 }
  }

  const allowExternalImages = Boolean(options.allowExternalImages)
  const cidLookup: Record<string, string> = {}
  for (const [k, v] of Object.entries(options.cidMap || {})) {
    cidLookup[normalizeCid(k)] = v
  }

  let blockedExternalImages = 0

  let cleaned = rawHtml
    .replace(DANGEROUS_TAG_BLOCKS, '')
    .replace(DANGEROUS_VOID_TAGS, '')
    .replace(EVENT_HANDLER_ATTRS, '')
    .replace(JS_URL_ATTRS, '$1"#"')

  // Neutralize CSS url(...) / expression(...) inside inline style attributes
  cleaned = cleaned.replace(/(\sstyle\s*=\s*)(?:"([^"]*)"|'([^']*)')/gi, (_m, prefix, dq, sq) => {
    const val = (dq ?? sq ?? '').replace(CSS_URL_EXPR, 'none')
    return `${prefix}"${escapeAttr(val)}"`
  })

  // Rewrite <img ...> tags for CID resolution & external image blocking
  cleaned = cleaned.replace(/<img\b([^>]*)>/gi, (_match, attrs: string) => {
    const srcMatch = attrs.match(/\bsrc\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/i)
    const rawSrc = (srcMatch?.[1] ?? srcMatch?.[2] ?? srcMatch?.[3] ?? '').trim()

    if (!rawSrc) return ''

    if (/^cid:/i.test(rawSrc)) {
      const resolved = cidLookup[normalizeCid(rawSrc)]
      if (!resolved) {
        return `<span class="mail-inline-missing">[${tr('Loading inline image…', '内嵌图片加载中')}]</span>`
      }
      const nextAttrs = attrs.replace(/\bsrc\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)/i, `src="${escapeAttr(resolved)}"`)
      return `<img${nextAttrs} loading="lazy">`
    }

    if (/^https?:\/\//i.test(rawSrc) || /^\/\//.test(rawSrc)) {
      if (!allowExternalImages) {
        blockedExternalImages += 1
        return ''
      }
      return `<img${attrs} referrerpolicy="no-referrer" loading="lazy">`
    }

    if (/^data:image\/(?:png|jpe?g|gif|webp|bmp);/i.test(rawSrc)) {
      return `<img${attrs} loading="lazy">`
    }

    return ''
  })

  // Harden <a> tags: open safely in new tab without referrer/opener
  cleaned = cleaned.replace(/<a\b([^>]*)>/gi, (_match, attrs: string) => {
    let next = attrs
      .replace(/\starget\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)/gi, '')
      .replace(/\srel\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)/gi, '')
    return `<a${next} target="_blank" rel="noopener noreferrer">`
  })

  return { html: cleaned, blockedExternalImages }
}
