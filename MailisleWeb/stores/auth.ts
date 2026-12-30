import { defineStore } from 'pinia'
import { createMailisleApiClient, MailisleApiError, type MailisleApiClient } from '~/composables/useMailisleApi'
import type { AuthView, Owner, SystemCapabilities } from '~/types/mailisle'
import { tr } from '~/utils/i18n'

const SESSION_KEY = 'mailisle_web_session_v1'
const API_BASE_KEY = 'mailisle_web_api_base_v1'

interface StoredSession {
  token: string
  expiresAt: number
  owner: Owner
}

export const useAuthStore = defineStore('mailisle-auth', () => {
  const config = useRuntimeConfig()
  const defaultApiBase = String(config.public.apiBase || 'https://api.mailisle.com').replace(/\/+$/, '')

  const apiBase = ref<string>(defaultApiBase)
  const token = ref<string | null>(null)
  const expiresAt = ref<number>(0)
  const owner = ref<Owner | null>(null)
  const initialized = ref<boolean | null>(null)
  const allowRegistration = ref<boolean>(false)
  const demoEnabled = ref<boolean>(false)
  const passwordRecovery = ref<boolean>(false)
  const socialProviders = ref<string[]>([])
  const capabilities = ref<SystemCapabilities | null>(null)
  const checking = ref<boolean>(false)
  const statusError = ref<string | null>(null)

  const isAuthenticated = computed(() => Boolean(token.value && owner.value))
  const isDemo = computed(() => Boolean(token.value?.startsWith('mi_demo_')))

  function clearSession() {
    token.value = null
    expiresAt.value = 0
    owner.value = null
    capabilities.value = null
    if (import.meta.client) {
      try {
        localStorage.removeItem(SESSION_KEY)
      } catch {
        // ignore storage errors
      }
    }
  }

  function persistSession(next: StoredSession) {
    token.value = next.token
    expiresAt.value = next.expiresAt
    owner.value = next.owner
    if (import.meta.client) {
      try {
        localStorage.setItem(SESSION_KEY, JSON.stringify(next))
      } catch {
        // ignore storage errors
      }
    }
  }

  function setApiBase(nextUrl: string) {
    const cleaned = nextUrl.trim().replace(/\/+$/, '') || defaultApiBase
    if (cleaned !== apiBase.value) {
      clearSession()
      apiBase.value = cleaned
      if (import.meta.client) {
        try {
          if (cleaned === defaultApiBase) {
            localStorage.removeItem(API_BASE_KEY)
          } else {
            localStorage.setItem(API_BASE_KEY, cleaned)
          }
        } catch {
          // ignore storage errors
        }
      }
    }
  }

  const api: MailisleApiClient = createMailisleApiClient({
    getBaseUrl: () => apiBase.value,
    getToken: () => token.value,
    onUnauthorized: () => {
      clearSession()
    }
  })

  async function hydrate(): Promise<void> {
    checking.value = true
    statusError.value = null
    try {
      if (import.meta.client) {
        try {
          const savedBase = localStorage.getItem(API_BASE_KEY)
          if (savedBase && /^https?:\/\//i.test(savedBase)) {
            apiBase.value = savedBase.replace(/\/+$/, '')
          }
          const raw = localStorage.getItem(SESSION_KEY)
          if (raw) {
            const parsed = JSON.parse(raw) as StoredSession
            if (parsed?.token && parsed?.owner?.id && (!parsed.expiresAt || parsed.expiresAt > Date.now())) {
              token.value = parsed.token
              expiresAt.value = parsed.expiresAt || 0
              owner.value = parsed.owner
            } else {
              localStorage.removeItem(SESSION_KEY)
            }
          }
        } catch {
          // ignore corrupt storage
        }
      }

      const status = await api.getStatus()
      initialized.value = status.initialized
      allowRegistration.value = Boolean(status.allowRegistration)
      demoEnabled.value = Boolean(status.demoEnabled)
      passwordRecovery.value = Boolean(status.passwordRecovery)
      socialProviders.value = Array.isArray(status.socialProviders)
        ? status.socialProviders.map((p) => String(p).toLowerCase())
        : []

      if (token.value) {
        try {
          const currentOwner = await api.me()
          owner.value = currentOwner
          capabilities.value = await api.getCapabilities().catch(() => null)
        } catch (err) {
          if (err instanceof MailisleApiError && err.status === 401) {
            clearSession()
          }
        }
      }
    } catch (err) {
      initialized.value = null
      statusError.value = err instanceof Error ? err.message : tr('Unable to connect to MailIsle server', '暂时无法连接到 MailIsle 后端')
    } finally {
      checking.value = false
    }
  }

  async function login(username: string, password: string): Promise<void> {
    const view = await api.login(username.trim(), password)
    persistSession({ token: view.token, expiresAt: view.expiresAt, owner: view.owner })
    initialized.value = true
    capabilities.value = await api.getCapabilities().catch(() => null)
  }

  async function enterDemo(): Promise<void> {
    const view = await api.loginDemo()
    persistSession({ token: view.token, expiresAt: view.expiresAt, owner: view.owner })
    initialized.value = true
    capabilities.value = await api.getCapabilities().catch(() => null)
  }

  async function setup(username: string, password: string, setupToken: string): Promise<void> {
    const view = await api.setup(username.trim(), password, setupToken.trim())
    persistSession({ token: view.token, expiresAt: view.expiresAt, owner: view.owner })
    initialized.value = true
    capabilities.value = await api.getCapabilities().catch(() => null)
  }

  async function register(username: string, password: string): Promise<void> {
    const view = await api.register(username.trim(), password)
    persistSession({ token: view.token, expiresAt: view.expiresAt, owner: view.owner })
    initialized.value = true
    capabilities.value = await api.getCapabilities().catch(() => null)
  }

  async function recover(username: string, recoveryCode: string, newPassword: string): Promise<void> {
    const view = await api.recoverAccount(username.trim(), recoveryCode.trim(), newPassword)
    persistSession({ token: view.token, expiresAt: view.expiresAt, owner: view.owner })
    capabilities.value = await api.getCapabilities().catch(() => null)
  }

  async function completeSocialAuth(view: AuthView): Promise<void> {
    persistSession({ token: view.token, expiresAt: view.expiresAt, owner: view.owner })
    initialized.value = true
    capabilities.value = await api.getCapabilities().catch(() => null)
  }

  async function deleteOwnerAccount(password: string): Promise<void> {
    await api.deleteOwnerAccount(password)
    clearSession()
  }

  async function logout(): Promise<void> {
    if (token.value) {
      await api.logout().catch(() => {})
    }
    clearSession()
  }

  return {
    defaultApiBase,
    apiBase,
    token,
    expiresAt,
    owner,
    initialized,
    allowRegistration,
    demoEnabled,
    passwordRecovery,
    socialProviders,
    capabilities,
    checking,
    statusError,
    isAuthenticated,
    isDemo,
    api,
    setApiBase,
    hydrate,
    login,
    enterDemo,
    register,
    recover,
    completeSocialAuth,
    setup,
    logout,
    deleteOwnerAccount,
    clearSession
  }
})
