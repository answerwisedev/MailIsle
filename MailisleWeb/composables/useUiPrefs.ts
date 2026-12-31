import { getLocale, setLocale, subscribeLocale, type AppLocale } from '~/utils/i18n'

export type ThemePreference = 'system' | 'light' | 'dark'
export type DensityPreference = 'comfortable' | 'compact'
export type UiLocale = AppLocale

const PREFS_KEY = 'mailisle_web_ui_prefs_v1'

interface StoredPrefs {
  theme: ThemePreference
  density: DensityPreference
  locale: UiLocale
  desktopNotifications: boolean
  splitPane: boolean
}

const themeRef = ref<ThemePreference>('system')
const densityRef = ref<DensityPreference>('comfortable')
const localeRef = ref<UiLocale>(getLocale())
const desktopNotificationsRef = ref(false)
const splitPaneRef = ref(true)
const systemPrefersDark = ref(false)
let initialized = false
let localeSubscribed = false

function persist() {
  if (!import.meta.client) return
  try {
    const data: StoredPrefs = {
      theme: themeRef.value,
      density: densityRef.value,
      locale: localeRef.value,
      desktopNotifications: desktopNotificationsRef.value,
      splitPane: splitPaneRef.value
    }
    localStorage.setItem(PREFS_KEY, JSON.stringify(data))
  } catch {
    // ignore storage errors
  }
}

export function useUiPrefs() {
  if (!localeSubscribed) {
    localeSubscribed = true
    subscribeLocale((next) => {
      localeRef.value = next
    })
  }
  if (import.meta.client && !initialized) {
    initialized = true
    try {
      const raw = localStorage.getItem(PREFS_KEY)
      if (raw) {
        const parsed = JSON.parse(raw) as Partial<StoredPrefs>
        if (parsed.theme === 'light' || parsed.theme === 'dark' || parsed.theme === 'system') {
          themeRef.value = parsed.theme
        }
        if (parsed.density === 'comfortable' || parsed.density === 'compact') {
          densityRef.value = parsed.density
        }
        if (parsed.locale === 'zh' || parsed.locale === 'en') {
          // Only adopt legacy prefs locale if new i18n key hasn't been explicitly set
          if (!localStorage.getItem('mailisle_web_locale_v1')) {
            setLocale(parsed.locale)
          }
        }
        if (typeof parsed.desktopNotifications === 'boolean') {
          desktopNotificationsRef.value = parsed.desktopNotifications
        }
        if (typeof parsed.splitPane === 'boolean') {
          splitPaneRef.value = parsed.splitPane
        }
      }
    } catch {
      // ignore malformed preferences
    }
    const mq = window.matchMedia?.('(prefers-color-scheme: dark)')
    if (mq) {
      systemPrefersDark.value = mq.matches
      mq.addEventListener?.('change', (e) => {
        systemPrefersDark.value = e.matches
      })
    }
  }

  const isDark = computed(() =>
    themeRef.value === 'dark' || (themeRef.value === 'system' && systemPrefersDark.value)
  )

  function cycleTheme() {
    const order: ThemePreference[] = ['system', 'light', 'dark']
    const next = order[(order.indexOf(themeRef.value) + 1) % order.length]
    themeRef.value = next
    persist()
  }

  function toggleDensity() {
    densityRef.value = densityRef.value === 'comfortable' ? 'compact' : 'comfortable'
    persist()
  }

  function toggleSplitPane() {
    splitPaneRef.value = !splitPaneRef.value
    persist()
  }

  function toggleLocale() {
    const next: UiLocale = localeRef.value === 'zh' ? 'en' : 'zh'
    setLocale(next)
    persist()
  }

  async function toggleDesktopNotifications(): Promise<boolean> {
    if (!import.meta.client || typeof Notification === 'undefined') {
      return false
    }
    if (desktopNotificationsRef.value) {
      desktopNotificationsRef.value = false
      persist()
      return false
    }
    const permission = Notification.permission === 'granted'
      ? 'granted'
      : await Notification.requestPermission()
    desktopNotificationsRef.value = permission === 'granted'
    persist()
    return desktopNotificationsRef.value
  }

  function notifyNewMail(title: string, body: string) {
    if (!import.meta.client || !desktopNotificationsRef.value) return
    if (typeof Notification === 'undefined' || Notification.permission !== 'granted') return
    if (document.visibilityState === 'visible') return
    try {
      new Notification(title, { body, icon: '/assets/mailisle.png' })
    } catch {
      // ignore Notification constructor errors
    }
  }

  function t(zh: string, en: string): string {
    return localeRef.value === 'en' ? en : zh
  }

  return {
    theme: themeRef,
    density: densityRef,
    locale: localeRef,
    desktopNotifications: desktopNotificationsRef,
    splitPane: splitPaneRef,
    isDark,
    cycleTheme,
    toggleDensity,
    toggleSplitPane,
    toggleLocale,
    toggleDesktopNotifications,
    notifyNewMail,
    t
  }
}
