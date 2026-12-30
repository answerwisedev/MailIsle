<script setup lang="ts">
import { useAuthStore } from '~/stores/auth'
import { useMailStore } from '~/stores/mail'
import type { AccountInput, AccountView, MailAuthType, MailProtocol, TransportSecurity } from '~/types/mailisle'

const emit = defineEmits<{
  close: []
}>()

const auth = useAuthStore()
const mail = useMailStore()
const { t, isZh } = useI18n()

const activeTab = ref<'list' | 'manual' | 'oauth'>('list')
const editingAccountId = ref<string | null>(null)
const busyId = ref<string | null>(null)
const feedback = ref<{ kind: 'success' | 'error' | 'info'; text: string } | null>(null)

// Manual / auto-discover form
const formName = ref('')
const formEmail = ref('')
const formProviderId = ref('custom')
const formProtocol = ref<MailProtocol>('IMAP_SMTP')
const formImapHost = ref('')
const formImapPort = ref(993)
const formImapSecurity = ref<TransportSecurity>('TLS')
const formSmtpHost = ref('')
const formSmtpPort = ref(465)
const formSmtpSecurity = ref<TransportSecurity>('TLS')
const formJmapUrl = ref('')
const formUsername = ref('')
const formAuthType = ref<MailAuthType>('PASSWORD')
const formSecret = ref('')
const formVerify = ref(true)
const formSaveSentCopy = ref(false)
const formSignature = ref('')
const discovering = ref(false)
const discoverHint = ref('')
const saving = ref(false)

// OAuth flow state
const oauthProvider = ref('google')
const oauthEmail = ref('')
const oauthName = ref('')
const oauthReauthAccountId = ref<string | null>(null)
const oauthFlowId = ref<string | null>(null)
const oauthStatusText = ref('')
const oauthRunning = ref(false)
let oauthCancelled = false

const providerGuide = computed<{ tip: string; url?: string; linkLabel?: string } | null>(() => {
  const id = (formProviderId.value || '').toLowerCase()
  const email = (formEmail.value || '').trim().toLowerCase()
  const domain = email.includes('@') ? email.split('@').pop() || '' : ''
  if (id.includes('gmail') || domain === 'gmail.com' || domain === 'googlemail.com') {
    return {
      tip: t(
        'Gmail works best with the OAuth2 tab. For password login, enable 2-Step Verification and generate a 16-character App Password.',
        'Gmail 推荐使用「浏览器 OAuth 授权」标签；若用密码接入，需先开启两步验证并生成 16 位应用专用密码。'
      ),
      url: 'https://myaccount.google.com/apppasswords',
      linkLabel: t('Open Google App Passwords', '获取 Google 应用专用密码')
    }
  }
  if (id.includes('icloud') || domain === 'icloud.com' || domain === 'me.com' || domain === 'mac.com') {
    return {
      tip: t(
        'iCloud Mail requires an App-Specific Password generated in your Apple Account (not your Apple ID login password).',
        'iCloud 邮箱必须填写 Apple 账户生成的「App 专用密码」（不能填 Apple ID 登录密码）。'
      ),
      url: 'https://account.apple.com/account/manage',
      linkLabel: t('Open Apple Account', '前往 Apple 账户生成专用密码')
    }
  }
  if (id === 'qq' || domain === 'qq.com' || domain === 'foxmail.com') {
    return {
      tip: t(
        'Enable IMAP/SMTP in QQ Mail Settings → Account, then enter the 16-character authorization code (not your QQ password).',
        '请先在 QQ 邮箱网页版「设置 → 账号」开启 IMAP/SMTP，并填写 16 位客户端授权码（非 QQ 登录密码）。'
      ),
      url: 'https://mail.qq.com',
      linkLabel: t('Open QQ Mail', '打开 QQ 邮箱设置')
    }
  }
  if (id.includes('163') || id.includes('126') || domain === '163.com' || domain === '126.com' || domain === 'yeah.net') {
    return {
      tip: t(
        'Enable IMAP/SMTP in NetEase Webmail → Settings → POP3/SMTP/IMAP and use the generated client authorization password.',
        '请在网易邮箱网页版「设置 → POP3/SMTP/IMAP」开启服务，并填写生成的客户端授权密码。'
      ),
      url: 'https://mail.163.com',
      linkLabel: t('Open NetEase Mail', '打开网易邮箱设置')
    }
  }
  if (id.includes('outlook') || domain === 'outlook.com' || domain === 'hotmail.com' || domain === 'live.com') {
    return {
      tip: t(
        'Most Outlook / Microsoft 365 accounts block basic password login. Switch to the OAuth2 tab for one-click authorization.',
        '多数 Outlook / Microsoft 365 账号已停用普通密码登录，建议切换至「浏览器 OAuth 授权」一键连接。'
      )
    }
  }
  if (id.includes('fastmail') || domain === 'fastmail.com' || domain === 'fastmail.fm') {
    return {
      tip: t(
        'Create an App Password or JMAP API Token in Fastmail Settings → Privacy & Security → Integrations.',
        '请在 Fastmail「Settings → Privacy & Security → Integrations」创建 App Password 或 JMAP API Token。'
      ),
      url: 'https://app.fastmail.com/settings/security/tokens',
      linkLabel: t('Open Fastmail Tokens', '前往 Fastmail 令牌设置')
    }
  }
  if (id.includes('yahoo') || domain === 'yahoo.com') {
    return {
      tip: t(
        'Yahoo Mail requires an App Password generated in Account Security.',
        'Yahoo 邮箱需在账户安全页生成 App Password 后填写。'
      ),
      url: 'https://login.yahoo.com/myaccount/security/app-password',
      linkLabel: t('Open Yahoo App Passwords', '获取 Yahoo 应用密码')
    }
  }
  return null
})

