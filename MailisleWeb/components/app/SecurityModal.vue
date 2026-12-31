<script setup lang="ts">
import { useAuthStore } from '~/stores/auth'
import { useMailStore } from '~/stores/mail'
import type { AccountSecurity, ApiTokenScope, ApiTokenView, McpAuditLogView, McpOAuthGrantView } from '~/types/mailisle'

const emit = defineEmits<{ close: [] }>()
const auth = useAuthStore()
const mail = useMailStore()
const { t } = useI18n()

const activeTab = ref<'security' | 'mcp'>('security')
const security = ref<AccountSecurity | null>(null)
const currentPassword = ref('')
const newPassword = ref('')
const confirmPassword = ref('')
const recoveryCode = ref('')
const deleteConfirmed = ref(false)
const verified = ref(false)
const busy = ref(false)
const waiting = ref<string | null>(null)
const errorMsg = ref('')
const notice = ref('')
let popup: Window | null = null
// Bumped on cancel or a new attempt, so an old poll loop stops itself.
let attempt = 0

// AI / MCP Access Token, OAuth Grants & Audit Log state
const apiTokens = ref<ApiTokenView[]>([])
const oauthGrants = ref<McpOAuthGrantView[]>([])
const auditLogs = ref<McpAuditLogView[]>([])
const tokenName = ref('')
const tokenScopes = ref<ApiTokenScope[]>(['read', 'draft'])
const tokenAccountIds = ref<string[]>([])
const createdPlainToken = ref('')
const copiedKey = ref('')
const jsonFormat = ref<'standard' | 'vscode'>('standard')

const mcpEndpointUrl = computed(() => `${auth.apiBase.replace(/\/+$/, '')}/api/v1/mcp`)
const authHeaderValue = computed(() => `Bearer ${createdPlainToken.value || 'YOUR_MAILISLE_API_TOKEN'}`)
const mcpConfigJson = computed(() => {
  if (jsonFormat.value === 'vscode') {
    return JSON.stringify({
      servers: {
        mailisle: {
          type: 'http',
          url: mcpEndpointUrl.value,
          headers: {
            Authorization: authHeaderValue.value
          }
        }
      }
    }, null, 2)
  }
  return JSON.stringify({
    mcpServers: {
      mailisle: {
        url: mcpEndpointUrl.value,
        headers: {
          Authorization: authHeaderValue.value
        }
      }
    }
  }, null, 2)
})

const scopeOptions: { value: ApiTokenScope; labelEn: string; labelZh: string; descEn: string; descZh: string; caution?: boolean }[] = [
  { value: 'read', labelEn: 'Read', labelZh: '只读', descEn: 'List inbox, search mail, read bodies & history', descZh: '查看收件箱、全文搜索、阅读正文与往来记录' },
  { value: 'triage', labelEn: 'Triage', labelZh: '整理', descEn: 'Mark read, star, archive, trash, apply labels', descZh: '标已读、星标、归档、移废纸篓、打标签' },
  { value: 'draft', labelEn: 'Draft', labelZh: '起草草稿', descEn: 'Save reply drafts for you to review & send', descZh: '让 AI 写好草稿，由你确认后手动发送（推荐）' },
  { value: 'send', labelEn: 'Send', labelZh: '直接发信', descEn: 'Send emails directly without manual review', descZh: '允许 AI 直接发送邮件（默认关闭，谨慎开启）', caution: true }
]

const ready = computed(() => !busy.value && !waiting.value && security.value !== null &&
  (verified.value || (security.value.hasPassword && currentPassword.value !== '')))

function report(err: unknown) {
  errorMsg.value = err instanceof Error ? err.message : t('Request failed', '操作失败')
}

