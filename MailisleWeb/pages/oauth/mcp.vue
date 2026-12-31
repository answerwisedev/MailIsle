<script setup lang="ts">
import { useAuthStore } from '~/stores/auth'
import type { AccountView, ApiTokenScope, McpOAuthClientInfoView } from '~/types/mailisle'

definePageMeta({ layout: false })

const route = useRoute()
const auth = useAuthStore()
const { t } = useI18n()

useHead({
  title: computed(() => t('Authorize AI Access', '授权 AI 应用访问'))
})

const username = ref('')
const password = ref('')
const clientInfo = ref<McpOAuthClientInfoView | null>(null)
const selectedScopes = ref<ApiTokenScope[]>(['read', 'draft'])
const accounts = ref<AccountView[]>([])
const restrictAccounts = ref(false)
const selectedAccountIds = ref<string[]>([])
const loading = ref(true)
const busy = ref(false)
const socialPending = ref<string | null>(null)
const errorMsg = ref('')
let socialCancelled = false
let socialPopup: Window | null = null

const clientId = computed(() => String(route.query.client_id || ''))
const redirectUri = computed(() => String(route.query.redirect_uri || ''))
const scopeParam = computed(() => String(route.query.scope || ''))
const codeChallenge = computed(() => String(route.query.code_challenge || ''))
const codeChallengeMethod = computed(() => String(route.query.code_challenge_method || 'S256'))
const stateParam = computed(() => String(route.query.state || ''))
const visibleSocialProviders = computed(() =>
  auth.socialProviders.filter((p) => p === 'google' || p === 'apple')
)

const scopeOptions: { value: ApiTokenScope; labelEn: string; labelZh: string; descEn: string; descZh: string; caution?: boolean }[] = [
  { value: 'read', labelEn: 'Read', labelZh: '只读', descEn: 'List inbox, folders, search mail, read bodies & attachments', descZh: '查看收件箱、文件夹、全文搜索、阅读正文与附件' },
  { value: 'triage', labelEn: 'Triage', labelZh: '整理', descEn: 'Mark read, star, archive, trash, apply labels', descZh: '标已读、星标、归档、移废纸篓、打标签' },
  { value: 'draft', labelEn: 'Draft', labelZh: '起草草稿', descEn: 'Save reply drafts for your manual review & send', descZh: '生成邮件与回复草稿，由你确认后手动发送（推荐）' },
  { value: 'send', labelEn: 'Send', labelZh: '直接发信', descEn: 'Send emails directly without manual review', descZh: '允许该应用直接发送邮件（谨慎开启）', caution: true }
]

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

async function loadClientInfo() {
  errorMsg.value = ''
  if (!clientId.value || !redirectUri.value || !codeChallenge.value) {
    errorMsg.value = t('Missing required OAuth 2.1 parameters.', '缺少必填的 OAuth 2.1 授权参数。')
    loading.value = false
    return
  }
  if (!auth.isAuthenticated) {
    loading.value = false
    return
  }
  loading.value = true
  try {
    const info = await auth.api.getMcpOAuthClientInfo({
      clientId: clientId.value,
      redirectUri: redirectUri.value,
      scope: scopeParam.value,
      codeChallenge: codeChallenge.value,
      codeChallengeMethod: codeChallengeMethod.value
    })
    clientInfo.value = info
    // Keep 'send' opt-in unless explicitly checked by the user.
    const safeDefaults = info.requestedScopes.filter(s => s !== 'send')
    selectedScopes.value = safeDefaults.length > 0 ? safeDefaults : ['read']
    accounts.value = await auth.api.listAccounts().catch(() => [])
    selectedAccountIds.value = accounts.value.map(a => a.id)
    restrictAccounts.value = false
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : t('Invalid authorization request.', '授权请求无效。')
  } finally {
    loading.value = false
  }
}