function formatSaveError(err: unknown): string {
  const base = err instanceof Error ? err.message : t('Failed to save mailbox', '保存邮箱失败')
  const lower = base.toLowerCase()
  if (lower.includes('授权') || lower.includes('密码') || lower.includes('auth') || lower.includes('password') || lower.includes('credential') || lower.includes('535')) {
    return `${base} — ${t('Tip: Make sure IMAP/SMTP is enabled in webmail and use an App Password / authorization code (not your regular login password).', '排障提示：请确认已在网页端开启 IMAP/SMTP，并填写「应用专用密码 / 授权码」（非网页登录密码）。')}`
  }
  return base
}

function resetManualForm() {
  editingAccountId.value = null
  formName.value = ''
  formEmail.value = ''
  formProviderId.value = 'custom'
  formProtocol.value = 'IMAP_SMTP'
  formImapHost.value = ''
  formImapPort.value = 993
  formImapSecurity.value = 'TLS'
  formSmtpHost.value = ''
  formSmtpPort.value = 465
  formSmtpSecurity.value = 'TLS'
  formJmapUrl.value = ''
  formUsername.value = ''
  formAuthType.value = 'PASSWORD'
  formSecret.value = ''
  formVerify.value = true
  formSaveSentCopy.value = false
  formSignature.value = ''
  discoverHint.value = ''
}

function startEditAccount(acc: AccountView) {
  editingAccountId.value = acc.id
  formName.value = acc.name
  formEmail.value = acc.email
  formProviderId.value = acc.providerId
  formProtocol.value = acc.protocol
  formImapHost.value = acc.imap?.host || ''
  formImapPort.value = acc.imap?.port || 993
  formImapSecurity.value = acc.imap?.security || 'TLS'
  formSmtpHost.value = acc.smtp?.host || ''
  formSmtpPort.value = acc.smtp?.port || 465
  formSmtpSecurity.value = acc.smtp?.security || 'TLS'
  formJmapUrl.value = acc.jmapUrl || ''
  formUsername.value = acc.username
  formAuthType.value = acc.authType
  formSecret.value = ''
  formVerify.value = true
  formSaveSentCopy.value = Boolean(acc.saveSentCopy)
  formSignature.value = acc.signature || ''
  discoverHint.value = t(
    'Leave credentials blank to keep the currently encrypted app password / token (re-enter if changing host or auth type).',
    '留空凭据可保留当前已加密保存的授权码 / 令牌（修改主机或认证方式需重填）。'
  )
  activeTab.value = 'manual'
}

function startReauthOAuth(acc: AccountView) {
  oauthProvider.value = acc.providerId === 'outlook' ? 'microsoft' : 'google'
  oauthEmail.value = acc.email
  oauthName.value = acc.name
  oauthReauthAccountId.value = acc.id
  oauthStatusText.value = ''
  activeTab.value = 'oauth'
}

function applyPreset(presetId: string) {
  const preset = mail.providers.find(p => p.id === presetId)
  if (!preset) return
  formProviderId.value = preset.id
  formProtocol.value = preset.protocol
  if (preset.imap) {
    formImapHost.value = preset.imap.host
    formImapPort.value = preset.imap.port
    formImapSecurity.value = preset.imap.security
  }
  if (preset.smtp) {
    formSmtpHost.value = preset.smtp.host
    formSmtpPort.value = preset.smtp.port
    formSmtpSecurity.value = preset.smtp.security
  }
  if (preset.jmapUrl) {
    formJmapUrl.value = preset.jmapUrl
  }
  discoverHint.value = preset.hint || ''
}

