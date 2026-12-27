import { getLocale, setLocale, subscribeLocale, type AppLocale } from '~/utils/i18n'

const localeState = ref<AppLocale>(getLocale())
let subscribed = false

function ensureSubscribed() {
  if (subscribed) return
  subscribed = true
  subscribeLocale((next) => {
    localeState.value = next
  })
}

export function useI18n() {
  ensureSubscribed()

  const locale = computed<AppLocale>({
    get: () => localeState.value,
    set: (val) => setLocale(val)
  })

  const isZh = computed(() => localeState.value === 'zh')

  function t(en: string, zh: string): string {
    return localeState.value === 'zh' ? zh : en
  }

  function toggleLocale() {
    setLocale(localeState.value === 'zh' ? 'en' : 'zh')
  }

  return {
    locale,
    isZh,
    t,
    setLocale,
    toggleLocale
  }
}
