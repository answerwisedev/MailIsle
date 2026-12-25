<script setup lang="ts">
import { useAuthStore } from '~/stores/auth'

const auth = useAuthStore()

const username = ref('')
const password = ref('')
const confirmPassword = ref('')
const setupToken = ref('')
const registerMode = ref(false)
const showServerConfig = ref(false)
const serverUrlInput = ref(auth.apiBase)
const submitting = ref(false)
const errorMsg = ref<string | null>(null)

watch(() => auth.apiBase, (val) => {
  serverUrlInput.value = val
})

const isSetupMode = computed(() => auth.initialized === false && !auth.allowRegistration)
const canRegister = computed(() => auth.allowRegistration)
const isRegisterMode = computed(() => canRegister.value && (registerMode.value || auth.initialized === false))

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
  if (isRegisterMode.value) {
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
    if (isRegisterMode.value) {
      await auth.register(username.value, password.value)
    } else if (isSetupMode.value) {
      await auth.setup(username.value, password.value, setupToken.value)
    } else {
      await auth.login(username.value, password.value)
    }
    password.value = ''
    confirmPassword.value = ''
    setupToken.value = ''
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
            @click="registerMode = false; errorMsg = null"
          >
            Sign In
          </button>
          <button
            type="button"
            class="rounded-lg py-1.5 transition"
            :class="isRegisterMode ? 'bg-white text-[#142e2a] shadow-sm' : 'text-[#52635c] hover:text-[#142e2a]'"
            @click="registerMode = true; errorMsg = null"
          >
            Sign Up
          </button>
        </div>

        <div>
          <h1 class="text-xl font-bold text-[#142e2a]">
            {{ isRegisterMode ? 'Create MailIsle Account' : isSetupMode ? 'Initialize Admin Account' : 'Sign In to MailIsle' }}
          </h1>
          <p class="mt-1 text-xs text-[#52635c]">
            {{
              isRegisterMode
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

        <div>
          <label class="block text-xs font-semibold text-[#142e2a]" for="login-password">Password</label>
          <input
            id="login-password"
            v-model="password"
            type="password"
            :autocomplete="isSetupMode || isRegisterMode ? 'new-password' : 'current-password'"
            required
            :placeholder="isRegisterMode ? 'At least 8 characters' : 'Enter your password'"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          >
        </div>

        <div v-if="isRegisterMode">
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
          :disabled="submitting"
        >
          {{ submitting ? 'Working…' : isRegisterMode ? 'Create Account & Sign In' : isSetupMode ? 'Initialize & Sign In' : 'Sign In' }}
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