async function handleDiscover() {
  const email = formEmail.value.trim()
  if (!email.includes('@')) return
  if (!formName.value.trim()) formName.value = email.split('@')[0]
  if (!formUsername.value.trim()) formUsername.value = email
  discovering.value = true
  try {
    const res = await auth.api.discoverMailbox(email)
    if (res.provider) {
      applyPreset(res.provider.id)
      discoverHint.value = t(
        `Auto-detected as ${res.provider.name} via ${res.source}${res.provider.hint ? `: ${res.provider.hint}` : ''}`,
        `已通过 ${res.source} 自动识别为 ${res.provider.name}${res.provider.hint ? `：${res.provider.hint}` : ''}`
      )
    } else {
      discoverHint.value = t(
        'No preset matched automatically. Please select a provider or enter IMAP/SMTP/JMAP settings manually.',
        '未自动匹配预设，请手动选择服务商或填写 IMAP/SMTP/JMAP 参数。'
      )
    }
  } catch {
    // non-fatal
  } finally {
    discovering.value = false
  }
}

async function handleSaveManual() {
  feedback.value = null
  if (!formEmail.value.trim() || !formName.value.trim()) {
    feedback.value = { kind: 'error', text: t('Please enter an email address and display name', '请填写邮箱地址和显示名称') }
    return
  }
  if (!editingAccountId.value && !formSecret.value.trim()) {
    feedback.value = { kind: 'error', text: t('Please enter an app password / API token', '请填写客户端授权码 / API 令牌') }
    return
  }
  saving.value = true
  try {
    const input: AccountInput = {
      name: formName.value.trim(),
      email: formEmail.value.trim(),
      providerId: formProviderId.value,
      protocol: formProtocol.value,
      imap: { host: formImapHost.value.trim(), port: Number(formImapPort.value) || 993, security: formImapSecurity.value },
      smtp: { host: formSmtpHost.value.trim(), port: Number(formSmtpPort.value) || 465, security: formSmtpSecurity.value },
      username: (formUsername.value.trim() || formEmail.value.trim()),
      authType: formAuthType.value,
      secret: formSecret.value.trim() ? formSecret.value.trim() : null,
      identities: [],
      verifyConnection: formVerify.value,
      saveSentCopy: formSaveSentCopy.value,
      jmapUrl: formProtocol.value === 'JMAP' ? formJmapUrl.value.trim() : null,
      signature: formSignature.value.trim()
    }
    await mail.saveAccount(input, editingAccountId.value || undefined)
    feedback.value = {
      kind: 'success',
      text: editingAccountId.value
        ? t('Mailbox settings updated', '邮箱配置已更新')
        : t('Mailbox connected and syncing started', '邮箱连接已保存并开始同步')
    }
    resetManualForm()
    activeTab.value = 'list'
  } catch (err) {
    feedback.value = { kind: 'error', text: formatSaveError(err) }
  } finally {
    saving.value = false
  }
}

async function handleCheck(acc: AccountView) {
  busyId.value = acc.id
  feedback.value = null
  try {
    await auth.api.checkAccount(acc.id)
    feedback.value = { kind: 'success', text: t(`${acc.name} send/receive connection check passed`, `${acc.name} 收发信连接检查通过`) }
  } catch (err) {
    feedback.value = {
      kind: 'error',
      text: t(
        `${acc.name} check failed: ${err instanceof Error ? err.message : 'Unknown error'}`,
        `${acc.name} 检查失败：${err instanceof Error ? err.message : '未知错误'}`
      )
    }
  } finally {
    busyId.value = null
  }
}

async function handleSelfTest(acc: AccountView) {
  busyId.value = acc.id
  feedback.value = { kind: 'info', text: t(`Sending a verification email to ${acc.email} and checking inbox…`, `正在向 ${acc.email} 发送验证邮件并核验收件箱…`) }
  try {
    const res = await mail.verifyRoundTrip(acc)
    feedback.value = { kind: res.verified ? 'success' : 'error', text: res.message }
  } catch (err) {
    feedback.value = { kind: 'error', text: err instanceof Error ? err.message : t('Round-trip verification failed', '真实收发验证失败') }
  } finally {
    busyId.value = null
  }
}