async function run(action: () => Promise<void>) {
  if (busy.value) return
  busy.value = true
  errorMsg.value = ''
  notice.value = ''
  try {
    await action()
    if (auth.isAuthenticated) {
      security.value = await auth.api.accountSecurity()
      apiTokens.value = await auth.api.listApiTokens().catch(() => apiTokens.value)
      oauthGrants.value = await auth.api.listMcpOAuthGrants().catch(() => oauthGrants.value)
      auditLogs.value = await auth.api.listMcpAuditLogs(25).catch(() => auditLogs.value)
    }
  } catch (err) {
    report(err)
  } finally {
    busy.value = false
  }
}

function toggleScope(scope: ApiTokenScope) {
  if (tokenScopes.value.includes(scope)) {
    tokenScopes.value = tokenScopes.value.filter(s => s !== scope)
  } else {
    tokenScopes.value = [...tokenScopes.value, scope]
  }
}

function toggleTokenAccount(id: string) {
  if (tokenAccountIds.value.includes(id)) {
    tokenAccountIds.value = tokenAccountIds.value.filter(x => x !== id)
  } else {
    tokenAccountIds.value = [...tokenAccountIds.value, id]
  }
}

function formatAllowedAccounts(ids?: string[]) {
  if (!ids || ids.length === 0) return t('All mailboxes', '全部邮箱')
  const names = ids.map(id => mail.accounts.find(a => a.id === id)?.name || id.slice(0, 8))
  return t(`Only: ${names.join(', ')}`, `仅限：${names.join('、')}`)
}

async function createToken() {
  const name = tokenName.value.trim() || 'AI Assistant'
  if (tokenScopes.value.length === 0) {
    errorMsg.value = t('Select at least one permission scope.', '请至少勾选一项权限。')
    return
  }
  await run(async () => {
    const created = await auth.api.createApiToken({
      name,
      scopes: tokenScopes.value,
      allowedAccountIds: tokenAccountIds.value
    })
    createdPlainToken.value = created.plainToken
    tokenName.value = ''
    tokenAccountIds.value = []
    notice.value = t('API token created. Copy it now — it will not be shown again.', 'API 令牌已生成，请立即复制保存，关闭后不再显示。')
  })
}

async function revokeToken(id: string) {
  await run(async () => {
    await auth.api.revokeApiToken(id)
    notice.value = t('API token revoked.', 'API 令牌已吊销。')
  })
}

async function revokeOAuthGrant(id: string) {
  await run(async () => {
    await auth.api.revokeMcpOAuthGrant(id)
    notice.value = t('OAuth client access revoked.', '已撤销该 OAuth 应用授权。')
  })
}

async function refreshAuditLogs() {
  if (!auth.isAuthenticated) return
  auditLogs.value = await auth.api.listMcpAuditLogs(25).catch(() => auditLogs.value)
}

async function copyText(key: string, text: string) {
  try {
    await navigator.clipboard.writeText(text)
    copiedKey.value = key
    setTimeout(() => {
      if (copiedKey.value === key) copiedKey.value = ''
    }, 2000)
  } catch {
    errorMsg.value = t('Copy failed, please select and copy manually.', '复制失败，请手动选中复制。')
  }
}

function formatTokenDate(ts?: number | null) {
  if (!ts) return t('Never', '从未使用')
  return new Date(ts).toLocaleString()
}

function cancelVerification() {
  attempt++
  waiting.value = null
  popup?.close()
  popup = null
}

async function verify(provider: string) {
  cancelVerification()
  const current = attempt
  waiting.value = provider
  errorMsg.value = ''
  notice.value = ''
  // Open during the click; browsers block windows opened after an await.
  popup = window.open('', 'mailisle_reauth', 'width=520,height=680')
  try {
    if (!popup) throw new Error(t('Allow pop-ups for this site and try again.', '请允许本站弹出窗口后重试。'))
    const started = await auth.api.startReauthentication(provider)
    if (current !== attempt) return
    popup.location.href = started.authorizeUrl
    while (Date.now() < started.expiresAt) {
      await new Promise(resolve => setTimeout(resolve, 1500))
      if (current !== attempt) return
      const poll = await auth.api.pollSocialAuth(started.flowId)
      if (current !== attempt) return
      if (poll.status === 'COMPLETED') {
        verified.value = true
        return
      }
      if (poll.status !== 'PENDING') throw new Error(poll.error || t('Verification did not complete.', '身份验证未完成。'))
    }
    throw new Error(t('Verification timed out. Please try again.', '验证已超时，请重试。'))
  } catch (err) {
    if (current === attempt) report(err)
  } finally {
    if (current === attempt) cancelVerification()
  }
}

