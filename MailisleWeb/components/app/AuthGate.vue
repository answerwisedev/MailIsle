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
    errorMsg.value = '实例地址必须以 https:// 或 http:// 开头'
    return
  }
  auth.setApiBase(trimmed)
  await auth.hydrate()
}

async function handleSubmit() {
  errorMsg.value = null
  if (!username.value.trim() || !password.value) {
    errorMsg.value = '请填写用户名和密码 / Please enter username and password'
    return
  }
  if (isRegisterMode.value) {
    if (password.value.length < 8) {
      errorMsg.value = '密码至少需要 8 个字符 / Password must be at least 8 characters'
      return
    }
    if (password.value !== confirmPassword.value) {
      errorMsg.value = '两次输入的密码不一致 / Passwords do not match'
      return
    }
  }
  if (isSetupMode.value && !setupToken.value.trim()) {
    errorMsg.value = '首次初始化需要填写后端 /app/data/setup-token 中的口令'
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
    errorMsg.value = err instanceof Error ? err.message : '操作失败，请重试'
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
          <img src="/assets/mailisle.png" alt="信屿" width="36" height="36" class="rounded-[24%]">
          <div>
            <div class="text-lg font-bold leading-tight">信屿 MailIsle</div>
            <div class="text-xs text-[#52635c]">Web 邮件客户端</div>
          </div>
        </NuxtLink>
        <button
          type="button"
          class="text-xs text-[#52635c] hover:text-[#145a46] underline underline-offset-4"
          @click="showServerConfig = !showServerConfig"
        >
          {{ showServerConfig ? '收起实例设置' : '切换实例地址' }}
        </button>
      </div>

      <div v-if="showServerConfig" class="mt-4 rounded-xl border border-[#d4ded5] bg-[#f6f8f2] p-3">
        <label class="block text-xs font-semibold text-[#142e2a]" for="server-url">后端实例地址</label>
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
            连接
          </button>
        </div>
        <p class="mt-1.5 text-[11px] text-[#52635c]">
          默认实例：<code>{{ auth.defaultApiBase }}</code>
        </p>
      </div>

      <div v-if="auth.checking" class="mt-6 rounded-xl bg-[#f6f8f2] px-4 py-5 text-center text-sm text-[#52635c]">
        正在连接网关 <code>{{ auth.apiBase }}</code> …
      </div>

      <div v-else-if="auth.statusError" class="mt-6 rounded-xl border border-[#e3c4b8] bg-[#fdf5f2] p-4 text-sm text-[#8a3a26]">
        <div class="font-semibold">无法连接到后端网关</div>
        <div class="mt-1 text-xs">{{ auth.statusError }}</div>
        <button
          type="button"
          class="mt-3 rounded-lg border border-[#a7baac] bg-white px-3 py-1.5 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="auth.hydrate()"
        >
          重试连接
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
            登录 / Sign In
          </button>
          <button
            type="button"
            class="rounded-lg py-1.5 transition"
            :class="isRegisterMode ? 'bg-white text-[#142e2a] shadow-sm' : 'text-[#52635c] hover:text-[#142e2a]'"
            @click="registerMode = true; errorMsg = null"
          >
            注册 / Sign Up
          </button>
        </div>

        <div>
          <h1 class="text-xl font-bold text-[#142e2a]">
            {{ isRegisterMode ? '注册信屿账户 · Create Account' : isSetupMode ? '首次初始化管理账户' : '登录信屿 · Sign In' }}
          </h1>
          <p class="mt-1 text-xs text-[#52635c]">
            {{
              isRegisterMode
                ? `在 ${auth.apiBase} 创建账户，跨设备同步邮箱与草稿。`
                : isSetupMode
                  ? '此实例尚未初始化。请使用后端数据目录 setup-token 创建首个管理账户。'
                  : `连接实例：${auth.apiBase}`
            }}
          </p>
        </div>

        <div>
          <label class="block text-xs font-semibold text-[#142e2a]" for="login-username">用户名 / Username</label>
          <input
            id="login-username"
            v-model="username"
            type="text"
            autocomplete="username"
            required
            placeholder="3–100 位字母、数字或 . _ @ -"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          >
        </div>

        <div>
          <label class="block text-xs font-semibold text-[#142e2a]" for="login-password">密码 / Password</label>
          <input
            id="login-password"
            v-model="password"
            type="password"
            :autocomplete="isSetupMode || isRegisterMode ? 'new-password' : 'current-password'"
            required
            :placeholder="isRegisterMode ? '至少 8 位密码 / At least 8 characters' : '输入登录密码'"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          >
        </div>

        <div v-if="isRegisterMode">
          <label class="block text-xs font-semibold text-[#142e2a]" for="confirm-password">确认密码 / Confirm Password</label>
          <input
            id="confirm-password"
            v-model="confirmPassword"
            type="password"
            autocomplete="new-password"
            required
            placeholder="再次输入密码 / Re-enter password"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          >
        </div>

        <div v-if="isSetupMode">
          <label class="block text-xs font-semibold text-[#142e2a]" for="setup-token">初始化口令（setup-token）</label>
          <input
            id="setup-token"
            v-model="setupToken"
            type="password"
            required
            placeholder="从后端 /app/data/setup-token 读取"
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
          {{ submitting ? '处理中…' : isRegisterMode ? '创建账户并登录 / Create Account' : isSetupMode ? '创建管理账户并登录' : '登录 / Sign In' }}
        </button>

        <p class="text-[11px] leading-relaxed text-[#52635c]">
          该账户用于登录当前信屿实例，与真实邮箱密码独立；邮箱凭据仅由后端加密保管。
        </p>
      </form>
    </div>

    <div class="mt-5 flex flex-wrap items-center justify-center gap-4 text-xs text-[#52635c]">
      <NuxtLink to="/" class="hover:underline">首页 / Home</NuxtLink>
      <NuxtLink to="/privacy" class="hover:underline">隐私政策 / Privacy</NuxtLink>
      <NuxtLink to="/terms" class="hover:underline">条款 / Terms</NuxtLink>
      <NuxtLink to="/support" class="hover:underline">支持 / Support</NuxtLink>
    </div>
  </div>
</template>
