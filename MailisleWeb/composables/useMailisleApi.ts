import { getLocale, tr } from '../utils/i18n.ts'
import type {
  AccountSecurity,
  AccountInput,
  AccountView,
  AiReplyDraftResult,
  AiSummaryResult,
  ApiResponse,
  AttachmentHubPage,
  SubscriptionHubPage,
  ApiTokenView,
  McpAuditLogView,
  McpOAuthClientInfoView,
  McpOAuthGrantView,
  ApiTokenCreatedView,
  CreateApiTokenInput,
  AuthView,
  BatchMailInput,
  BatchMailResult,
  CachedMail,
  ChangesResponse,
  ContactHistoryResponse,
  ContactSuggestion,
  ConversationSync,
  ConversationTimeline,
  ConversationView,
  DraftSummary,
  DraftView,
  DraftWrite,
  FolderView,
  HistoryQuery,
  HistoryResult,
  InboxView,
  MailboxConfiguration,
  MailLabelInput,
  MailLabelView,
  MailRuleInput,
  StoragePolicy,
  StorageView,
  MailRuleView,
  MailTemplateInput,
  MailTemplateView,
  MarkReadResult,
  MessageDetail,
  MessageSummary,
  MoveReceipt,
  MessageTriageState,
  OAuthFlowView,
  OAuthProviderView,
  OAuthStartInput,
  OAuthStartView,
  Owner,
  ProviderPreset,
  RuleRunResult,
  ScheduledSendView,
  SendInput,
  SendResult,
  SocialAuthPollView,
  SocialAuthStartView,
  SystemCapabilities,
  SystemStatus,
  TranslateResult,
  UnsubscribeResult
} from '../types/mailisle'

export const MAX_SEND_ATTACHMENTS = 8
export const MAX_SEND_ATTACHMENT_BYTES = 10 * 1024 * 1024

export class MailisleApiError extends Error {
  status: number
  code: number

  constructor(status: number, message: string, code = status) {
    super(message)
    this.name = 'MailisleApiError'
    this.status = status
    this.code = code
  }
}

export interface ApiClientConfig {
  getBaseUrl: () => string
  getToken: () => string | null
  onUnauthorized?: () => void
}

