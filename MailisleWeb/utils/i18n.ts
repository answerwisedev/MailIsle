export type AppLocale = 'en' | 'zh'

const LOCALE_STORAGE_KEY = 'mailisle_web_locale_v1'

function detectInitialLocale(): AppLocale {
  if (typeof window === 'undefined') return 'en'
  try {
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

export function setLocale(next: AppLocale): void {
  const normalized: AppLocale = next === 'zh' ? 'zh' : 'en'
  currentLocale = normalized
  if (typeof window !== 'undefined') {
    try {
      window.localStorage?.setItem(LOCALE_STORAGE_KEY, normalized)
    } catch {
      // ignore storage errors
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
