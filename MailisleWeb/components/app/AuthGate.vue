<script setup lang="ts">
import { useAuthStore } from '~/stores/auth'

const auth = useAuthStore()
const route = useRoute()

const username = ref('')
const password = ref('')
const confirmPassword = ref('')
const setupToken = ref('')
const recoveryCode = ref('')
const registerMode = ref(route.query.signup === '1')
const recoverMode = ref(false)
const showServerConfig = ref(false)
const serverUrlInput = ref(auth.apiBase)
const submitting = ref(false)
const demoPending = ref(false)
const socialPending = ref<string | null>(null)
const errorMsg = ref<string | null>(null)

async function handleEnterDemo() {
  if (submitting.value || demoPending.value || socialPending.value) return
  errorMsg.value = null
  demoPending.value = true
  try {
    await auth.enterDemo()
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : 'Unable to start demo mode right now.'
  } finally {
    demoPending.value = false
  }
}
let socialCancelled = false
let socialPopup: Window | null = null

watch(() => auth.apiBase, (val) => {
  serverUrlInput.value = val
})

const isSetupMode = computed(() => auth.initialized === false && !auth.allowRegistration)
const canRegister = computed(() => auth.allowRegistration)
const isRecoverMode = computed(() => recoverMode.value && auth.passwordRecovery && !isSetupMode.value)
const isRegisterMode = computed(() => !isRecoverMode.value && canRegister.value && (registerMode.value || auth.initialized === false))
const visibleSocialProviders = computed(() =>
  isSetupMode.value ? [] : auth.socialProviders.filter((p) => p === 'apple' || p === 'google')
)

function cancelSocialAuth() {
  socialCancelled = true
  socialPending.value = null
  try {
    socialPopup?.close()
  } catch {
    // ignore cross-origin window close errors
  }
  socialPopup = null
}

onBeforeUnmount(() => {
  cancelSocialAuth()
})

async function startSocialSignIn(provider: string) {
  if (submitting.value || socialPending.value) return
  errorMsg.value = null
  socialCancelled = false
  socialPending.value = provider
  try {
    const started = await auth.api.startSocialAuth(provider)
    socialPopup = window.open(
      started.authorizeUrl,
      'mailisle_social_auth',
      'width=520,height=680,menubar=no,toolbar=no,location=yes,status=no'
    )
    if (!socialPopup) {
      socialPopup = window.open(started.authorizeUrl, '_blank', 'noopener,noreferrer')
    }
    for (let attempt = 0; attempt < 200; attempt++) {
      if (socialCancelled) return
      await new Promise((resolve) => setTimeout(resolve, 1500))
      if (socialCancelled) return
      const poll = await auth.api.pollSocialAuth(started.flowId)
      if (poll.status === 'COMPLETED' && poll.auth) {
        try {
          socialPopup?.close()
        } catch {
          // ignore
        }
        socialPopup = null
        await auth.completeSocialAuth(poll.auth)
        return
      }
      if (poll.status === 'FAILED' || poll.status === 'EXPIRED') {
        errorMsg.value = poll.error || (poll.status === 'EXPIRED' ? 'Sign-in expired. Please try again.' : 'Sign-in failed.')
        return
      }
    }
    errorMsg.value = 'Sign-in timed out. Please try again.'
  } catch (err) {
    if (!socialCancelled) {
      errorMsg.value = err instanceof Error ? err.message : 'Social sign-in failed. Please try again.'
    }
  } finally {
    if (!socialCancelled) {
      socialPending.value = null
    }
  }
}

async function applyServerUrl() {
  errorMsg.value = null
  const trimmed = serverUrlInput.value.trim()
  if (!/^https?:\/\//i.test(trimmed)) {
    errorMsg.value = 'Server URL must start with https:// or http://'
    return
  }
  auth.setApiBase(trimmed)
  await auth.hydrate()
}

async function handleSubmit() {
  errorMsg.value = null
  if (!username.value.trim() || !password.value) {
    errorMsg.value = 'Please enter both username and password.'
    return
  }
  if (isRecoverMode.value && !recoveryCode.value.trim()) {
    errorMsg.value = 'Please enter your recovery code.'
    return
  }
  if (isRegisterMode.value || isRecoverMode.value) {
    if (password.value.length < 8) {
      errorMsg.value = 'Password must be at least 8 characters.'
      return
    }
    if (password.value !== confirmPassword.value) {
      errorMsg.value = 'Passwords do not match.'
      return
    }
  }
  if (isSetupMode.value && !setupToken.value.trim()) {
    errorMsg.value = 'Initial setup requires the setup token from /app/data/setup-token.'
    return
  }
  submitting.value = true
  try {
    if (isRecoverMode.value) {
      await auth.recover(username.value, recoveryCode.value, password.value)
    } else if (isRegisterMode.value) {
      await auth.register(username.value, password.value)
    } else if (isSetupMode.value) {
      await auth.setup(username.value, password.value, setupToken.value)
    } else {
      await auth.login(username.value, password.value)
    }
    password.value = ''
    confirmPassword.value = ''
    setupToken.value = ''
    recoveryCode.value = ''
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : 'Request failed. Please try again.'
  } finally {
    submitting.value = false
  }
}
</script>