async function handleSignIn() {
  if (!username.value.trim() || !password.value) return
  busy.value = true
  errorMsg.value = ''
  try {
    await auth.login(username.value.trim(), password.value)
    password.value = ''
    await loadClientInfo()
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : t('Sign-in failed.', '登录失败。')
  } finally {
    busy.value = false
  }
}

async function startSocialSignIn(provider: string) {
  if (busy.value || socialPending.value) return
  errorMsg.value = ''
  socialCancelled = false
  socialPending.value = provider
  try {
    const started = await auth.api.startSocialAuth(provider)
    socialPopup = window.open(
      started.authorizeUrl,
      'mailisle_mcp_social_auth',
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
        await loadClientInfo()
        return
      }
      if (poll.status === 'FAILED' || poll.status === 'EXPIRED') {
        errorMsg.value = poll.error || t('Sign-in did not complete. Please try again.', '第三方登录未完成，请重试。')
        return
      }
    }
    errorMsg.value = t('Sign-in timed out. Please try again.', '登录已超时，请重试。')
  } catch (err) {
    if (!socialCancelled) {
      errorMsg.value = err instanceof Error ? err.message : t('Social sign-in failed.', '第三方登录失败。')
    }
  } finally {
    if (!socialCancelled) {
      socialPending.value = null
    }
  }
}

function toggleScope(scope: ApiTokenScope) {
  if (selectedScopes.value.includes(scope)) {
    selectedScopes.value = selectedScopes.value.filter(s => s !== scope)
  } else {
    selectedScopes.value = [...selectedScopes.value, scope]
  }
}

function toggleAccount(id: string) {
  if (selectedAccountIds.value.includes(id)) {
    selectedAccountIds.value = selectedAccountIds.value.filter(x => x !== id)
  } else {
    selectedAccountIds.value = [...selectedAccountIds.value, id]
  }
}

async function approve() {
  if (!clientInfo.value || selectedScopes.value.length === 0) return
  if (restrictAccounts.value && selectedAccountIds.value.length === 0) {
    errorMsg.value = t('Select at least one mailbox, or allow all mailboxes.', '请至少勾选一个允许访问的邮箱，或选择全部邮箱。')
    return
  }
  busy.value = true
  errorMsg.value = ''
  try {
    const allowedAccountIds = restrictAccounts.value ? selectedAccountIds.value : []
    const res = await auth.api.approveMcpOAuth({
      clientId: clientInfo.value.clientId,
      redirectUri: clientInfo.value.redirectUri,
      scopes: selectedScopes.value,
      allowedAccountIds,
      codeChallenge: codeChallenge.value,
      codeChallengeMethod: codeChallengeMethod.value,
      state: stateParam.value || undefined
    })
    window.location.href = res.redirectUrl
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : t('Authorization failed.', '授权失败。')
    busy.value = false
  }
}

function deny() {
  if (!redirectUri.value) {
    window.location.href = '/app'
    return
  }
  const sep = redirectUri.value.includes('?') ? '&' : '?'
  const statePart = stateParam.value ? `&state=${encodeURIComponent(stateParam.value)}` : ''
  window.location.href = `${redirectUri.value}${sep}error=access_denied${statePart}`
}

async function switchAccount() {
  if (busy.value) return
  busy.value = true
  errorMsg.value = ''
  try {
    await auth.logout()
    clientInfo.value = null
  } finally {
    busy.value = false
  }
}

onMounted(async () => {
  await auth.hydrate()
  await loadClientInfo()
})

onBeforeUnmount(cancelSocialAuth)
</script>