async function handleDeleteAccount(acc: AccountView) {
  if (!window.confirm(t(
    `Remove mailbox "${acc.name} (${acc.email})"? This will clear its server cache and OAuth authorization.`,
    `确认移除邮箱「${acc.name} (${acc.email})」？这会清理该邮箱的服务端缓存与 OAuth 授权。`
  ))) {
    return
  }
  busyId.value = acc.id
  try {
    await mail.removeAccount(acc.id)
    feedback.value = { kind: 'success', text: t(`Removed ${acc.email}`, `已移除 ${acc.email}`) }
  } catch (err) {
    feedback.value = { kind: 'error', text: err instanceof Error ? err.message : t('Failed to remove account', '移除失败') }
  } finally {
    busyId.value = null
  }
}

async function handleStartOAuth() {
  feedback.value = null
  const email = oauthEmail.value.trim()
  if (!email.includes('@')) {
    feedback.value = { kind: 'error', text: t('Please enter the full email address to authorize', '请输入要授权的完整邮箱地址') }
    return
  }
  oauthRunning.value = true
  oauthCancelled = false
  oauthStatusText.value = t('Creating authorization session…', '正在创建授权会话…')
  try {
    const started = await auth.api.startOAuthFlow({
      provider: oauthProvider.value,
      email,
      name: oauthName.value.trim() || email.split('@')[0],
      accountId: oauthReauthAccountId.value
    })
    oauthFlowId.value = started.id
    window.open(started.authorizationUrl, '_blank', 'noopener,noreferrer')
    oauthStatusText.value = t('Opened provider authorization page in a new tab. Please complete sign-in in your browser…', '已在新标签页打开服务商授权页面，请在浏览器中完成授权…')

    const deadline = Math.min(started.expiresAt || Date.now() + 300_000, Date.now() + 300_000)
    while (!oauthCancelled && Date.now() < deadline) {
      await new Promise(resolve => setTimeout(resolve, 2000))
      if (oauthCancelled) break
      const state = await auth.api.getOAuthFlowStatus(started.id)
      if (state.status === 'SUCCEEDED') {
        await mail.refreshAccounts()
        mail.triggerBackgroundSync()
        oauthFlowId.value = null
        oauthReauthAccountId.value = null
        oauthStatusText.value = ''
        feedback.value = { kind: 'success', text: t(`OAuth authorized. ${email} is connected and syncing.`, `OAuth 授权成功，${email} 已连接并开始同步`) }
        activeTab.value = 'list'
        return
      }
      if (state.status === 'FAILED' || state.status === 'CANCELLED' || state.status === 'EXPIRED') {
        feedback.value = { kind: 'error', text: state.message || t(`Authorization incomplete (${state.status})`, `授权未完成（${state.status}）`) }
        oauthFlowId.value = null
        oauthStatusText.value = ''
        return
      }
      if (state.status === 'PROCESSING') {
        oauthStatusText.value = t('Exchanging tokens and verifying mailbox connection…', '正在交换令牌并验证邮箱连接…')
      }
    }
  } catch (err) {
    feedback.value = { kind: 'error', text: err instanceof Error ? err.message : t('Failed to start OAuth authorization', '发起 OAuth 授权失败') }
  } finally {
    oauthRunning.value = false
  }
}

async function handleCancelOAuth() {
  oauthCancelled = true
  if (oauthFlowId.value) {
    await auth.api.cancelOAuthFlow(oauthFlowId.value).catch(() => {})
    oauthFlowId.value = null
  }
  oauthRunning.value = false
  oauthStatusText.value = t('Authorization cancelled', '已取消授权流程')
}

onBeforeUnmount(() => {
  oauthCancelled = true
})
</script>