function changePassword() {
  if (newPassword.value.length < 8) {
    errorMsg.value = t('New password must be at least 8 characters.', '新密码至少 8 个字符。')
    return
  }
  if (newPassword.value !== confirmPassword.value) {
    errorMsg.value = t('Passwords do not match.', '两次输入的密码不一致。')
    return
  }
  return run(async () => {
    await auth.api.changePassword(currentPassword.value, newPassword.value)
    currentPassword.value = newPassword.value = confirmPassword.value = ''
    // The server accepts one password change per provider verification.
    verified.value = false
    notice.value = t('Password updated. Other devices must sign in again.', '密码已更新，其他设备需要重新登录。')
  })
}

const createRecoveryCode = () => run(async () => {
  recoveryCode.value = (await auth.api.createRecoveryCode(currentPassword.value)).recoveryCode
})

const deleteAccount = () => run(async () => {
  await auth.deleteOwnerAccount(currentPassword.value)
  emit('close')
})

onMounted(() => run(async () => {}))
onBeforeUnmount(cancelVerification)
</script>

<template>
  <div class="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-3 sm:p-6" @click.self="emit('close')">
    <div role="dialog" aria-modal="true" aria-labelledby="security-title" class="flex max-h-[88vh] w-full max-w-xl flex-col overflow-hidden rounded-2xl border border-[#d4ded5] bg-white shadow-2xl">
      <div class="flex items-center justify-between border-b border-[#d4ded5] bg-[#f6f8f2] px-5 py-3.5">
        <div class="flex items-center gap-2">
          <h2 id="security-title" class="text-base font-bold text-[#142e2a]">{{ t('Account & AI Access', '账户安全与 AI 接入') }}</h2>
        </div>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="emit('close')"
        >
          {{ t('Close', '关闭') }}
        </button>
      </div>

      <div class="flex gap-1 border-b border-[#d4ded5] bg-[#f6f8f2] px-5 py-2">
        <button
          type="button"
          class="rounded-lg px-3 py-1.5 text-xs font-semibold transition"
          :class="activeTab === 'security' ? 'bg-[#145a46] text-white' : 'text-[#52635c] hover:bg-[#e9f1e9]'"
          @click="activeTab = 'security'"
        >
          {{ t('Account Security', '账户安全') }}
        </button>
        <button
          type="button"
          class="rounded-lg px-3 py-1.5 text-xs font-semibold transition"
          :class="activeTab === 'mcp' ? 'bg-[#145a46] text-white' : 'text-[#52635c] hover:bg-[#e9f1e9]'"
          @click="activeTab = 'mcp'"
        >
          {{ t('AI / MCP Access', 'AI / MCP 接入') }}
        </button>
      </div>

      <div class="space-y-6 overflow-y-auto p-5 text-sm text-[#142e2a]">
        <p v-if="!security && busy" class="text-[#52635c]">{{ t('Loading…', '加载中…') }}</p>
        <p v-if="errorMsg" role="alert" class="rounded-lg border border-[#e3c4b8] bg-[#fdf5f2] px-3 py-2 text-xs text-[#8a3a26]">{{ errorMsg }}</p>
        <p v-if="notice" role="status" class="rounded-lg border border-[#d4ded5] bg-[#f6f8f2] px-3 py-2 text-xs text-[#145a46]">{{ notice }}</p>

        <template v-if="security && activeTab === 'security'">
          <section class="space-y-2">
            <h3 class="font-bold">{{ t('Confirm it is you', '确认是你本人') }}</h3>
            <p v-if="verified" class="text-[#145a46]">{{ t('Identity verified. Valid for 10 minutes.', '身份已验证，10 分钟内有效。') }}</p>
            <template v-else>
              <label v-if="security.hasPassword" class="block text-xs font-semibold">{{ t('Current MailIsle password', '当前信屿密码') }}
                <input v-model="currentPassword" type="password" autocomplete="current-password" :disabled="busy" class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm font-normal text-[#142e2a] focus:border-[#145a46] focus:outline-none">
              </label>
              <p v-else class="text-xs text-[#52635c]">{{ t('This account has no password. Verify with the account you sign in with.', '此账户没有设置密码，请用登录时使用的账号验证身份。') }}</p>
              <div class="flex flex-wrap gap-2">
                <button
                  v-for="provider in security.identityProviders"
                  :key="provider"
                  type="button"
                  class="rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9] disabled:opacity-60"
                  :disabled="busy || Boolean(waiting)"
                  @click="verify(provider)"
                >
                  {{ waiting === provider ? t('Waiting for the browser window…', '等待浏览器窗口验证…') : provider === 'apple' ? t('Verify with Apple', '通过 Apple 验证') : t('Verify with Google', '通过 Google 验证') }}
                </button>
                <button v-if="waiting" type="button" class="px-2 text-xs font-semibold text-[#145a46] hover:underline" @click="cancelVerification">{{ t('Cancel', '取消') }}</button>
              </div>
            </template>
          </section>

          <form v-if="security.supported" class="space-y-2 border-t border-[#d4ded5] pt-5" @submit.prevent="changePassword">
            <h3 class="font-bold">{{ security.hasPassword ? t('Change password', '修改密码') : t('Set a password', '设置密码') }}</h3>
            <label class="block text-xs font-semibold">{{ t('New password (8+ characters)', '新密码（至少 8 个字符）') }}
              <input v-model="newPassword" type="password" autocomplete="new-password" :disabled="busy" class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm font-normal text-[#142e2a] focus:border-[#145a46] focus:outline-none">
            </label>
            <label class="block text-xs font-semibold">{{ t('Confirm new password', '确认新密码') }}
              <input v-model="confirmPassword" type="password" autocomplete="new-password" :disabled="busy" class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm font-normal text-[#142e2a] focus:border-[#145a46] focus:outline-none">
            </label>
            <button type="submit" class="rounded-lg bg-[#145a46] px-4 py-2 text-xs font-semibold text-white hover:bg-[#104b3b] disabled:opacity-60" :disabled="!ready">{{ t('Save password', '保存新密码') }}</button>
          </form>

          <section v-if="security.supported" class="space-y-2 border-t border-[#d4ded5] pt-5">
            <h3 class="font-bold">{{ t('Recovery code', '恢复码') }}</h3>
            <p class="text-xs text-[#52635c]">{{ t('A recovery code resets a forgotten password once. Creating a new one invalidates the old one.', '忘记密码时，可用恢复码重设一次。生成新的恢复码后，旧的立即失效。') }}</p>
            <template v-if="recoveryCode">
              <code class="block select-all rounded-lg bg-[#f6f8f2] px-3 py-2 text-base font-bold text-[#142e2a]">{{ recoveryCode }}</code>
              <p class="text-xs text-[#52635c]">{{ t('Shown only once. Keep it somewhere safe.', '只显示这一次，请保存在安全的地方。') }}</p>
            </template>
            <button v-else type="button" class="rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9] disabled:opacity-60" :disabled="!ready" @click="createRecoveryCode">
              {{ security.hasRecoveryCode ? t('Replace recovery code', '重新生成恢复码') : t('Create recovery code', '生成恢复码') }}
            </button>
          </section>

          <section class="space-y-2 border-t border-[#d4ded5] pt-5">
            <h3 class="font-bold text-[#8a3a26]">{{ t('Delete account', '注销账户') }}</h3>
            <p class="text-xs text-[#52635c]">{{ t('This cannot be undone. Your MailIsle account, mailbox credentials, cached mail, drafts, labels, and rules are permanently deleted. Mail at your email providers is not affected.', '此操作不可撤销。你的信屿账号、邮箱凭据、邮件缓存、草稿、标签和规则都会被永久删除，原邮箱服务商中的邮件不受影响。') }}</p>
            <label class="flex items-center gap-2 text-xs">
              <input v-model="deleteConfirmed" type="checkbox" :disabled="busy">
              {{ t('I understand this is permanent', '我了解删除后无法恢复') }}
            </label>
            <button type="button" class="rounded-lg bg-[#b33a2b] px-4 py-2 text-xs font-semibold text-white disabled:opacity-60" :disabled="!ready || !deleteConfirmed" @click="deleteAccount">{{ t('Delete Permanently', '确认永久注销') }}</button>
          </section>
        </template>

        <template v-if="activeTab === 'mcp'">
          <section class="space-y-2.5">
            <h3 class="font-bold">{{ t('Connect any MCP-compatible AI Agent', '通过标准 MCP 接入任意 AI Agent') }}</h3>
            <p class="text-xs text-[#52635c]">
              {{ t('Works with ChatGPT, Claude, Gemini / Antigravity, Cursor, VS Code, Windsurf, Codex, n8n, Dify, and any future Agent supporting standard Remote MCP (Streamable HTTP). Mailbox passwords are never exposed and permanent deletion is always blocked.', '兼容 ChatGPT、Claude、Gemini / Antigravity、Cursor、VS Code、Windsurf、Codex、n8n、Dify 及任何支持标准 Remote MCP（Streamable HTTP）协议的 AI Agent。绝不暴露底层邮箱密码，且永久禁止彻底删除。') }}
            </p>
            <div class="space-y-2 rounded-xl border border-[#d4ded5] bg-[#f6f8f2] p-3 text-xs">
              <div class="flex items-center justify-between gap-2">
                <div class="min-w-0">
                  <span class="block text-[10px] font-semibold uppercase tracking-wide text-[#52635c]">{{ t('MCP Server URL (Universal)', 'MCP 服务地址（全平台通用）') }}</span>
                  <code class="block truncate font-mono text-[#142e2a]">{{ mcpEndpointUrl }}</code>
                </div>
                <button
                  type="button"
                  class="shrink-0 rounded-md border border-[#b9cabd] bg-white px-2.5 py-1 text-[11px] font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
                  @click="copyText('url', mcpEndpointUrl)"
                >
                  {{ copiedKey === 'url' ? t('Copied', '已复制') : t('Copy URL', '复制地址') }}
                </button>
              </div>
              <div class="flex items-center justify-between gap-2 border-t border-[#d4ded5] pt-2">
                <div class="min-w-0">
                  <span class="block text-[10px] font-semibold uppercase tracking-wide text-[#52635c]">{{ t('Authorization Header (For ChatGPT / Form Connectors)', '认证头（适用于 ChatGPT / 表单类接入）') }}</span>
                  <code class="block truncate font-mono text-[#142e2a]">{{ authHeaderValue }}</code>
                </div>
                <button
                  type="button"
                  class="shrink-0 rounded-md border border-[#b9cabd] bg-white px-2.5 py-1 text-[11px] font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
                  @click="copyText('auth', authHeaderValue)"
                >
                  {{ copiedKey === 'auth' ? t('Copied', '已复制') : t('Copy Header', '复制认证头') }}
                </button>
              </div>
            </div>
          </section>

          <form class="space-y-3 border-t border-[#d4ded5] pt-4" @submit.prevent="createToken">
            <h3 class="font-bold">{{ t('Create scoped API token', '创建分级权限令牌') }}</h3>
            <label class="block text-xs font-semibold">
              {{ t('Token name', '令牌名称') }}
              <input
                v-model="tokenName"
                type="text"
                maxlength="100"
                :placeholder="t('e.g. Claude Desktop, Cursor', '例如 Claude Desktop、Cursor')"
                :disabled="busy"
                class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm font-normal text-[#142e2a] focus:border-[#145a46] focus:outline-none"
              >
            </label>
            <div class="grid gap-2 sm:grid-cols-2">
              <label
                v-for="opt in scopeOptions"
                :key="opt.value"
                class="flex cursor-pointer items-start gap-2 rounded-lg border px-3 py-2 text-xs transition"
                :class="tokenScopes.includes(opt.value) ? 'border-[#145a46] bg-[#f6f8f2]' : 'border-[#d4ded5] bg-white'"
              >
                <input
                  type="checkbox"
                  class="mt-0.5"
                  :checked="tokenScopes.includes(opt.value)"
                  :disabled="busy"
                  @change="toggleScope(opt.value)"
                >
                <span>
                  <strong :class="opt.caution ? 'text-[#8a3a26]' : 'text-[#142e2a]'">{{ t(opt.labelEn, opt.labelZh) }}</strong>
                  <span class="block text-[11px] text-[#52635c]">{{ t(opt.descEn, opt.descZh) }}</span>
                </span>
              </label>
            </div>
            <div v-if="mail.accounts.length > 1" class="space-y-1.5">
              <div class="text-xs font-semibold">
                {{ t('Mailbox scope (optional — leave unchecked for all mailboxes)', '允许访问的邮箱（可选，不勾选则默认全部邮箱）') }}
              </div>
              <div class="flex flex-wrap gap-1.5">
                <button
                  v-for="acc in mail.accounts"
                  :key="acc.id"
                  type="button"
                  :disabled="busy"
                  class="rounded-full border px-2.5 py-1 text-[11px] font-medium transition"
                  :class="tokenAccountIds.includes(acc.id) ? 'border-[#145a46] bg-[#e9f1e9] text-[#145a46]' : 'border-[#d4ded5] bg-white text-[#52635c] hover:bg-[#f6f8f2]'"
                  @click="toggleTokenAccount(acc.id)"
                >
                  {{ acc.name }} ({{ acc.email }})
                </button>
              </div>
            </div>
            <button
              type="submit"
              class="rounded-lg bg-[#145a46] px-4 py-2 text-xs font-semibold text-white hover:bg-[#104b3b] disabled:opacity-60"
              :disabled="busy || tokenScopes.length === 0"
            >
              {{ t('Generate API Token', '生成 API 令牌') }}
            </button>
          </form>

          <section v-if="createdPlainToken" class="space-y-2 rounded-xl border border-[#145a46]/40 bg-[#f6f8f2] p-3.5">
            <div class="flex items-center justify-between gap-2">
              <strong class="text-xs text-[#145a46]">{{ t('New token (shown once)', '新令牌（仅显示这一次）') }}</strong>
              <button
                type="button"
                class="rounded-md bg-[#145a46] px-2.5 py-1 text-[11px] font-semibold text-white hover:bg-[#104b3b]"
                @click="copyText('token', createdPlainToken)"
              >
                {{ copiedKey === 'token' ? t('Copied', '已复制') : t('Copy Token', '复制令牌') }}
              </button>
            </div>
            <code class="block break-all rounded-lg border border-[#d4ded5] bg-white px-3 py-2 font-mono text-xs text-[#142e2a]">{{ createdPlainToken }}</code>
          </section>

          <section class="space-y-2 border-t border-[#d4ded5] pt-4">
            <div class="flex flex-wrap items-center justify-between gap-2">
              <h3 class="font-bold">{{ t('JSON configuration (for IDE & desktop Agents)', 'JSON 配置（适用于 IDE 与桌面 Agent）') }}</h3>
              <div class="flex items-center gap-1.5">
                <button
                  type="button"
                  class="rounded-md px-2 py-1 text-[11px] font-semibold transition"
                  :class="jsonFormat === 'standard' ? 'bg-[#145a46] text-white' : 'border border-[#b9cabd] bg-white text-[#52635c] hover:bg-[#e9f1e9]'"
                  @click="jsonFormat = 'standard'"
                >
                  {{ t('Standard (mcpServers)', '通用格式') }}
                </button>
                <button
                  type="button"
                  class="rounded-md px-2 py-1 text-[11px] font-semibold transition"
                  :class="jsonFormat === 'vscode' ? 'bg-[#145a46] text-white' : 'border border-[#b9cabd] bg-white text-[#52635c] hover:bg-[#e9f1e9]'"
                  @click="jsonFormat = 'vscode'"
                >
                  VS Code
                </button>
                <button
                  type="button"
                  class="rounded-md border border-[#b9cabd] bg-white px-2.5 py-1 text-[11px] font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
                  @click="copyText('json', mcpConfigJson)"
                >
                  {{ copiedKey === 'json' ? t('Copied', '已复制') : t('Copy JSON', '一键复制') }}
                </button>
              </div>
            </div>
            <pre class="overflow-x-auto rounded-lg border border-[#d4ded5] bg-[#f6f8f2] p-3 font-mono text-[11px] text-[#142e2a]">{{ mcpConfigJson }}</pre>
          </section>

          <section class="space-y-2 border-t border-[#d4ded5] pt-4">
            <h3 class="font-bold">{{ t('Active tokens', '已创建的令牌') }} ({{ apiTokens.length }})</h3>
            <p v-if="apiTokens.length === 0" class="text-xs text-[#52635c]">{{ t('No API tokens yet.', '暂未创建 API 令牌。') }}</p>
            <div v-else class="space-y-2">
              <div
                v-for="item in apiTokens"
                :key="item.id"
                class="flex flex-wrap items-center justify-between gap-2 rounded-lg border border-[#d4ded5] bg-white px-3 py-2.5 text-xs"
              >
                <div class="min-w-0 space-y-0.5">
                  <div class="flex items-center gap-2">
                    <strong class="text-[#142e2a]">{{ item.name }}</strong>
                    <code class="rounded bg-[#f6f8f2] px-1.5 py-0.5 font-mono text-[11px] text-[#52635c]">{{ item.tokenPrefix }}…</code>
                  </div>
                  <div class="flex flex-wrap gap-1">
                    <span
                      v-for="sc in item.scopes"
                      :key="sc"
                      class="rounded px-1.5 py-0.5 text-[10px] font-semibold"
                      :class="sc === 'send' ? 'bg-[#fdf5f2] text-[#8a3a26]' : 'bg-[#e9f1e9] text-[#145a46]'"
                    >
                      {{ sc }}
                    </span>
                    <span class="rounded bg-[#f0f4f1] px-1.5 py-0.5 text-[10px] font-medium text-[#52635c]">
                      {{ formatAllowedAccounts(item.allowedAccountIds) }}
                    </span>
                  </div>
                  <p class="text-[11px] text-[#52635c]">{{ t('Last used:', '最近使用：') }} {{ formatTokenDate(item.lastUsedAt) }}</p>
                </div>
                <button
                  type="button"
                  class="rounded-md border border-[#e3c4b8] bg-[#fdf5f2] px-2.5 py-1 text-[11px] font-semibold text-[#8a3a26] hover:bg-[#fae8e2] disabled:opacity-60"
                  :disabled="busy"
                  @click="revokeToken(item.id)"
                >
                  {{ t('Revoke', '吊销') }}
                </button>
              </div>
            </div>
          </section>
          <section class="space-y-2 border-t border-[#d4ded5] pt-4">
            <h3 class="font-bold">{{ t('Connected OAuth AI apps', '已授权的 OAuth AI 应用') }} ({{ oauthGrants.length }})</h3>
            <p v-if="oauthGrants.length === 0" class="text-xs text-[#52635c]">
              {{ t('No OAuth 2.1 AI clients connected yet (Claude / ChatGPT Connectors).', '暂未通过 OAuth 2.1 授权外部 AI 应用。') }}
            </p>
            <div v-else class="space-y-2">
              <div
                v-for="grant in oauthGrants"
                :key="grant.id"
                class="flex flex-wrap items-center justify-between gap-2 rounded-lg border border-[#d4ded5] bg-white px-3 py-2.5 text-xs"
              >
                <div class="min-w-0 space-y-0.5">
                  <div class="flex items-center gap-2">
                    <strong class="text-[#142e2a]">{{ grant.clientName }}</strong>
                    <code class="rounded bg-[#f6f8f2] px-1.5 py-0.5 font-mono text-[11px] text-[#52635c]">{{ grant.tokenPrefix }}…</code>
                  </div>
                  <div class="flex flex-wrap gap-1">
                    <span
                      v-for="sc in grant.scopes"
                      :key="sc"
                      class="rounded px-1.5 py-0.5 text-[10px] font-semibold"
                      :class="sc === 'send' ? 'bg-[#fdf5f2] text-[#8a3a26]' : 'bg-[#e9f1e9] text-[#145a46]'"
                    >
                      {{ sc }}
                    </span>
                    <span class="rounded bg-[#f0f4f1] px-1.5 py-0.5 text-[10px] font-medium text-[#52635c]">
                      {{ formatAllowedAccounts(grant.allowedAccountIds) }}
                    </span>
                  </div>
                  <p class="text-[11px] text-[#52635c]">{{ t('Last used:', '最近使用：') }} {{ formatTokenDate(grant.lastUsedAt) }}</p>
                </div>
                <button
                  type="button"
                  class="rounded-md border border-[#e3c4b8] bg-[#fdf5f2] px-2.5 py-1 text-[11px] font-semibold text-[#8a3a26] hover:bg-[#fae8e2] disabled:opacity-60"
                  :disabled="busy"
                  @click="revokeOAuthGrant(grant.id)"
                >
                  {{ t('Revoke', '吊销') }}
                </button>
              </div>
            </div>
          </section>

          <section class="space-y-2 border-t border-[#d4ded5] pt-4">
            <div class="flex items-center justify-between gap-2">
              <h3 class="font-bold">{{ t('Recent AI activity', '最近 AI 调用审计记录') }} ({{ auditLogs.length }})</h3>
              <button
                type="button"
                class="rounded-md border border-[#b9cabd] bg-white px-2.5 py-1 text-[11px] font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
                @click="refreshAuditLogs"
              >
                {{ t('Refresh', '刷新') }}
              </button>
            </div>
            <p class="text-[11px] text-[#52635c]">
              {{ t('Records tool names and redacted metadata only — never email bodies or credentials.', '仅记录工具名与脱敏摘要，绝不记录邮件正文或凭据。') }}
            </p>
            <p v-if="auditLogs.length === 0" class="text-xs text-[#52635c]">{{ t('No AI tool calls recorded yet.', '暂无 AI 工具调用记录。') }}</p>
            <div v-else class="max-h-56 space-y-1.5 overflow-y-auto pr-1">
              <div
                v-for="entry in auditLogs"
                :key="entry.id"
                class="rounded-lg border border-[#d4ded5] bg-[#f6f8f2]/70 px-3 py-2 text-[11px]"
              >
                <div class="flex flex-wrap items-center justify-between gap-1.5">
                  <div class="flex items-center gap-1.5">
                    <code class="font-mono font-semibold text-[#142e2a]">{{ entry.toolName }}</code>
                    <span
                      class="rounded px-1.5 py-0.5 text-[10px] font-semibold"
                      :class="entry.outcome === 'SUCCESS' ? 'bg-[#e9f1e9] text-[#145a46]' : 'bg-[#fdf5f2] text-[#8a3a26]'"
                    >
                      {{ entry.outcome }}
                    </span>
                    <span class="text-[#52635c]">{{ entry.tokenName }}</span>
                  </div>
                  <span class="text-[10px] text-[#52635c]">{{ entry.durationMs }}ms · {{ formatTokenDate(entry.createdAt) }}</span>
                </div>
                <p class="mt-0.5 truncate font-mono text-[10px] text-[#52635c]">{{ entry.summary }}</p>
              </div>
            </div>
          </section>
        </template>
      </div>
    </div>
  </div>
</template>