export function createMailisleApiClient(cfg: ApiClientConfig) {
  function resolveUrl(path: string): string {
    const base = cfg.getBaseUrl().replace(/\/+$/, '')
    const normalized = path.startsWith('/') ? path : `/${path}`
    return `${base}${normalized}`
  }

  async function request<T>(
    path: string,
    options: {
      method?: string
      body?: unknown
      formData?: FormData
      auth?: boolean
      signal?: AbortSignal
      timeoutMs?: number
    } = {}
  ): Promise<T> {
    const { method = 'GET', body, formData, auth = true, signal, timeoutMs = 30_000 } = options
    const headers: Record<string, string> = {
      Accept: 'application/json',
      'Accept-Language': getLocale() === 'zh' ? 'zh-CN' : 'en'
    }
    if (auth) {
      const token = cfg.getToken()
      if (token) headers.Authorization = `Bearer ${token}`
    }
    let fetchBody: BodyInit | undefined
    if (formData) {
      fetchBody = formData
    } else if (body !== undefined) {
      headers['Content-Type'] = 'application/json'
      fetchBody = JSON.stringify(body)
    }

    const controller = new AbortController()
    const timer = setTimeout(() => controller.abort(), timeoutMs)
    const onExternalAbort = () => controller.abort()
    signal?.addEventListener('abort', onExternalAbort, { once: true })

    try {
      const res = await fetch(resolveUrl(path), {
        method,
        headers,
        body: fetchBody,
        signal: controller.signal
      })

      if (res.status === 401 && auth) {
        cfg.onUnauthorized?.()
      }

      const text = await res.text()
      let parsed: ApiResponse<T> | null = null
      if (text) {
        try {
          parsed = JSON.parse(text) as ApiResponse<T>
        } catch {
          parsed = null
        }
      }

      if (!res.ok) {
        const msg = parsed?.msg || tr(`Request failed (HTTP ${res.status})`, `请求失败（HTTP ${res.status}）`)
        throw new MailisleApiError(res.status, msg, parsed?.code ?? res.status)
      }
      if (!parsed) {
        throw new MailisleApiError(res.status, tr('Server returned an unreadable response', '服务端返回了无法解析的响应'))
      }
      if (parsed.code !== 0) {
        throw new MailisleApiError(res.status, parsed.msg || tr('Operation did not succeed', '操作未成功'), parsed.code)
      }
      return parsed.data
    } catch (err) {
      if (err instanceof MailisleApiError) throw err
      if (err instanceof DOMException && err.name === 'AbortError') {
        throw new MailisleApiError(0, signal?.aborted ? tr('Request cancelled', '请求已取消') : tr('Request timed out. Please check your network connection.', '请求超时，请检查网络连接'))
      }
      const rawMsg = err instanceof Error ? err.message : ''
      if (!rawMsg || /^(failed to fetch|load failed|networkerror\b|fetch failed)/i.test(rawMsg.trim())) {
        throw new MailisleApiError(0, tr('Unable to reach the MailIsle server right now. Please check your connection and try again.', '暂时无法连接到 MailIsle 服务器，请检查网络或稍后重试。'))
      }
      throw new MailisleApiError(0, rawMsg)
    } finally {
      clearTimeout(timer)
      signal?.removeEventListener('abort', onExternalAbort)
    }
  }

  async function fetchBlob(path: string, signal?: AbortSignal): Promise<Blob> {
    const headers: Record<string, string> = {
      'Accept-Language': getLocale() === 'zh' ? 'zh-CN' : 'en'
    }
    const token = cfg.getToken()
    if (token) headers.Authorization = `Bearer ${token}`

    const res = await fetch(resolveUrl(path), { headers, signal })
    if (res.status === 401) {
      cfg.onUnauthorized?.()
      throw new MailisleApiError(401, tr('Session expired. Please sign in again.', '登录已过期，请重新登录'))
    }
    if (!res.ok) {
      throw new MailisleApiError(res.status, tr(`Failed to load attachment (HTTP ${res.status})`, `附件加载失败（HTTP ${res.status}）`))
    }
    return await res.blob()
  }

  return {
    // System & Auth
    getStatus: () => request<SystemStatus>('/api/v1/system/status', { auth: false, timeoutMs: 10_000 }),
    getCapabilities: () => request<SystemCapabilities>('/api/v1/system/capabilities'),
    setup: (username: string, password: string, setupToken: string) =>
      request<AuthView>('/api/v1/auth/setup', {
        method: 'POST',
        auth: false,
        body: { username, password, setupToken }
      }),
    register: (username: string, password: string) =>
      request<AuthView>('/api/v1/auth/register', {
        method: 'POST',
        auth: false,
        body: { username, password }
      }),
    login: (username: string, password: string) =>
      request<AuthView>('/api/v1/auth/login', {
        method: 'POST',
        auth: false,
        body: { username, password }
      }),
    loginDemo: () =>
      request<AuthView>('/api/v1/auth/demo', {
        method: 'POST',
        auth: false
      }),
    startSocialAuth: (provider: string) =>
      request<SocialAuthStartView>('/api/v1/auth/social/start', {
        method: 'POST',
        auth: false,
        body: { provider }
      }),
    pollSocialAuth: (flowId: string) =>
      request<SocialAuthPollView>(`/api/v1/auth/social/flows/${encodeURIComponent(flowId)}`, {
        auth: false,
        timeoutMs: 15_000
      }),
    me: () => request<Owner>('/api/v1/auth/me'),
    logout: () => request<boolean>('/api/v1/auth/logout', { method: 'POST' }),
    accountSecurity: async (): Promise<AccountSecurity> => {
      const me = await request<Owner & Partial<AccountSecurity>>('/api/v1/auth/me')
      return {
        supported: me.hasPassword !== undefined,
        hasPassword: me.hasPassword ?? true,
        hasRecoveryCode: me.hasRecoveryCode ?? false,
        identityProviders: me.identityProviders ?? []
      }
    },
    /** Confirms this session's owner with a linked provider; poll the flow with pollSocialAuth. */
    startReauthentication: (provider: string) =>
      request<SocialAuthStartView>('/api/v1/auth/reauth/social', {
        method: 'POST',
        body: { provider }
      }),
    changePassword: (currentPassword: string, newPassword: string) =>
      request<boolean>('/api/v1/auth/password', {
        method: 'POST',
        body: { currentPassword, newPassword }
      }),
    createRecoveryCode: (password: string) =>
      request<{ recoveryCode: string }>('/api/v1/auth/recovery-code', {
        method: 'POST',
        body: { password }
      }),
    recoverAccount: (username: string, recoveryCode: string, newPassword: string) =>
      request<AuthView>('/api/v1/auth/recover', {
        method: 'POST',
        auth: false,
        body: { username, recoveryCode, newPassword }
      }),
    deleteOwnerAccount: (password: string) =>
      request<boolean>('/api/v1/auth/account/delete', {
        method: 'POST',
        body: { password }
      }),

    // Providers & Discovery
    listProviders: () => request<ProviderPreset[]>('/api/v1/providers'),
    discoverMailbox: (email: string) =>
      request<MailboxConfiguration>('/api/v1/providers/discover', {
        method: 'POST',
        body: { email }
      }),

    // Accounts
    listAccounts: () => request<AccountView[]>('/api/v1/accounts'),
    createAccount: (input: AccountInput) =>
      request<AccountView>('/api/v1/accounts', { method: 'POST', body: input, timeoutMs: 45_000 }),
    updateAccount: (id: string, input: AccountInput) =>
      request<AccountView>(`/api/v1/accounts/${encodeURIComponent(id)}`, {
        method: 'PUT',
        body: input,
        timeoutMs: 45_000
      }),
    deleteAccount: (id: string) =>
      request<boolean>(`/api/v1/accounts/${encodeURIComponent(id)}`, { method: 'DELETE' }),
    checkAccount: (id: string) =>
      request<boolean>(`/api/v1/accounts/${encodeURIComponent(id)}/check`, {
        method: 'POST',
        timeoutMs: 45_000
      }),
    listFolders: (accountId: string) =>
      request<FolderView[]>(`/api/v1/accounts/${encodeURIComponent(accountId)}/folders`, {
        timeoutMs: 30_000
      }),
    createFolder: (accountId: string, name: string) =>
      request<FolderView>(`/api/v1/accounts/${encodeURIComponent(accountId)}/folders`, {
        method: 'POST',
        body: { name },
        timeoutMs: 30_000
      }),
    deleteFolder: (accountId: string, path: string) =>
      request<boolean>(
        `/api/v1/accounts/${encodeURIComponent(accountId)}/folders?path=${encodeURIComponent(path)}`,
        { method: 'DELETE', timeoutMs: 30_000 }
      ),

    // OAuth
    listOAuthProviders: () => request<OAuthProviderView[]>('/api/v1/oauth/providers'),
    startOAuthFlow: (input: OAuthStartInput) =>
      request<OAuthStartView>('/api/v1/oauth/flows', { method: 'POST', body: input }),
    getOAuthFlowStatus: (id: string) =>
      request<OAuthFlowView>(`/api/v1/oauth/flows/${encodeURIComponent(id)}`),
    cancelOAuthFlow: (id: string) =>
      request<boolean>(`/api/v1/oauth/flows/${encodeURIComponent(id)}`, { method: 'DELETE' }),

    // Conversations (Chat view) & Contacts
    listConversations: () => request<ConversationView[]>('/api/v1/conversations'),
    listContacts: (query?: string, limit = 20) => {
      const sp = new URLSearchParams({ limit: String(limit) })
      if (query && query.trim()) sp.set('q', query.trim())
      return request<ContactSuggestion[]>(`/api/v1/contacts?${sp.toString()}`)
    },
    pollChanges: (after?: number, signal?: AbortSignal) => {
      const qs = after !== undefined ? `?after=${encodeURIComponent(String(after))}&delta=true` : ''
      return request<ChangesResponse>(`/api/v1/conversations/changes${qs}`, {
        signal,
        timeoutMs: 35_000
      })
    },
    syncConversations: (background = true) =>
      request<ConversationSync>(`/api/v1/conversations/sync?background=${background ? 'true' : 'false'}`, {
        method: 'POST',
        timeoutMs: background ? 15_000 : 120_000
      }),
    getSyncStatus: () => request<ConversationSync>('/api/v1/conversations/sync'),
    markAllRead: (accountId?: string | null) =>
      request<MarkReadResult>('/api/v1/conversations/seen', {
        method: 'POST',
        body: { accountId: accountId ?? null },
        timeoutMs: 45_000
      }),
    markConversationRead: (id: string) =>
      request<MarkReadResult>(`/api/v1/conversations/${encodeURIComponent(id)}/seen`, {
        method: 'POST',
        timeoutMs: 45_000
      }),
    getConversationMessages: (id: string) =>
      request<CachedMail[]>(`/api/v1/conversations/${encodeURIComponent(id)}`),
    getConversationTimeline: (
      id: string,
      params: { view: 'unread' | 'earlier'; beforeAt?: number; beforeId?: string; replyAccount?: string }
    ) => {
      const sp = new URLSearchParams({ view: params.view })
      if (params.beforeAt !== undefined && params.beforeId) {
        sp.set('beforeAt', String(params.beforeAt))
        sp.set('beforeId', params.beforeId)
      }
      if (params.replyAccount) {
        sp.set('replyAccount', params.replyAccount)
      }
      return request<ConversationTimeline>(`/api/v1/conversations/${encodeURIComponent(id)}?${sp.toString()}`)
    },
    getConversationDetail: (conversationId: string, messageId: string, markSeen = true) =>
      request<MessageDetail>(
        `/api/v1/conversations/${encodeURIComponent(conversationId)}/messages/${encodeURIComponent(messageId)}?markSeen=${markSeen ? 'true' : 'false'}`,
        { timeoutMs: 45_000 }
      ),
    markConversationMessageSeen: (conversationId: string, messageId: string) =>
      request<boolean>(
        `/api/v1/conversations/${encodeURIComponent(conversationId)}/messages/${encodeURIComponent(messageId)}/seen`,
        { method: 'PATCH' }
      ),
    setStarred: (conversationId: string, messageId: string, starred: boolean) =>
      request<MessageSummary>(
        `/api/v1/conversations/${encodeURIComponent(conversationId)}/messages/${encodeURIComponent(messageId)}/starred`,
        { method: 'PATCH', body: { starred } }
      ),
    trashConversationMessage: (conversationId: string, messageId: string) =>
      request<MoveReceipt | true>(
        `/api/v1/conversations/${encodeURIComponent(conversationId)}/messages/${encodeURIComponent(messageId)}/trash?receipt=true`,
        { method: 'POST', timeoutMs: 30_000 }
      ),
    archiveConversationMessage: (conversationId: string, messageId: string) =>
      request<MessageSummary | MoveReceipt | true>(
        `/api/v1/conversations/${encodeURIComponent(conversationId)}/messages/${encodeURIComponent(messageId)}/archive?includeSummary=true&receipt=true`,
        { method: 'POST', timeoutMs: 30_000 }
      ),
    spamConversationMessage: (conversationId: string, messageId: string) =>
      request<MoveReceipt | true>(
        `/api/v1/conversations/${encodeURIComponent(conversationId)}/messages/${encodeURIComponent(messageId)}/spam?receipt=true`,
        { method: 'POST', timeoutMs: 30_000 }
      ),
    moveConversationMessage: (conversationId: string, messageId: string, folder: string) =>
      request<MoveReceipt | true>(
        `/api/v1/conversations/${encodeURIComponent(conversationId)}/messages/${encodeURIComponent(messageId)}/move?receipt=true`,
        { method: 'POST', body: { folder }, timeoutMs: 30_000 }
      ),
    snoozeConversation: (conversationId: string, until: number | null) =>
      request<boolean>(`/api/v1/conversations/${encodeURIComponent(conversationId)}/snooze`, {
        method: 'PATCH',
        body: { until }
      }),
    archiveConversation: (conversationId: string, archived: boolean) =>
      request<boolean>(`/api/v1/conversations/${encodeURIComponent(conversationId)}/archive`, {
        method: 'PATCH',
        body: { archived }
      }),
    muteConversation: (conversationId: string, muted: boolean) =>
      request<boolean>(`/api/v1/conversations/${encodeURIComponent(conversationId)}/mute`, {
        method: 'PATCH',
        body: { muted }
      }),
    searchHistory: (query: HistoryQuery) =>
      request<HistoryResult>('/api/v1/conversations/history', {
        method: 'POST',
        body: query,
        timeoutMs: 60_000
      }),
    getContactHistory: (email: string, subject?: string, limit = 50) => {
      const sp = new URLSearchParams({ email, limit: String(limit) })
      if (subject && subject.trim()) sp.set('subject', subject.trim())
      return request<ContactHistoryResponse>(`/api/v1/contacts/history?${sp.toString()}`)
    },

    // Mail view & Folders
    listMessages: (params: { accountId?: string | null; folder?: string; limit?: number; live?: boolean } = {}) => {
      const sp = new URLSearchParams()
      if (params.accountId) sp.set('accountId', params.accountId)
      const folder = params.folder || 'INBOX'
      sp.set('folder', folder)
      sp.set('limit', String(params.limit || 50))
      if (!params.live && folder.toUpperCase() === 'INBOX') sp.set('cached', 'true')
      return request<InboxView>(`/api/v1/messages?${sp.toString()}`, { timeoutMs: 45_000 })
    },
    searchLocalMessages: (params: {
      q: string
      accountId?: string | null
      hasAttachment?: boolean
      unreadOnly?: boolean
      limit?: number
    }) => {
      const sp = new URLSearchParams({ q: params.q || '', limit: String(params.limit || 50) })
      if (params.accountId) sp.set('accountId', params.accountId)
      if (params.hasAttachment) sp.set('hasAttachment', 'true')
      if (params.unreadOnly) sp.set('unreadOnly', 'true')
      return request<MessageSummary[]>(`/api/v1/messages/search?${sp.toString()}`)
    },
    unsubscribeMessage: (id: string) =>
      request<UnsubscribeResult>(`/api/v1/messages/${encodeURIComponent(id)}/unsubscribe`, {
        method: 'POST',
        timeoutMs: 30_000
      }),
    sendCalendarRsvp: (id: string, status: 'ACCEPTED' | 'TENTATIVE' | 'DECLINED', requestId: string, comment?: string) =>
      request<SendResult>(`/api/v1/messages/${encodeURIComponent(id)}/rsvp`, {
        method: 'POST',
        body: { status, requestId, comment: comment || null },
        timeoutMs: 60_000
      }),
    downloadRawMessageBlob: (id: string, inline = false, signal?: AbortSignal) =>
      fetchBlob(`/api/v1/messages/${encodeURIComponent(id)}/raw?inline=${inline ? 'true' : 'false'}`, signal),
    setMessageLabels: (id: string, labelIds: string[]) =>
      request<boolean>(`/api/v1/messages/${encodeURIComponent(id)}/labels`, {
        method: 'PUT',
        body: { labelIds }
      }),
    setMessageStarred: (id: string, starred: boolean) =>
      request<boolean>(`/api/v1/messages/${encodeURIComponent(id)}/starred`, {
        method: 'PATCH',
        body: { starred }
      }),
    getMessageTriageState: () => request<MessageTriageState>('/api/v1/messages/triage-state'),
    setMessagePinned: (id: string, pinned: boolean) =>
      request<boolean>(`/api/v1/messages/${encodeURIComponent(id)}/pin`, {
        method: 'PATCH',
        body: { pinned }
      }),
    setMessageSnoozed: (id: string, until: number | null) =>
      request<boolean>(`/api/v1/messages/${encodeURIComponent(id)}/snooze`, {
        method: 'PATCH',
        body: { until }
      }),

    // Labels, Rules & Templates
    listLabels: () => request<MailLabelView[]>('/api/v1/labels'),
    createLabel: (input: MailLabelInput) => request<MailLabelView>('/api/v1/labels', { method: 'POST', body: input }),
    updateLabel: (id: string, input: MailLabelInput) =>
      request<MailLabelView>(`/api/v1/labels/${encodeURIComponent(id)}`, { method: 'PUT', body: input }),
    deleteLabel: (id: string) =>
      request<boolean>(`/api/v1/labels/${encodeURIComponent(id)}`, { method: 'DELETE' }),
    getLabelAssignments: () => request<Record<string, string[]>>('/api/v1/labels/assignments'),
    getMessagesForLabel: (id: string) => request<MessageSummary[]>(`/api/v1/labels/${encodeURIComponent(id)}/messages`),

    cacheUsage: () => request<StorageView>('/api/v1/storage/cache'),
    saveCachePolicy: (body: StoragePolicy) => request<StorageView>('/api/v1/storage/cache', { method: 'PUT', body }),
    clearServerBodies: () => request<StorageView>('/api/v1/storage/cache/clear', {
      method: 'POST', body: { confirm: true }, timeoutMs: 120_000
    }),
    trashPreview: (accountId: string) =>
      request<{ count: number, protectedCount: number, confirmation: string }>(
        `/api/v1/accounts/${encodeURIComponent(accountId)}/trash/preview`, { timeoutMs: 120_000 }),
    emptyTrash: (accountId: string, confirmation: string) =>
      request<{ deleted: number, failed: number, protectedCount: number }>(
        `/api/v1/accounts/${encodeURIComponent(accountId)}/trash/empty`,
        { method: 'POST', body: { confirmation }, timeoutMs: 180_000 }),
    listRules: () => request<MailRuleView[]>('/api/v1/rules'),
    createRule: (input: MailRuleInput) => request<MailRuleView>('/api/v1/rules', { method: 'POST', body: input }),
    updateRule: (id: string, input: MailRuleInput) =>
      request<MailRuleView>(`/api/v1/rules/${encodeURIComponent(id)}`, { method: 'PUT', body: input }),
    deleteRule: (id: string) =>
      request<boolean>(`/api/v1/rules/${encodeURIComponent(id)}`, { method: 'DELETE' }),
    runRules: (dryRun = false) =>
      request<RuleRunResult>(`/api/v1/rules/run?dryRun=${dryRun ? 'true' : 'false'}`, {
        method: 'POST',
        timeoutMs: 60_000
      }),

    listTemplates: () => request<MailTemplateView[]>('/api/v1/templates'),
    createTemplate: (input: MailTemplateInput) =>
      request<MailTemplateView>('/api/v1/templates', { method: 'POST', body: input }),
    updateTemplate: (id: string, input: MailTemplateInput) =>
      request<MailTemplateView>(`/api/v1/templates/${encodeURIComponent(id)}`, { method: 'PUT', body: input }),
    deleteTemplate: (id: string) =>
      request<boolean>(`/api/v1/templates/${encodeURIComponent(id)}`, { method: 'DELETE' }),
    getMessageDetail: (id: string) =>
      request<MessageDetail>(`/api/v1/messages/${encodeURIComponent(id)}?cached=true`, { timeoutMs: 45_000 }),
    setMessageSeen: (id: string, seen: boolean) =>
      request<boolean>(`/api/v1/messages/${encodeURIComponent(id)}/seen`, {
        method: 'PATCH',
        body: { seen }
      }),
    trashMessage: (id: string) =>
      request<MoveReceipt | true>(`/api/v1/messages/${encodeURIComponent(id)}/trash?receipt=true`, {
        method: 'POST',
        timeoutMs: 30_000
      }),
    archiveMessage: (id: string) =>
      request<MoveReceipt | true>(`/api/v1/messages/${encodeURIComponent(id)}/archive?receipt=true`, {
        method: 'POST',
        timeoutMs: 30_000
      }),
    spamMessage: (id: string) =>
      request<MoveReceipt | true>(`/api/v1/messages/${encodeURIComponent(id)}/spam?receipt=true`, {
        method: 'POST',
        timeoutMs: 30_000
      }),
    moveMessage: (id: string, folder: string) =>
      request<MoveReceipt | true>(`/api/v1/messages/${encodeURIComponent(id)}/move?receipt=true`, {
        method: 'POST',
        body: { folder },
        timeoutMs: 30_000
      }),
    undoMove: (token: string) =>
      request<BatchMailResult>(`/api/v1/messages/undo/${encodeURIComponent(token)}`, { method: 'POST', timeoutMs: 60_000 }),
    batchMailAction: (input: BatchMailInput) =>
      request<BatchMailResult>('/api/v1/messages/batch', {
        method: 'POST',
        body: input,
        timeoutMs: 60_000
      }),
    permanentlyDeleteMessage: (id: string) =>
      request<boolean>(`/api/v1/messages/${encodeURIComponent(id)}`, {
        method: 'DELETE',
        timeoutMs: 30_000
      }),
    downloadAttachmentBlob: (messageId: string, part: string, signal?: AbortSignal) =>
      fetchBlob(`/api/v1/messages/${encodeURIComponent(messageId)}/attachments/${encodeURIComponent(part)}`, signal),
    downloadAttachmentsZipBlob: (messageId: string, signal?: AbortSignal) =>
      fetchBlob(`/api/v1/messages/${encodeURIComponent(messageId)}/attachments/zip`, signal),
    previewAttachment: (messageId: string, part: string) =>
      request<import('~/types/mailisle').AttachmentPreviewResult>(
        `/api/v1/messages/${encodeURIComponent(messageId)}/attachments/${encodeURIComponent(part)}/preview`,
        { timeoutMs: 35_000 }
      ),

    // Send (non-idempotent safe: caller supplies stable UUID requestId)
    sendMail: (input: SendInput, files: File[] = []) => {
      if (files.length > MAX_SEND_ATTACHMENTS) {
        return Promise.reject(new MailisleApiError(413, tr(`Up to ${MAX_SEND_ATTACHMENTS} attachments per message`, `每封邮件最多 ${MAX_SEND_ATTACHMENTS} 个附件`)))
      }
      const totalBytes = files.reduce((sum, f) => sum + f.size, 0)
      if (totalBytes > MAX_SEND_ATTACHMENT_BYTES) {
        return Promise.reject(new MailisleApiError(413, tr('Total attachment size cannot exceed 10 MB', '附件合计不能超过 10 MB')))
      }
      if (files.length === 0) {
        return request<SendResult>('/api/v1/send', {
          method: 'POST',
          body: input,
          timeoutMs: 60_000
        })
      }
      const formData = new FormData()
      formData.append('message', new Blob([JSON.stringify(input)], { type: 'application/json' }))
      for (const file of files) {
        formData.append('attachments', file, file.name)
      }
      return request<SendResult>('/api/v1/send', {
        method: 'POST',
        formData,
        timeoutMs: 90_000
      })
    },
    getSendStatus: (requestId: string) =>
      request<SendResult>(`/api/v1/send/${encodeURIComponent(requestId)}`),

    // Scheduled sends
    listScheduledSends: () => request<ScheduledSendView[]>('/api/v1/scheduled-sends'),
    scheduleSend: (message: SendInput, sendAt: number, files: File[] = []) => {
      if (files.length > MAX_SEND_ATTACHMENTS) {
        return Promise.reject(new MailisleApiError(413, tr(`Up to ${MAX_SEND_ATTACHMENTS} attachments per message`, `每封邮件最多 ${MAX_SEND_ATTACHMENTS} 个附件`)))
      }
      const totalBytes = files.reduce((sum, f) => sum + f.size, 0)
      if (totalBytes > MAX_SEND_ATTACHMENT_BYTES) {
        return Promise.reject(new MailisleApiError(413, tr('Total attachment size cannot exceed 10 MB', '附件合计不能超过 10 MB')))
      }
      const payload = { message, sendAt }
      if (files.length === 0) {
        return request<ScheduledSendView>('/api/v1/scheduled-sends', {
          method: 'POST',
          body: payload,
          timeoutMs: 30_000
        })
      }
      const formData = new FormData()
      formData.append('message', new Blob([JSON.stringify(payload)], { type: 'application/json' }))
      for (const file of files) {
        formData.append('attachments', file, file.name)
      }
      return request<ScheduledSendView>('/api/v1/scheduled-sends', {
        method: 'POST',
        formData,
        timeoutMs: 60_000
      })
    },
    cancelScheduledSend: (id: string) =>
      request<boolean>(`/api/v1/scheduled-sends/${encodeURIComponent(id)}`, { method: 'DELETE' }),

    // Synced Drafts
    listDrafts: (slot?: string) => {
      const qs = slot ? `?slot=${encodeURIComponent(slot)}` : ''
      return request<{ drafts: DraftSummary[] }>(`/api/v1/drafts${qs}`)
    },
    getDraft: (id: string) => request<DraftView>(`/api/v1/drafts/${encodeURIComponent(id)}`),
    saveDraft: (id: string, payload: DraftWrite, files: File[] = []) => {
      if (files.length === 0) {
        return request<DraftView>(`/api/v1/drafts/${encodeURIComponent(id)}`, {
          method: 'PUT',
          body: payload
        })
      }
      const formData = new FormData()
      formData.append('message', new Blob([JSON.stringify(payload)], { type: 'application/json' }))
      for (const file of files) {
        formData.append('attachments', file, file.name)
      }
      return request<DraftView>(`/api/v1/drafts/${encodeURIComponent(id)}`, {
        method: 'PUT',
        formData,
        timeoutMs: 60_000
      })
    },
    deleteDraft: (id: string, revision: string) =>
      request<boolean>(
        `/api/v1/drafts/${encodeURIComponent(id)}?revision=${encodeURIComponent(revision)}`,
        { method: 'DELETE' }
      ),
    downloadDraftFileBlob: (id: string, fileId: string, revision: string) =>
      fetchBlob(
        `/api/v1/drafts/${encodeURIComponent(id)}/files/${encodeURIComponent(fileId)}?revision=${encodeURIComponent(revision)}`
      ),

    // Translation & AI Assistant
    translateMail: (input: { subject: string; text: string; html?: string | null; targetLang: string; sourceLang?: string }) =>
      request<TranslateResult>('/api/v1/translate', {
        method: 'POST',
        body: {
          subject: input.subject,
          text: input.text,
          ...(input.html ? { html: input.html } : {}),
          targetLang: input.targetLang,
          sourceLang: input.sourceLang || 'auto'
        },
        timeoutMs: 30_000
      }),
    summarizeMail: (input: { subject: string; from: string; text: string; language?: string }) =>
      request<AiSummaryResult>('/api/v1/ai/summarize', {
        method: 'POST',
        body: {
          subject: input.subject,
          from: input.from,
          text: input.text,
          language: input.language || 'zh-CN'
        },
        timeoutMs: 40_000
      }),
    draftAiReply: (input: { subject: string; from: string; text: string; tone: string; instruction?: string; language?: string }) =>
      request<AiReplyDraftResult>('/api/v1/ai/reply-draft', {
        method: 'POST',
        body: {
          subject: input.subject,
          from: input.from,
          text: input.text,
          tone: input.tone,
          instruction: input.instruction || '',
          language: input.language || 'zh-CN'
        },
        timeoutMs: 40_000
      }),

    // Attachments Hub & Subscriptions Hub
    listAttachmentsHub: (params: { accountId?: string | null; type?: string; q?: string; limit?: number; offset?: number } = {}) => {
      const sp = new URLSearchParams()
      if (params.accountId) sp.set('accountId', params.accountId)
      if (params.type) sp.set('type', params.type)
      if (params.q?.trim()) sp.set('q', params.q.trim())
      sp.set('limit', String(params.limit || 80))
      sp.set('offset', String(params.offset || 0))
      return request<AttachmentHubPage>(`/api/v1/attachments?${sp.toString()}`)
    },
    listSubscriptionsHub: (params: { accountId?: string | null; q?: string; limit?: number } = {}) => {
      const sp = new URLSearchParams()
      if (params.accountId) sp.set('accountId', params.accountId)
      if (params.q?.trim()) sp.set('q', params.q.trim())
      sp.set('limit', String(params.limit || 60))
      return request<SubscriptionHubPage>(`/api/v1/subscriptions?${sp.toString()}`)
    },
    unsubscribeSubscription: (input: { messageId?: string; senderEmail?: string }) =>
      request<UnsubscribeResult>('/api/v1/subscriptions/unsubscribe', {
        method: 'POST',
        body: input,
        timeoutMs: 30_000
      }),
    cleanupSubscription: (input: { senderEmail: string; action: 'ARCHIVE' | 'TRASH'; accountId?: string | null }) =>
      request<BatchMailResult>('/api/v1/subscriptions/cleanup', {
        method: 'POST',
        body: input,
        timeoutMs: 60_000
      }),

    // Synced Smart Views / Saved Searches
    listSavedSearches: () =>
      request<import('~/types/mailisle').SavedSearchView[]>('/api/v1/saved-searches'),
    createSavedSearch: (input: { name: string; query: string; icon?: string }) =>
      request<import('~/types/mailisle').SavedSearchView>('/api/v1/saved-searches', {
        method: 'POST',
        body: input
      }),
    deleteSavedSearch: (id: string) =>
      request<boolean>(`/api/v1/saved-searches/${encodeURIComponent(id)}`, {
        method: 'DELETE'
      }),

    // AI / MCP Personal Access Tokens, Audit Log & OAuth 2.1 Grants
    listApiTokens: () => request<ApiTokenView[]>('/api/v1/api-tokens'),
    createApiToken: (input: CreateApiTokenInput) =>
      request<ApiTokenCreatedView>('/api/v1/api-tokens', {
        method: 'POST',
        body: input
      }),
    revokeApiToken: (id: string) =>
      request<boolean>(`/api/v1/api-tokens/${encodeURIComponent(id)}`, { method: 'DELETE' }),
    listMcpAuditLogs: (limit = 30) =>
      request<McpAuditLogView[]>(`/api/v1/api-tokens/audit?limit=${encodeURIComponent(String(limit))}`),
    listMcpOAuthGrants: () => request<McpOAuthGrantView[]>('/api/v1/oauth/mcp/grants'),
    revokeMcpOAuthGrant: (id: string) =>
      request<boolean>(`/api/v1/oauth/mcp/grants/${encodeURIComponent(id)}`, { method: 'DELETE' }),
    getMcpOAuthClientInfo: (params: {
      clientId: string
      redirectUri: string
      scope?: string
      codeChallenge: string
      codeChallengeMethod?: string
    }) => {
      const q = new URLSearchParams({
        client_id: params.clientId,
        redirect_uri: params.redirectUri,
        code_challenge: params.codeChallenge,
        code_challenge_method: params.codeChallengeMethod || 'S256'
      })
      if (params.scope) q.set('scope', params.scope)
      return request<McpOAuthClientInfoView>(`/api/v1/oauth/mcp/client-info?${q.toString()}`)
    },
    approveMcpOAuth: (input: {
      clientId: string
      redirectUri: string
      scopes: ApiTokenScope[]
      allowedAccountIds?: string[]
      codeChallenge: string
      codeChallengeMethod?: string
      state?: string
    }) =>
      request<{ redirectUrl: string }>('/api/v1/oauth/mcp/approve', {
        method: 'POST',
        body: input
      })
  }
}

export type MailisleApiClient = ReturnType<typeof createMailisleApiClient>