<template>
  <div class="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-3 sm:p-6" @click.self="emit('close')">
    <div class="flex max-h-[90vh] w-full max-w-3xl flex-col overflow-hidden rounded-2xl border border-[#d4ded5] bg-white shadow-2xl">
      <!-- Header -->
      <div class="flex items-center justify-between border-b border-[#d4ded5] bg-[#f6f8f2] px-5 py-3.5">
        <h2 class="text-base font-bold text-[#142e2a]">{{ t('Mailbox Connections & Accounts', '邮箱连接与账户管理') }}</h2>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="emit('close')"
        >
          {{ t('Close', '关闭') }}
        </button>
      </div>

      <!-- Tabs -->
      <div class="flex flex-wrap gap-2 border-b border-[#d4ded5] px-5 py-2.5 text-xs">
        <button
          type="button"
          class="rounded-lg px-3 py-1.5 font-semibold"
          :class="activeTab === 'list' ? 'bg-[#145a46] text-white' : 'bg-[#f6f8f2] text-[#142e2a] hover:bg-[#e8f3ea]'"
          @click="activeTab = 'list'"
        >
          {{ t(`Connected Mailboxes (${mail.accounts.length})`, `已连接邮箱（${mail.accounts.length}）`) }}
        </button>
        <button
          type="button"
          class="rounded-lg px-3 py-1.5 font-semibold"
          :class="activeTab === 'oauth' ? 'bg-[#145a46] text-white' : 'bg-[#f6f8f2] text-[#142e2a] hover:bg-[#e8f3ea]'"
          @click="oauthReauthAccountId = null; activeTab = 'oauth'"
        >
          {{ t('Gmail / Outlook OAuth', 'Gmail / Outlook 安全授权') }}
        </button>
        <button
          type="button"
          class="rounded-lg px-3 py-1.5 font-semibold"
          :class="activeTab === 'manual' ? 'bg-[#145a46] text-white' : 'bg-[#f6f8f2] text-[#142e2a] hover:bg-[#e8f3ea]'"
          @click="resetManualForm(); activeTab = 'manual'"
        >
          {{ t('+ App Password / JMAP', '+ 授权码 / JMAP 接入') }}
        </button>
      </div>

      <div
        v-if="feedback"
        class="mx-5 mt-3 rounded-xl border px-3.5 py-2.5 text-xs"
        :class="
          feedback.kind === 'success'
            ? 'border-[#b9d8c4] bg-[#eef8f1] text-[#145a46]'
            : feedback.kind === 'error'
              ? 'border-[#e3c4b8] bg-[#fdf5f2] text-[#8a3a26]'
              : 'border-[#d4ded5] bg-[#f6f8f2] text-[#142e2a]'
        "
      >
        {{ feedback.text }}
      </div>

      <!-- Body -->
      <div class="min-h-0 flex-1 overflow-y-auto px-5 py-4">
        <!-- Account list -->
        <div v-if="activeTab === 'list'" class="space-y-3">
          <div v-if="mail.accounts.length === 0" class="rounded-xl border border-dashed border-[#c3d3c6] bg-[#f6f8f2] p-8 text-center text-sm text-[#52635c]">
            {{ t('No mailboxes connected yet. Switch to a tab above to connect via Gmail/Outlook OAuth or App Password / IMAP / JMAP.', '尚未连接任何邮箱。请切换上方标签页通过 Gmail/Outlook 授权或 QQ/163/飞书/JMAP 接入。') }}
          </div>

          <div
            v-for="acc in mail.accounts"
            :key="acc.id"
            class="rounded-xl border border-[#d4ded5] bg-[#fbfcf9] p-4"
          >
            <div class="flex flex-wrap items-start justify-between gap-2">
              <div>
                <div class="flex items-center gap-2">
                  <span class="text-sm font-bold text-[#142e2a]">{{ acc.name }}</span>
                  <span class="rounded bg-[#e8f3ea] px-1.5 py-0.5 text-[10px] font-semibold text-[#145a46]">
                    {{ acc.protocol }}
                  </span>
                  <span class="rounded bg-[#edf0ed] px-1.5 py-0.5 text-[10px] font-medium text-[#52635c]">
                    {{ acc.authType }}
                  </span>
                </div>
                <div class="mt-0.5 text-xs text-[#52635c]">
                  {{ acc.email }} ·
                  <template v-if="acc.protocol === 'JMAP'">
                    JMAP: {{ acc.jmapUrl }}
                  </template>
                  <template v-else>
                    IMAP {{ acc.imap.host }}:{{ acc.imap.port }} · SMTP {{ acc.smtp.host }}:{{ acc.smtp.port }}
                  </template>
                </div>
                <div v-if="acc.signature" class="mt-1 truncate text-[11px] text-[#145a46]">
                  {{ t('Signature: ', '签名：') }}{{ acc.signature }}
                </div>
              </div>

              <div class="flex flex-wrap items-center gap-1.5 text-xs">
                <button
                  type="button"
                  class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
                  :disabled="busyId === acc.id"
                  @click="handleCheck(acc)"
                >
                  {{ t('Test Connection', '检查连接') }}
                </button>
                <button
                  type="button"
                  class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 font-medium text-[#145a46] hover:bg-[#e9f1e9]"
                  :disabled="busyId === acc.id"
                  @click="handleSelfTest(acc)"
                >
                  {{ t('Round-Trip Test', '验证真实收发') }}
                </button>
                <button
                  v-if="acc.authType === 'OAUTH2' && (acc.providerId === 'gmail' || acc.providerId === 'outlook')"
                  type="button"
                  class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 font-medium text-[#145a46] hover:bg-[#e9f1e9]"
                  @click="startReauthOAuth(acc)"
                >
                  {{ t('Reauthorize', '重新授权') }}
                </button>
                <button
                  type="button"
                  class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1 font-medium text-[#52635c] hover:bg-[#e9f1e9]"
                  @click="startEditAccount(acc)"
                >
                  {{ t('Edit', '编辑') }}
                </button>
                <button
                  type="button"
                  class="rounded-lg border border-[#e3c4b8] bg-white px-2.5 py-1 font-medium text-[#8a3a26] hover:bg-[#fdf5f2]"
                  :disabled="busyId === acc.id"
                  @click="handleDeleteAccount(acc)"
                >
                  {{ t('Remove', '移除') }}
                </button>
              </div>
            </div>
          </div>
        </div>

        <!-- OAuth tab -->
        <div v-else-if="activeTab === 'oauth'" class="space-y-4 text-sm">
          <p class="text-xs leading-relaxed text-[#52635c]">
            {{ t('Complete OAuth 2.0 + PKCE authorization on the official provider page. Token exchange and automatic refresh are encrypted on the server without exposing client secrets to the browser.', '通过官方浏览器页面完成 OAuth 2.0 + PKCE 授权；令牌交换与自动刷新由后端加密保存，不会向浏览器泄露客户端密钥。') }}
          </p>

          <div class="grid gap-3 sm:grid-cols-2">
            <button
              v-for="p in mail.oauthProviders"
              :key="p.id"
              type="button"
              class="flex flex-col items-start rounded-xl border p-3.5 text-left transition"
              :class="
                oauthProvider === p.id
                  ? 'border-[#145a46] bg-[#e8f3ea]'
                  : 'border-[#d4ded5] bg-white hover:bg-[#f6f8f2]'
              "
              :disabled="!p.configured || Boolean(oauthReauthAccountId)"
              @click="oauthProvider = p.id"
            >
              <span class="text-sm font-bold text-[#142e2a]">{{ p.name }}</span>
              <span class="mt-0.5 text-xs" :class="p.configured ? 'text-[#145a46]' : 'text-[#8a3a26]'">
                {{ p.configured ? t('Configured on server, ready for browser OAuth', '后端已配置，可浏览器授权') : t('OAuth not configured on server for this provider', '后端尚未配置此服务商 OAuth') }}
              </span>
            </button>
          </div>

          <div class="grid gap-3 sm:grid-cols-2">
            <div>
              <label class="block text-xs font-semibold text-[#142e2a]">{{ t('Email Address', '邮箱地址') }}</label>
              <input
                v-model="oauthEmail"
                type="email"
                :readonly="Boolean(oauthReauthAccountId)"
                placeholder="name@gmail.com"
                class="mt-1 w-full rounded-lg border border-[#b9cabd] px-3 py-2 text-sm text-[#142e2a]"
              >
            </div>
            <div>
              <label class="block text-xs font-semibold text-[#142e2a]">{{ t('Display Name (optional)', '显示名称（可选）') }}</label>
              <input
                v-model="oauthName"
                type="text"
                :placeholder="t('e.g., Work Gmail', '例如：工作 Gmail')"
                class="mt-1 w-full rounded-lg border border-[#b9cabd] px-3 py-2 text-sm text-[#142e2a]"
              >
            </div>
          </div>

          <div v-if="oauthStatusText" class="rounded-xl border border-[#c3d3c6] bg-[#f6f8f2] p-3 text-xs text-[#142e2a]">
            {{ oauthStatusText }}
          </div>

          <div class="flex items-center gap-2">
            <button
              type="button"
              class="rounded-lg bg-[#145a46] px-4 py-2 text-xs font-semibold text-white hover:bg-[#104b3b] disabled:opacity-60"
              :disabled="oauthRunning || !mail.oauthProviders.find(p => p.id === oauthProvider)?.configured"
              @click="handleStartOAuth"
            >
              {{ oauthRunning ? t('Waiting for authorization…', '等待授权完成…') : oauthReauthAccountId ? t('Open Browser to Reauthorize', '打开浏览器重新授权') : t('Continue to Provider', '前往服务商授权') }}
            </button>
            <button
              v-if="oauthRunning"
              type="button"
              class="rounded-lg border border-[#c3d3c6] bg-white px-3.5 py-2 text-xs font-medium text-[#52635c]"
              @click="handleCancelOAuth"
            >
              {{ t('Cancel Authorization', '取消授权') }}
            </button>
          </div>
        </div>

        <!-- Manual / Password / JMAP tab -->
        <form v-else class="space-y-3.5 text-sm" @submit.prevent="handleSaveManual">
          <div class="grid gap-3 sm:grid-cols-2">
            <div>
              <label class="block text-xs font-semibold text-[#142e2a]">{{ t('Email Address', '邮箱地址') }}</label>
              <div class="mt-1 flex gap-1.5">
                <input
                  v-model="formEmail"
                  type="email"
                  required
                  placeholder="me@qq.com / me@163.com"
                  class="min-w-0 flex-1 rounded-lg border border-[#b9cabd] px-2.5 py-1.5 text-sm text-[#142e2a]"
                  @blur="handleDiscover"
                >
                <button
                  type="button"
                  class="rounded-lg border border-[#b9cabd] bg-[#f6f8f2] px-2.5 py-1.5 text-xs font-semibold text-[#145a46]"
                  :disabled="discovering"
                  @click="handleDiscover"
                >
                  {{ discovering ? '…' : t('Auto-detect', '自动识别') }}
                </button>
              </div>
            </div>
            <div>
              <label class="block text-xs font-semibold text-[#142e2a]">{{ t('Account Display Name', '账户显示名') }}</label>
              <input
                v-model="formName"
                type="text"
                required
                :placeholder="t('e.g., Personal Mail', '例如：个人 QQ 邮箱')"
                class="mt-1 w-full rounded-lg border border-[#b9cabd] px-2.5 py-1.5 text-sm text-[#142e2a]"
              >
            </div>
          </div>

          <div class="grid gap-3 sm:grid-cols-2">
            <div>
              <label class="block text-xs font-semibold text-[#142e2a]">{{ t('Provider Preset', '服务商预设') }}</label>
              <select
                :value="formProviderId"
                class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-xs text-[#142e2a]"
                @change="applyPreset(($event.target as HTMLSelectElement).value)"
              >
                <option v-for="p in mail.providers" :key="p.id" :value="p.id">
                  {{ p.name }}
                </option>
                <option value="custom">{{ t('Custom', '自定义') }}</option>
              </select>
            </div>
            <div>
              <label class="block text-xs font-semibold text-[#142e2a]">{{ t('Protocol', '协议类型') }}</label>
              <select
                v-model="formProtocol"
                class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-xs text-[#142e2a]"
              >
                <option value="IMAP_SMTP">IMAP + SMTP</option>
                <option value="JMAP">JMAP (Fastmail / Stalwart)</option>
              </select>
            </div>
          </div>

          <p v-if="discoverHint" class="rounded-lg bg-[#f6f8f2] px-3 py-2 text-xs text-[#52635c]">
            {{ discoverHint }}
          </p>

          <div v-if="formProtocol === 'JMAP'">
            <label class="block text-xs font-semibold text-[#142e2a]">{{ t('JMAP Session URL (HTTPS)', 'JMAP 会话地址（HTTPS）') }}</label>
            <input
              v-model="formJmapUrl"
              type="url"
              required
              placeholder="https://mail.example.com or https://api.fastmail.com/jmap/session"
              class="mt-1 w-full rounded-lg border border-[#b9cabd] px-2.5 py-1.5 text-sm text-[#142e2a]"
            >
            <p class="mt-1 text-[11px] text-[#52635c]">
              {{ t('Enter either the server origin (auto-discovers /.well-known/jmap) or the full session URL.', '可直接填服务器域名（自动发现 /.well-known/jmap），或填写完整会话地址。') }}
            </p>
          </div>

          <div v-else class="grid gap-3 sm:grid-cols-2">
            <div class="rounded-xl border border-[#d4ded5] bg-[#f6f8f2] p-3 space-y-2">
              <div class="text-xs font-bold text-[#142e2a]">{{ t('Incoming Server (IMAP)', '收信服务器（IMAP）') }}</div>
              <input v-model="formImapHost" type="text" required placeholder="imap.qq.com" class="w-full rounded border border-[#b9cabd] bg-white px-2 py-1 text-xs">
              <div class="flex gap-2">
                <input v-model.number="formImapPort" type="number" required class="w-24 rounded border border-[#b9cabd] bg-white px-2 py-1 text-xs">
                <select v-model="formImapSecurity" class="flex-1 rounded border border-[#b9cabd] bg-white px-2 py-1 text-xs">
                  <option value="TLS">TLS</option>
                  <option value="STARTTLS">STARTTLS</option>
                </select>
              </div>
            </div>
            <div class="rounded-xl border border-[#d4ded5] bg-[#f6f8f2] p-3 space-y-2">
              <div class="text-xs font-bold text-[#142e2a]">{{ t('Outgoing Server (SMTP)', '发信服务器（SMTP）') }}</div>
              <input v-model="formSmtpHost" type="text" required placeholder="smtp.qq.com" class="w-full rounded border border-[#b9cabd] bg-white px-2 py-1 text-xs">
              <div class="flex gap-2">
                <input v-model.number="formSmtpPort" type="number" required class="w-24 rounded border border-[#b9cabd] bg-white px-2 py-1 text-xs">
                <select v-model="formSmtpSecurity" class="flex-1 rounded border border-[#b9cabd] bg-white px-2 py-1 text-xs">
                  <option value="TLS">TLS</option>
                  <option value="STARTTLS">STARTTLS</option>
                </select>
              </div>
            </div>
          </div>

          <div class="grid gap-3 sm:grid-cols-2">
            <div>
              <label class="block text-xs font-semibold text-[#142e2a]">{{ t('Username', '登录用户名') }}</label>
              <input v-model="formUsername" type="text" required :placeholder="t('Usually same as email address', '通常与邮箱地址相同')" class="mt-1 w-full rounded-lg border border-[#b9cabd] px-2.5 py-1.5 text-sm">
            </div>
            <div>
              <label class="block text-xs font-semibold text-[#142e2a]">
                {{ formAuthType === 'OAUTH2' ? t('API / Access Token', 'API / 访问令牌') : t('App Password / Password', '客户端授权码 / 密码') }}
              </label>
              <input
                v-model="formSecret"
                type="password"
                :required="!editingAccountId"
                :placeholder="editingAccountId ? t('Leave blank to keep existing credential', '留空表示沿用原凭据') : t('Enter app password or token', '输入客户端授权码')"
                class="mt-1 w-full rounded-lg border border-[#b9cabd] px-2.5 py-1.5 text-sm"
              >
            </div>
          </div>

          <div v-if="providerGuide" class="rounded-xl border border-[#d4ded5] bg-[#f6f8f2] px-3 py-2.5 text-xs text-[#52635c] space-y-1">
            <div>{{ providerGuide.tip }}</div>
            <a
              v-if="providerGuide.url && providerGuide.linkLabel"
              :href="providerGuide.url"
              target="_blank"
              rel="noopener noreferrer"
              class="inline-flex items-center gap-1 font-semibold text-[#145a46] hover:underline"
            >
              <span>{{ providerGuide.linkLabel }} ↗</span>
            </a>
          </div>

          <div>
            <label class="block text-xs font-semibold text-[#142e2a]">{{ t('Email Signature (optional, appended when composing/replying/forwarding)', '发件签名（可选，写信/回复/转发时自动附加）') }}</label>
            <textarea
              v-model="formSignature"
              rows="3"
              maxlength="2000"
              :placeholder="t('e.g.,\\nBest regards,\\nYour Name', '例如：\\nBest regards,\\nYour Name')"
              class="mt-1 w-full resize-y rounded-lg border border-[#b9cabd] px-2.5 py-1.5 text-xs text-[#142e2a]"
            />
          </div>

          <div class="flex flex-wrap items-center gap-4 text-xs text-[#142e2a]">
            <label class="inline-flex items-center gap-1.5">
              <input v-model="formVerify" type="checkbox">
              {{ t('Verify incoming & outgoing connection before saving', '保存前验证收信与发信连接') }}
            </label>
            <label class="inline-flex items-center gap-1.5">
              <input v-model="formSaveSentCopy" type="checkbox">
              {{ t('Save extra copy to Sent folder (only if provider does not auto-save)', '额外保存已发送副本（仅服务商不自动归档时开启）') }}
            </label>
          </div>

          <div class="flex items-center justify-end gap-2 pt-2">
            <button
              type="button"
              class="rounded-lg border border-[#c3d3c6] bg-white px-3.5 py-2 text-xs font-medium text-[#52635c]"
              @click="resetManualForm(); activeTab = 'list'"
            >
              {{ t('Cancel', '取消') }}
            </button>
            <button
              type="submit"
              class="rounded-lg bg-[#145a46] px-5 py-2 text-xs font-semibold text-white hover:bg-[#104b3b] disabled:opacity-60"
              :disabled="saving"
            >
              {{ saving ? t('Verifying & saving…', '验证并保存中…') : editingAccountId ? t('Save Changes', '保存修改') : t('Verify & Connect', '验证并连接邮箱') }}
            </button>
          </div>
        </form>
      </div>
    </div>
  </div>
</template>