<template>
  <main class="flex min-h-screen items-center justify-center bg-[#f3f6f1] p-4 text-[#142e2a]">
    <div class="w-full max-w-md space-y-5 rounded-2xl border border-[#d4ded5] bg-white p-6 shadow-xl">
      <div class="space-y-1">
        <div class="flex items-center gap-2">
          <img src="/assets/mailisle.png" alt="MailIsle" class="h-8 w-8 rounded-lg">
          <h1 class="text-lg font-bold">{{ t('Authorize AI Access', '授权 AI 应用访问 MailIsle') }}</h1>
        </div>
        <p class="text-xs text-[#52635c]">
          {{ t('Grant scoped MCP access to your MailIsle mailboxes. Mailbox passwords and permanent deletion are never exposed.', '为外部 AI 应用授予受控的 MCP 权限。邮箱密码与永久删除操作永不对外暴露。') }}
        </p>
      </div>

      <p v-if="errorMsg" role="alert" class="rounded-lg border border-[#e3c4b8] bg-[#fdf5f2] px-3 py-2 text-xs text-[#8a3a26]">
        {{ errorMsg }}
      </p>

      <div v-if="loading" class="py-6 text-center text-sm text-[#52635c]">
        {{ t('Validating authorization request…', '正在校验授权请求…') }}
      </div>

      <div v-else-if="!auth.isAuthenticated" class="space-y-4">
        <p class="text-xs text-[#52635c]">{{ t('Sign in to your MailIsle account to continue:', '请先登录你的信屿账户以继续授权：') }}</p>

        <div v-if="visibleSocialProviders.length > 0" class="space-y-2">
          <button
            v-for="provider in visibleSocialProviders"
            :key="provider"
            type="button"
            :disabled="busy || !!socialPending"
            class="flex w-full items-center justify-center gap-2 rounded-lg border border-[#b9cabd] bg-white px-4 py-2 text-sm font-semibold text-[#142e2a] hover:bg-[#f6f8f2] disabled:opacity-60"
            @click="startSocialSignIn(provider)"
          >
            <span v-if="socialPending === provider">{{ t('Waiting for sign-in…', '等待第三方登录完成…') }}</span>
            <span v-else>{{ provider === 'google' ? t('Continue with Google', '使用 Google 登录') : t('Continue with Apple', '使用 Apple 登录') }}</span>
          </button>
          <button
            v-if="socialPending"
            type="button"
            class="w-full text-center text-xs text-[#52635c] underline"
            @click="cancelSocialAuth"
          >
            {{ t('Cancel sign-in', '取消登录') }}
          </button>
          <div class="flex items-center gap-2 py-1 text-[11px] text-[#52635c]">
            <span class="h-px flex-1 bg-[#d4ded5]" />
            <span>{{ t('or username', '或使用用户名') }}</span>
            <span class="h-px flex-1 bg-[#d4ded5]" />
          </div>
        </div>

        <form class="space-y-3" @submit.prevent="handleSignIn">
          <input
            v-model="username"
            type="text"
            autocomplete="username"
            required
            :placeholder="t('Username', '用户名')"
            class="w-full rounded-lg border border-[#b9cabd] px-3 py-2 text-sm focus:border-[#145a46] focus:outline-none"
          >
          <input
            v-model="password"
            type="password"
            autocomplete="current-password"
            required
            :placeholder="t('Password', '密码')"
            class="w-full rounded-lg border border-[#b9cabd] px-3 py-2 text-sm focus:border-[#145a46] focus:outline-none"
          >
          <button
            type="submit"
            :disabled="busy || !!socialPending"
            class="w-full rounded-lg bg-[#145a46] px-4 py-2 text-sm font-semibold text-white hover:bg-[#104b3b] disabled:opacity-60"
          >
            {{ t('Sign In & Continue', '登录并继续') }}
          </button>
        </form>
      </div>

      <div v-else-if="clientInfo" class="space-y-4">
        <div class="rounded-xl border border-[#d4ded5] bg-[#f6f8f2] p-3.5 text-xs">
          <div class="font-semibold text-[#142e2a]">{{ clientInfo.clientName }}</div>
          <div class="mt-1 truncate font-mono text-[11px] text-[#52635c]">{{ clientInfo.redirectUri }}</div>
          <div class="mt-1 flex items-center justify-between gap-2 text-[11px] text-[#52635c]">
            <span>{{ t('Signed in as', '当前账号：') }} <strong class="text-[#142e2a]">{{ auth.owner?.username }}</strong></span>
            <button
              type="button"
              :disabled="busy"
              class="shrink-0 font-medium text-[#145a46] underline hover:text-[#104b3b] disabled:opacity-60"
              @click="switchAccount"
            >
              {{ t('Switch account', '切换账号') }}
            </button>
          </div>
        </div>

        <div class="space-y-2">
          <div class="text-xs font-semibold">{{ t('Select permissions to grant:', '选择要授予的权限范围：') }}</div>
          <label
            v-for="opt in scopeOptions"
            :key="opt.value"
            class="flex cursor-pointer items-start gap-2 rounded-lg border px-3 py-2 text-xs transition"
            :class="selectedScopes.includes(opt.value) ? 'border-[#145a46] bg-[#f6f8f2]' : 'border-[#d4ded5] bg-white'"
          >
            <input
              type="checkbox"
              class="mt-0.5"
              :checked="selectedScopes.includes(opt.value)"
              :disabled="busy"
              @change="toggleScope(opt.value)"
            >
            <span>
              <strong :class="opt.caution ? 'text-[#8a3a26]' : 'text-[#142e2a]'">{{ t(opt.labelEn, opt.labelZh) }}</strong>
              <span class="block text-[11px] text-[#52635c]">{{ t(opt.descEn, opt.descZh) }}</span>
            </span>
          </label>
        </div>

        <div v-if="accounts.length > 1" class="space-y-2 border-t border-[#d4ded5] pt-3">
          <div class="flex items-center justify-between gap-2 text-xs">
            <span class="font-semibold">{{ t('Mailboxes accessible to this AI app:', '允许访问的邮箱范围：') }}</span>
            <label class="flex cursor-pointer items-center gap-1.5 text-[11px] text-[#52635c]">
              <input v-model="restrictAccounts" type="checkbox" :disabled="busy">
              <span>{{ t('Restrict to specific mailboxes', '仅限指定邮箱') }}</span>
            </label>
          </div>
          <p v-if="!restrictAccounts" class="text-[11px] text-[#52635c]">
            {{ t('All connected mailboxes (including future ones). Check above to isolate specific mailboxes such as Work only.', '默认允许访问全部已连接邮箱；勾选上方可隔离为仅允许访问工作邮箱等指定账号。') }}
          </p>
          <div v-else class="space-y-1.5">
            <label
              v-for="acc in accounts"
              :key="acc.id"
              class="flex cursor-pointer items-center gap-2 rounded-lg border px-3 py-1.5 text-xs transition"
              :class="selectedAccountIds.includes(acc.id) ? 'border-[#145a46] bg-[#f6f8f2]' : 'border-[#d4ded5] bg-white'"
            >
              <input
                type="checkbox"
                :checked="selectedAccountIds.includes(acc.id)"
                :disabled="busy"
                @change="toggleAccount(acc.id)"
              >
              <span class="min-w-0 truncate">
                <strong class="text-[#142e2a]">{{ acc.name }}</strong>
                <span class="ml-1.5 text-[11px] text-[#52635c]">{{ acc.email }}</span>
              </span>
            </label>
          </div>
        </div>

        <div class="flex gap-2 pt-2">
          <button
            type="button"
            :disabled="busy"
            class="flex-1 rounded-lg border border-[#c3d3c6] bg-white px-4 py-2 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
            @click="deny"
          >
            {{ t('Deny', '拒绝') }}
          </button>
          <button
            type="button"
            :disabled="busy || selectedScopes.length === 0"
            class="flex-1 rounded-lg bg-[#145a46] px-4 py-2 text-xs font-semibold text-white hover:bg-[#104b3b] disabled:opacity-60"
            @click="approve"
          >
            {{ t('Approve & Connect', '确认授权') }}
          </button>
        </div>
      </div>
    </div>
  </main>
</template>