<template>
  <div class="min-h-screen bg-[#f6f8f2] px-4 py-10 flex flex-col items-center justify-center">
    <div class="w-full max-w-md rounded-2xl border border-[#d4ded5] bg-white p-7 shadow-sm">
      <div class="flex items-center justify-between gap-3">
        <NuxtLink to="/" class="inline-flex items-center gap-2.5 text-[#142e2a] no-underline">
          <img src="/assets/mailisle.png" alt="MailIsle" width="36" height="36" class="rounded-[24%]">
          <div>
            <div class="text-lg font-bold leading-tight">MailIsle</div>
            <div class="text-xs text-[#52635c]">Web Mail Client</div>
          </div>
        </NuxtLink>
        <button
          type="button"
          class="text-xs text-[#52635c] hover:text-[#145a46] underline underline-offset-4"
          @click="showServerConfig = !showServerConfig"
        >
          {{ showServerConfig ? 'Hide Server' : 'Switch Server' }}
        </button>
      </div>

      <div v-if="showServerConfig" class="mt-4 rounded-xl border border-[#d4ded5] bg-[#f6f8f2] p-3">
        <label class="block text-xs font-semibold text-[#142e2a]" for="server-url">Gateway Server URL</label>
        <div class="mt-1.5 flex gap-2">
          <input
            id="server-url"
            v-model="serverUrlInput"
            type="url"
            placeholder="https://api.mailisle.com"
            class="min-w-0 flex-1 rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          >
          <button
            type="button"
            class="rounded-lg bg-[#145a46] px-3 py-1.5 text-xs font-semibold text-white hover:bg-[#104b3b]"
            :disabled="auth.checking"
            @click="applyServerUrl"
          >
            Connect
          </button>
        </div>
        <p class="mt-1.5 text-[11px] text-[#52635c]">
          Official cloud: <code>{{ auth.defaultApiBase }}</code>
        </p>
      </div>

      <div v-if="auth.checking" class="mt-6 rounded-xl bg-[#f6f8f2] px-4 py-5 text-center text-sm text-[#52635c]">
        Connecting to <code>{{ auth.apiBase }}</code> …
      </div>

      <div v-else-if="auth.statusError" class="mt-6 rounded-xl border border-[#e3c4b8] bg-[#fdf5f2] p-4 text-sm text-[#8a3a26]">
        <div class="font-semibold">Unable to reach MailIsle gateway</div>
        <div class="mt-1 text-xs">{{ auth.statusError }}</div>
        <button
          type="button"
          class="mt-3 rounded-lg border border-[#a7baac] bg-white px-3 py-1.5 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="auth.hydrate()"
        >
          Retry Connection
        </button>
      </div>

      <form v-else class="mt-6 space-y-4" @submit.prevent="handleSubmit">
        <div v-if="canRegister" class="grid grid-cols-2 gap-1 rounded-xl bg-[#eef3ee] p-1 text-xs font-semibold">
          <button
            type="button"
            class="rounded-lg py-1.5 transition"
            :class="!isRegisterMode ? 'bg-white text-[#142e2a] shadow-sm' : 'text-[#52635c] hover:text-[#142e2a]'"
            @click="registerMode = false; recoverMode = false; errorMsg = null"
          >
            Sign In
          </button>
          <button
            type="button"
            class="rounded-lg py-1.5 transition"
            :class="isRegisterMode ? 'bg-white text-[#142e2a] shadow-sm' : 'text-[#52635c] hover:text-[#142e2a]'"
            @click="registerMode = true; recoverMode = false; errorMsg = null"
          >
            Sign Up
          </button>
        </div>

        <div>
          <h1 class="text-xl font-bold text-[#142e2a]">
            {{ isRecoverMode ? 'Reset Your Password' : isRegisterMode ? 'Create MailIsle Account' : isSetupMode ? 'Initialize Admin Account' : 'Sign In to MailIsle' }}
          </h1>
          <p class="mt-1 text-xs text-[#52635c]">
            {{
              isRecoverMode
                ? 'Use the recovery code you saved from Account Security. All devices are signed out after a reset.'
                : isRegisterMode
                ? `Create an account on ${auth.apiBase} to sync mailboxes and drafts across devices.`
                : isSetupMode
                  ? 'This self-hosted instance is not initialized yet. Enter the token from /app/data/setup-token.'
                  : `Server: ${auth.apiBase}`
            }}
          </p>
        </div>

        <div>
          <label class="block text-xs font-semibold text-[#142e2a]" for="login-username">Username</label>
          <input
            id="login-username"
            v-model="username"
            type="text"
            autocomplete="username"
            required
            placeholder="3–100 letters, numbers, or . _ @ -"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          >
        </div>

        <div v-if="isRecoverMode">
          <label class="block text-xs font-semibold text-[#142e2a]" for="recovery-code">Recovery Code</label>
          <input
            id="recovery-code"
            v-model="recoveryCode"
            type="text"
            autocomplete="off"
            required
            placeholder="XXXX-XXXX-XXXX-XXXX-XXXX"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          >
        </div>

        <div>
          <label class="block text-xs font-semibold text-[#142e2a]" for="login-password">{{ isRecoverMode ? 'New Password' : 'Password' }}</label>
          <input
            id="login-password"
            v-model="password"
            type="password"
            :autocomplete="isSetupMode || isRegisterMode || isRecoverMode ? 'new-password' : 'current-password'"
            required
            :placeholder="isRegisterMode || isRecoverMode ? 'At least 8 characters' : 'Enter your password'"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          >
        </div>

        <div v-if="isRegisterMode || isRecoverMode">
          <label class="block text-xs font-semibold text-[#142e2a]" for="confirm-password">Confirm Password</label>
          <input
            id="confirm-password"
            v-model="confirmPassword"
            type="password"
            autocomplete="new-password"
            required
            placeholder="Re-enter your password"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          >
        </div>

        <div v-if="isSetupMode">
          <label class="block text-xs font-semibold text-[#142e2a]" for="setup-token">Setup Token</label>
          <input
            id="setup-token"
            v-model="setupToken"
            type="password"
            required
            placeholder="Read from /app/data/setup-token"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          >
        </div>

        <div v-if="errorMsg" class="rounded-lg border border-[#e3c4b8] bg-[#fdf5f2] px-3 py-2 text-xs text-[#8a3a26]">
          {{ errorMsg }}
        </div>

        <button
          type="submit"
          class="w-full rounded-lg bg-[#145a46] px-4 py-2.5 text-sm font-semibold text-white transition hover:bg-[#104b3b] disabled:opacity-60"
          :disabled="submitting || Boolean(socialPending)"
        >
          {{ submitting ? 'Working…' : isRecoverMode ? 'Reset Password & Sign In' : isRegisterMode ? 'Create Account & Sign In' : isSetupMode ? 'Initialize & Sign In' : 'Sign In' }}
        </button>

        <button
          v-if="auth.passwordRecovery && !isSetupMode && !isRegisterMode"
          type="button"
          class="block w-full text-center text-xs font-semibold text-[#145a46] hover:underline"
          @click="recoverMode = !recoverMode; errorMsg = null"
        >
          {{ isRecoverMode ? 'Back to Sign In' : 'Forgot password?' }}
        </button>

        <template v-if="visibleSocialProviders.length > 0">
          <div class="relative flex items-center py-1">
            <div class="flex-grow border-t border-[#d4ded5]" />
            <span class="mx-3 flex-shrink text-xs text-[#52635c]">or continue with</span>
            <div class="flex-grow border-t border-[#d4ded5]" />
          </div>

          <div v-if="socialPending" class="flex items-center justify-between gap-2 rounded-lg border border-[#d4ded5] bg-[#f6f8f2] px-3 py-2 text-xs text-[#142e2a]">
            <span>Waiting for {{ socialPending === 'apple' ? 'Apple' : 'Google' }} sign-in in the browser window…</span>
            <button
              type="button"
              class="shrink-0 font-semibold text-[#145a46] hover:underline"
              @click="cancelSocialAuth"
            >
              Cancel
            </button>
          </div>

          <div class="space-y-2">
            <button
              v-if="visibleSocialProviders.includes('apple')"
              type="button"
              class="flex w-full items-center justify-center gap-2 rounded-lg bg-[#141715] px-4 py-2.5 text-sm font-semibold text-white transition hover:bg-black disabled:opacity-60"
              :disabled="submitting || Boolean(socialPending)"
              @click="startSocialSignIn('apple')"
            >
              <svg class="h-4 w-4 fill-current" viewBox="0 0 24 24" aria-hidden="true">
                <path d="M16.365 1.43c0 1.14-.493 2.27-1.177 3.08-.744.9-1.99 1.57-2.987 1.57-.12 0-.23-.02-.3-.03-.01-.06-.04-.22-.04-.39 0-1.15.572-2.27 1.206-2.98.804-.94 2.142-1.64 3.248-1.68.03.13.05.28.05.43zm4.565 15.71c-.03.07-.463 1.58-1.518 3.12-.945 1.34-1.94 2.71-3.43 2.71-1.517 0-1.9-.88-3.63-.88-1.698 0-2.302.91-3.67.91-1.377 0-2.332-1.26-3.428-2.8-1.287-1.82-2.323-4.63-2.323-7.28 0-4.28 2.797-6.55 5.552-6.55 1.448 0 2.675.95 3.6.95.865 0 2.222-1.01 3.902-1.01.613 0 2.886.06 4.374 2.19-.13.09-2.383 1.37-2.383 4.19 0 3.26 2.854 4.42 2.955 4.45z" />
              </svg>
              <span>Continue with Apple</span>
            </button>

            <button
              v-if="visibleSocialProviders.includes('google')"
              type="button"
              class="flex w-full items-center justify-center gap-2 rounded-lg border border-[#b9cabd] bg-white px-4 py-2.5 text-sm font-semibold text-[#142e2a] transition hover:bg-[#f6f8f2] disabled:opacity-60"
              :disabled="submitting || Boolean(socialPending)"
              @click="startSocialSignIn('google')"
            >
              <svg class="h-4 w-4" viewBox="0 0 24 24" aria-hidden="true">
                <path fill="#4285F4" d="M23.745 12.27c0-.7-.06-1.4-.19-2.07H12v4.51h6.6c-.29 1.52-1.14 2.82-2.4 3.68v3.05h3.88c2.27-2.09 3.665-5.17 3.665-9.17z" />
                <path fill="#34A853" d="M12 24c3.24 0 5.95-1.08 7.93-2.91l-3.88-3.05c-1.08.72-2.45 1.16-4.05 1.16-3.12 0-5.77-2.11-6.72-4.96H1.29v3.14C3.26 21.3 7.31 24 12 24z" />
                <path fill="#FBBC05" d="M5.28 14.24c-.24-.72-.38-1.49-.38-2.24s.14-1.52.38-2.24V6.62H1.29C.47 8.24 0 10.06 0 12s.47 3.76 1.29 5.38l3.99-3.14z" />
                <path fill="#EA4335" d="M12 4.75c1.77 0 3.35.61 4.6 1.8l3.42-3.42C17.95 1.19 15.24 0 12 0 7.31 0 3.26 2.7 1.29 6.62l3.99 3.14c.95-2.85 3.6-4.96 6.72-4.96z" />
              </svg>
              <span>Continue with Google</span>
            </button>
          </div>
        </template>

        <button
          v-if="auth.demoEnabled && !isSetupMode"
          type="button"
          class="flex w-full items-center justify-center gap-2 rounded-lg border border-[#145a46] bg-[#eef8f1] px-4 py-2.5 text-sm font-semibold text-[#145a46] transition hover:bg-[#e1f3e7] disabled:opacity-60"
          :disabled="submitting || demoPending || Boolean(socialPending)"
          @click="handleEnterDemo"
        >
          <span>{{ demoPending ? 'Opening Live Demo…' : 'Try Live Demo (No Sign-Up · Read-Only)' }}</span>
        </button>

        <p class="text-[11px] leading-relaxed text-[#52635c]">
          This account authenticates with your MailIsle gateway and stays separate from your mailbox passwords. Provider credentials are encrypted with AES-GCM at rest.
        </p>
      </form>
    </div>

    <div class="mt-5 flex flex-wrap items-center justify-center gap-4 text-xs text-[#52635c]">
      <NuxtLink to="/" class="hover:underline">Home</NuxtLink>
      <a href="https://apps.apple.com/app/id6846308443" target="_blank" rel="noopener noreferrer" class="hover:underline">App Store</a>
      <a href="https://play.google.com/store/apps/details?id=ac.answer.mailisle" target="_blank" rel="noopener noreferrer" class="hover:underline">Google Play</a>
      <NuxtLink to="/privacy" class="hover:underline">Privacy</NuxtLink>
      <NuxtLink to="/terms" class="hover:underline">Terms</NuxtLink>
      <NuxtLink to="/support" class="hover:underline">Support</NuxtLink>
    </div>
  </div>
</template>
