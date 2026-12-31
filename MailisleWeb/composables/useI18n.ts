import {
  getLocale,
  parseLocaleCookie,
  parseLocaleFromHeaders,
  setLocale as setSharedLocale,
  subscribeLocale,
  type AppLocale
} from '~/utils/i18n'

let clientBound = false

export function useI18n() {
  const localeState = useState<AppLocale>('mailisle_locale', () => {
    if (import.meta.server) {
      const headers = useRequestHeaders(['cookie', 'accept-language'])
      return parseLocaleFromHeaders(headers.cookie, headers['accept-language'])
    }
    return getLocale()
  })

  if (import.meta.client && !clientBound) {
    clientBound = true
    subscribeLocale((next) => {
      localeState.value = next
    })
  }

  function syncClientLocaleAfterMount() {
    if (!import.meta.client) return
    const cookieLocale = parseLocaleCookie(document.cookie)
    let storedLocale: AppLocale | null = null
    try {
      const raw = window.localStorage?.getItem('mailisle_web_locale_v1')
      if (raw === 'zh' || raw === 'en') storedLocale = raw
    } catch {
      // ignore storage errors
    }
    if (!cookieLocale && storedLocale && storedLocale !== localeState.value) {
      setSharedLocale(storedLocale)
    } else {
      setSharedLocale(localeState.value, { persist: false })
    }
  }

  const locale = computed<AppLocale>({
    get: () => localeState.value,
    set: (val) => {
      localeState.value = val === 'zh' ? 'zh' : 'en'
      setSharedLocale(localeState.value)
    }
  })

  const isZh = computed(() => localeState.value === 'zh')

  function t(en: string, zh: string): string {
    return localeState.value === 'zh' ? zh : en
  }

  function setLocale(next: AppLocale) {
    localeState.value = next === 'zh' ? 'zh' : 'en'
    setSharedLocale(localeState.value)
  }

  function toggleLocale() {
    setLocale(localeState.value === 'zh' ? 'en' : 'zh')
  }

  return {
    locale,
    isZh,
    t,
    setLocale,
    toggleLocale,
    syncClientLocaleAfterMount
  }
}
