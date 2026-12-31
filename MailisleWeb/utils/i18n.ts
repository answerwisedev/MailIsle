export type AppLocale = 'en' | 'zh'

const LOCALE_STORAGE_KEY = 'mailisle_web_locale_v1'
export const LOCALE_COOKIE_KEY = 'mailisle_locale'

export function parseLocaleCookie(cookieHeader?: string | null): AppLocale | null {
  if (!cookieHeader) return null
  const match = cookieHeader.match(/(?:^|;\s*)mailisle_locale=(zh|en)(?:;|$)/i)
  if (!match) return null
  return match[1].toLowerCase() === 'zh' ? 'zh' : 'en'
}

export function parseLocaleFromHeaders(
  cookieHeader?: string | null,
  acceptLanguage?: string | null
): AppLocale {
  const fromCookie = parseLocaleCookie(cookieHeader)
  if (fromCookie) return fromCookie
  const raw = (acceptLanguage || '').trim()
  if (!raw) return 'en'
  const primary = raw.split(',')[0]?.split(';')[0]?.trim().toLowerCase() || ''
  return primary.startsWith('zh') ? 'zh' : 'en'
}

function detectInitialLocale(): AppLocale {
  if (typeof window === 'undefined') return 'en'
  try {
    const fromCookie = parseLocaleCookie(typeof document !== 'undefined' ? document.cookie : '')
    if (fromCookie) return fromCookie
    const saved = window.localStorage?.getItem(LOCALE_STORAGE_KEY)
    if (saved === 'en' || saved === 'zh') return saved
  } catch {
    // ignore storage errors
  }
  const navLang = typeof navigator !== 'undefined' ? (navigator.language || '') : ''
  return navLang.toLowerCase().startsWith('zh') ? 'zh' : 'en'
}

let currentLocale: AppLocale = detectInitialLocale()
const listeners = new Set<(locale: AppLocale) => void>()

export function getLocale(): AppLocale {
  return currentLocale
}

export function setLocale(next: AppLocale, options: { persist?: boolean } = {}): void {
  const { persist = true } = options
  const normalized: AppLocale = next === 'zh' ? 'zh' : 'en'
  currentLocale = normalized
  if (typeof window !== 'undefined') {
    if (persist) {
      try {
        window.localStorage?.setItem(LOCALE_STORAGE_KEY, normalized)
      } catch {
        // ignore storage errors
      }
      if (typeof document !== 'undefined') {
        document.cookie = `${LOCALE_COOKIE_KEY}=${normalized}; Path=/; Max-Age=31536000; SameSite=Lax`
      }
    }
    if (typeof document !== 'undefined' && document.documentElement) {
      document.documentElement.lang = normalized === 'zh' ? 'zh-CN' : 'en'
    }
  }
  for (const fn of listeners) {
    fn(normalized)
  }
}

export function subscribeLocale(fn: (locale: AppLocale) => void): () => void {
  listeners.add(fn)
  return () => {
    listeners.delete(fn)
  }
}

export function tr(en: string, zh: string, locale: AppLocale = currentLocale): string {
  return locale === 'zh' ? zh : en
}
