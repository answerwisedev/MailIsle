import { defineStore } from 'pinia'
import { useUiPrefs } from '~/composables/useUiPrefs'
import { MailisleApiError } from '~/composables/useMailisleApi'
import { useAuthStore } from '~/stores/auth'
import type {
  AccountInput,
  AccountView,
  BatchMailAction,
  BatchMailResult,
  CachedMail,
  ContactSuggestion,
  ConversationView,
  DraftSummary,
  DraftView,
  DraftWrite,
  FolderView,
  MailboxFailure,
  MailLabelInput,
  MailLabelView,
  MailRuleInput,
  MailRuleView,
  MailTemplateInput,
  MailTemplateView,
  MessageDetail,
  MessageSummary,
  OAuthProviderView,
  PendingSendRecord,
  ProviderPreset,
  RuleRunResult,
  ScheduledSendView,
  SendInput,
  SendResult,
  TimelineCursor,
  UnsubscribeResult
} from '~/types/mailisle'
import { generateUuid } from '~/utils/format'

const PENDING_SENDS_KEY = 'mailisle_web_pending_sends_v1'

export const useMailStore = defineStore('mailisle-mail', () => {
  const auth = useAuthStore()

  // Core metadata
  const accounts = ref<AccountView[]>([])
  const providers = ref<ProviderPreset[]>([])
  const oauthProviders = ref<OAuthProviderView[]>([])

  // Conversations (chat mode)
  const conversations = ref<ConversationView[]>([])
  const selectedConversationId = ref<string | null>(null)
  const timelineByConversation = ref<Record<string, CachedMail[]>>({})
  const timelineCursorByConversation = ref<Record<string, TimelineCursor | null>>({})
  const timelineReplyToByConversation = ref<Record<string, string | null>>({})
  const loadingTimeline = ref(false)
  const loadingEarlier = ref(false)
  const detailCache = ref<Record<string, MessageDetail>>({})

  // Sync & real-time status
  const syncing = ref(false)
  const syncFailures = ref<MailboxFailure[]>([])
  const syncWarnings = ref<MailboxFailure[]>([])
  const liveMode = ref(false)
  const fastPolling = ref(false)
  const changeRevision = ref<number | undefined>(undefined)

  // Mail folder mode
  const selectedMailAccountId = ref<string | null>(null)
  const selectedFolder = ref<string>('INBOX')
  const foldersByAccount = ref<Record<string, FolderView[]>>({})
  const mailMessages = ref<MessageSummary[]>([])
  const mailFailures = ref<MailboxFailure[]>([])
  const loadingMail = ref(false)

  // Synced drafts, scheduled sends, labels, rules & templates
  const drafts = ref<DraftSummary[]>([])
  const loadingDrafts = ref(false)
  const scheduledSends = ref<ScheduledSendView[]>([])
  const labels = ref<MailLabelView[]>([])
  const labelAssignments = ref<Record<string, string[]>>({})
  const pinnedMessageIds = ref<string[]>([])
  const snoozedMessages = ref<Record<string, number>>({})
  const rules = ref<MailRuleView[]>([])
  const templates = ref<MailTemplateView[]>([])

  // Pending sends (strictly preserves requestId across network ambiguity)
  const pendingSends = ref<PendingSendRecord[]>([])

  // Contacts cache for recipient autocomplete
  const contacts = ref<ContactSuggestion[]>([])

  // Safe client-side 5s Undo Send queue (cancels strictly BEFORE any SMTP submission)
  interface QueuedSendState {
    id: string
    input: SendInput
    files: File[]
    conversationId?: string | null
    secondsLeft: number
    toLabel: string
    onUndo?: () => void
    onSent?: (result: SendResult) => void
  }
  const queuedSend = ref<QueuedSendState | null>(null)
  let undoCountdownTimer: ReturnType<typeof setInterval> | null = null

  // Remote history search
  const historyResults = ref<CachedMail[]>([])
  const historyWarnings = ref<string[]>([])
  const historySearching = ref(false)
  const historyMore = ref(false)
  const historyCursors = ref<Record<string, Record<string, string>>>({})

  // Toast feedback
  const toast = ref<{ kind: 'info' | 'success' | 'error'; text: string } | null>(null)
  let toastTimer: ReturnType<typeof setTimeout> | null = null
  let changeAbort: AbortController | null = null
  let changeRunning = false

  function showToast(text: string, kind: 'info' | 'success' | 'error' = 'info') {
    toast.value = { kind, text }
    if (toastTimer) clearTimeout(toastTimer)
    toastTimer = setTimeout(() => {
      toast.value = null
    }, 4500)
  }

  function loadPendingSends() {
    if (!import.meta.client) return
    try {
      const raw = localStorage.getItem(PENDING_SENDS_KEY)
      if (raw) {
        const parsed = JSON.parse(raw)
        if (Array.isArray(parsed)) pendingSends.value = parsed
      }
    } catch {
      pendingSends.value = []
    }
  }

  function persistPendingSends() {
    if (!import.meta.client) return
    try {
      localStorage.setItem(PENDING_SENDS_KEY, JSON.stringify(pendingSends.value))
    } catch {
      // ignore storage errors
    }
  }

  const selectedConversation = computed(() =>
    conversations.value.find(c => c.id === selectedConversationId.value) || null
  )

  const totalUnreadCount = computed(() =>
    conversations.value.reduce((sum, c) => sum + (c.unreadCount || 0), 0)
  )

  async function bootstrap(): Promise<void> {
    if (!auth.isAuthenticated) return
    loadPendingSends()
    const [accList, convList, provList, oauthList, draftList, schedList, labelList, assignMap, ruleList, tplList] = await Promise.all([
      auth.api.listAccounts().catch(() => [] as AccountView[]),
      auth.api.listConversations().catch(() => [] as ConversationView[]),
      auth.api.listProviders().catch(() => [] as ProviderPreset[]),
      auth.api.listOAuthProviders().catch(() => [] as OAuthProviderView[]),
      auth.api.listDrafts().then(r => r.drafts || []).catch(() => [] as DraftSummary[]),
      auth.api.listScheduledSends().catch(() => [] as ScheduledSendView[]),
      auth.api.listLabels().catch(() => [] as MailLabelView[]),
      auth.api.getLabelAssignments().catch(() => ({} as Record<string, string[]>)),
      auth.api.listRules().catch(() => [] as MailRuleView[]),
      auth.api.listTemplates().catch(() => [] as MailTemplateView[])
    ])
    accounts.value = accList
    conversations.value = convList
    providers.value = provList
    oauthProviders.value = oauthList
    drafts.value = draftList
    scheduledSends.value = schedList
    labels.value = labelList
    labelAssignments.value = assignMap
    rules.value = ruleList
    templates.value = tplList

    if (accounts.value.length > 0) {
      triggerBackgroundSync()
      loadMailList(null, 'INBOX').catch(() => {})
    }
    startChangeLoop()
  }

  function resetAll() {
    stopChangeLoop()
    accounts.value = []
    conversations.value = []
    selectedConversationId.value = null
    timelineByConversation.value = {}
    timelineCursorByConversation.value = {}
    timelineReplyToByConversation.value = {}
    detailCache.value = {}
    syncFailures.value = []
    syncWarnings.value = []
    mailMessages.value = []
    mailFailures.value = []
    foldersByAccount.value = {}
    drafts.value = []
    scheduledSends.value = []
    labels.value = []
    labelAssignments.value = {}
    rules.value = []
    templates.value = []
    historyResults.value = []
    historyWarnings.value = []
    liveMode.value = false
    fastPolling.value = false
    changeRevision.value = undefined
  }

  async function refreshAccounts() {
    accounts.value = await auth.api.listAccounts()
  }

  async function refreshConversations() {
    const prevUnread = new Map(conversations.value.map(c => [c.id, c.unreadCount]))
    const nextList = await auth.api.listConversations()
    conversations.value = nextList
    if (import.meta.client) {
      const ui = useUiPrefs()
      for (const conv of nextList) {
        if (conv.muted || (conv.snoozedUntil && conv.snoozedUntil > Date.now())) continue
        const before = prevUnread.get(conv.id) ?? 0
        if (conv.unreadCount > before) {
          ui.notifyNewMail(conv.title || '信屿新邮件', conv.lastSubject || '收到新邮件')
          break
        }
      }
    }
    if (selectedConversationId.value) {
      await refreshOpenConversation(selectedConversationId.value)
    }
  }

  async function triggerBackgroundSync(showNotification = false) {
    if (syncing.value || !auth.isAuthenticated) return
    syncing.value = true
    try {
      const res = await auth.api.syncConversations(true)
      syncFailures.value = res.failures || []
      syncWarnings.value = res.warnings || []
      if (!res.syncing) {
        syncing.value = false
        await refreshConversations()
        if (showNotification) showToast('邮箱同步完成', 'success')
        return
      }
      // Poll sync status until background task finishes
      const deadline = Date.now() + 90_000
      while (Date.now() < deadline && auth.isAuthenticated) {
        await new Promise(resolve => setTimeout(resolve, 1800))
        const status = await auth.api.getSyncStatus()
        syncFailures.value = status.failures || []
        syncWarnings.value = status.warnings || []
        if (!status.syncing) break
      }
      await refreshConversations()
      if (showNotification) {
        showToast(syncFailures.value.length > 0 ? '同步完成，部分邮箱有异常' : '邮箱同步完成', syncFailures.value.length > 0 ? 'info' : 'success')
      }
    } catch (err) {
      if (err instanceof MailisleApiError && err.status === 409) {
        // Already syncing
      } else if (showNotification) {
        showToast(err instanceof Error ? err.message : '同步失败', 'error')
      }
    } finally {
      syncing.value = false
    }
  }

  function startChangeLoop() {
    if (changeRunning || !auth.isAuthenticated || !import.meta.client) return
    changeRunning = true
    ;(async () => {
      while (changeRunning && auth.isAuthenticated) {
        changeAbort = new AbortController()
        try {
          const res = await auth.api.pollChanges(changeRevision.value, changeAbort.signal)
          const prev = changeRevision.value
          changeRevision.value = res.revision
          liveMode.value = Boolean(res.live)
          fastPolling.value = Boolean(res.fastPolling)
          if (prev !== undefined && res.revision !== prev) {
            await Promise.all([
              refreshConversations().catch(() => {}),
              refreshDrafts().catch(() => {}),
              refreshScheduledSends().catch(() => {})
            ])
          }
        } catch (err) {
          if (!changeRunning) break
          if (err instanceof MailisleApiError && err.status === 401) {
            changeRunning = false
            break
          }
          await new Promise(resolve => setTimeout(resolve, 5000))
        }
      }
    })()
  }

  function stopChangeLoop() {
    changeRunning = false
    changeAbort?.abort()
    changeAbort = null
  }

  async function openConversation(id: string) {
    selectedConversationId.value = id
    loadingTimeline.value = true
    try {
      const page = await auth.api.getConversationTimeline(id, { view: 'unread' })
      let entries = page.entries || []
      let nextCursor = page.next || null
      // If there are no unread messages, load the latest page of earlier messages so the chat isn't blank
      if (entries.length === 0 && nextCursor) {
        const earlier = await auth.api.getConversationTimeline(id, {
          view: 'earlier',
          beforeAt: nextCursor.at,
          beforeId: nextCursor.id
        })
        entries = earlier.entries || []
        nextCursor = earlier.next || null
      }
      timelineByConversation.value = { ...timelineByConversation.value, [id]: entries }
      timelineCursorByConversation.value = { ...timelineCursorByConversation.value, [id]: nextCursor }
      timelineReplyToByConversation.value = { ...timelineReplyToByConversation.value, [id]: page.replyTo || null }
      for (const entry of entries) {
        if (entry.detail) {
          detailCache.value[entry.id] = entry.detail
        }
      }
    } catch (err) {
      showToast(err instanceof Error ? err.message : '加载对话失败', 'error')
    } finally {
      loadingTimeline.value = false
    }
  }

  async function refreshOpenConversation(id: string) {
    try {
      const current = timelineByConversation.value[id] || []
      const page = await auth.api.getConversationTimeline(id, { view: 'unread' })
      const incoming = page.entries || []
      if (incoming.length === 0 && current.length > 0) return
      const byId = new Map<string, CachedMail>()
      for (const item of current) byId.set(item.id, item)
      for (const item of incoming) {
        byId.set(item.id, item)
        if (item.detail) detailCache.value[item.id] = item.detail
      }
      const merged = Array.from(byId.values()).sort((a, b) => a.summary.receivedAt - b.summary.receivedAt)
      timelineByConversation.value = { ...timelineByConversation.value, [id]: merged }
    } catch {
      // keep existing view on background refresh error
    }
  }

  async function loadEarlierMessages(id: string) {
    const cursor = timelineCursorByConversation.value[id]
    if (!cursor || loadingEarlier.value) return
    loadingEarlier.value = true
    try {
      const page = await auth.api.getConversationTimeline(id, {
        view: 'earlier',
        beforeAt: cursor.at,
        beforeId: cursor.id
      })
      const existing = timelineByConversation.value[id] || []
      const byId = new Map<string, CachedMail>()
      for (const item of page.entries || []) {
        byId.set(item.id, item)
        if (item.detail) detailCache.value[item.id] = item.detail
      }
      for (const item of existing) byId.set(item.id, item)
      const merged = Array.from(byId.values()).sort((a, b) => a.summary.receivedAt - b.summary.receivedAt)
      timelineByConversation.value = { ...timelineByConversation.value, [id]: merged }
      timelineCursorByConversation.value = { ...timelineCursorByConversation.value, [id]: page.next || null }
    } catch (err) {
      showToast(err instanceof Error ? err.message : '加载更早邮件失败', 'error')
    } finally {
      loadingEarlier.value = false
    }
  }

  async function fetchConversationDetail(conversationId: string, messageId: string, markSeen = true): Promise<MessageDetail> {
    const detail = await auth.api.getConversationDetail(conversationId, messageId, markSeen)
    detailCache.value[messageId] = detail
    // Update unread status locally
    if (markSeen) {
      const list = timelineByConversation.value[conversationId]
      if (list) {
        const item = list.find(e => e.id === messageId)
        if (item && item.summary.unread) {
          item.summary.unread = false
          const conv = conversations.value.find(c => c.id === conversationId)
          if (conv && conv.unreadCount > 0) conv.unreadCount -= 1
        }
      }
    }
    return detail
  }

  async function markConversationRead(conversationId: string) {
    try {
      const res = await auth.api.markConversationRead(conversationId)
      const conv = conversations.value.find(c => c.id === conversationId)
      if (conv) conv.unreadCount = res.remaining
      const list = timelineByConversation.value[conversationId]
      if (list && res.remaining === 0) {
        for (const item of list) item.summary.unread = false
      }
      showToast(res.failures.length ? '已标记部分已读' : '已全部标为已读', 'success')
    } catch (err) {
      showToast(err instanceof Error ? err.message : '标记已读失败', 'error')
    }
  }

  async function markAllRead(accountId?: string | null) {
    try {
      const res = await auth.api.markAllRead(accountId)
      await refreshConversations()
      showToast(`已标记 ${res.marked} 封为已读`, 'success')
    } catch (err) {
      showToast(err instanceof Error ? err.message : '全部已读失败', 'error')
    }
  }

  async function toggleStarred(conversationId: string, messageId: string, starred: boolean) {
    try {
      const updated = await auth.api.setStarred(conversationId, messageId, starred)
      const list = timelineByConversation.value[conversationId]
      if (list) {
        const entry = list.find(e => e.id === messageId)
        if (entry) entry.summary = { ...entry.summary, starred: updated.starred }
      }
      if (detailCache.value[messageId]) {
        detailCache.value[messageId] = {
          ...detailCache.value[messageId],
          summary: { ...detailCache.value[messageId].summary, starred: updated.starred }
        }
      }
      showToast(starred ? '已加入星标收藏' : '已取消收藏', 'success')
    } catch (err) {
      showToast(err instanceof Error ? err.message : '更新星标状态失败', 'error')
    }
  }

  async function trashConversationMessage(conversationId: string, messageId: string) {
    try {
      await auth.api.trashConversationMessage(conversationId, messageId)
      const list = timelineByConversation.value[conversationId]
      if (list) {
        timelineByConversation.value = {
          ...timelineByConversation.value,
          [conversationId]: list.filter(e => e.id !== messageId)
        }
      }
      await refreshConversations()
      showToast('已移入原邮箱垃圾箱', 'success')
    } catch (err) {
      showToast(err instanceof Error ? err.message : '移入垃圾箱失败', 'error')
    }
  }

  async function archiveConversationMessage(conversationId: string, messageId: string) {
    try {
      await auth.api.archiveConversationMessage(conversationId, messageId)
      const list = timelineByConversation.value[conversationId]
      if (list) {
        timelineByConversation.value = {
          ...timelineByConversation.value,
          [conversationId]: list.filter(e => e.id !== messageId)
        }
      }
      await refreshConversations()
      showToast('已归档邮件', 'success')
    } catch (err) {
      showToast(err instanceof Error ? err.message : '归档失败', 'error')
    }
  }

  async function spamConversationMessage(conversationId: string, messageId: string) {
    try {
      await auth.api.spamConversationMessage(conversationId, messageId)
      const list = timelineByConversation.value[conversationId]
      if (list) {
        timelineByConversation.value = {
          ...timelineByConversation.value,
          [conversationId]: list.filter(e => e.id !== messageId)
        }
      }
      await refreshConversations()
      showToast('已标记为垃圾邮件', 'success')
    } catch (err) {
      showToast(err instanceof Error ? err.message : '标记垃圾邮件失败', 'error')
    }
  }

  async function moveConversationMessage(conversationId: string, messageId: string, targetFolder: string) {
    try {
      await auth.api.moveConversationMessage(conversationId, messageId, targetFolder)
      const list = timelineByConversation.value[conversationId]
      if (list) {
        timelineByConversation.value = {
          ...timelineByConversation.value,
          [conversationId]: list.filter(e => e.id !== messageId)
        }
      }
      await refreshConversations()
      showToast('已移动到指定文件夹', 'success')
    } catch (err) {
      showToast(err instanceof Error ? err.message : '移动文件夹失败', 'error')
    }
  }

  // Mail & folder views
  async function loadFolders(accountId: string) {
    if (foldersByAccount.value[accountId]) return foldersByAccount.value[accountId]
    const list = await auth.api.listFolders(accountId)
    foldersByAccount.value = { ...foldersByAccount.value, [accountId]: list }
    return list
  }

  async function loadMailList(accountId = selectedMailAccountId.value, folder = selectedFolder.value) {
    selectedMailAccountId.value = accountId
    selectedFolder.value = accountId ? folder : 'INBOX'
    loadingMail.value = true
    try {
      const view = await auth.api.listMessages({
        accountId: selectedMailAccountId.value,
        folder: selectedFolder.value,
        limit: 50
      })
      mailMessages.value = view.messages || []
      mailFailures.value = view.failures || []
    } catch (err) {
      showToast(err instanceof Error ? err.message : '加载邮件列表失败', 'error')
    } finally {
      loadingMail.value = false
    }
  }

  async function setMailSeen(messageId: string, seen: boolean) {
    await auth.api.setMessageSeen(messageId, seen)
    const msg = mailMessages.value.find(m => m.id === messageId)
    if (msg) msg.unread = !seen
    if (detailCache.value[messageId]) {
      detailCache.value[messageId].summary.unread = !seen
    }
  }

  async function setMailStarred(messageId: string, starred: boolean) {
    await auth.api.setMessageStarred(messageId, starred)
    const msg = mailMessages.value.find(m => m.id === messageId)
    if (msg) msg.starred = starred
    if (detailCache.value[messageId]) {
      detailCache.value[messageId].summary.starred = starred
    }
    showToast(starred ? '已添加星标' : '已取消星标', 'success')
  }

  async function refreshMessageTriageState() {
    if (!auth.isAuthenticated) return
    try {
      const state = await auth.api.getMessageTriageState()
      pinnedMessageIds.value = state.pinnedIds || []
      snoozedMessages.value = state.snoozed || {}
    } catch {
      // optional on older servers
    }
  }

  async function setMailPinned(messageId: string, pinned: boolean) {
    const prev = [...pinnedMessageIds.value]
    pinnedMessageIds.value = pinned
      ? Array.from(new Set([messageId, ...pinnedMessageIds.value]))
      : pinnedMessageIds.value.filter(id => id !== messageId)
    try {
      await auth.api.setMessagePinned(messageId, pinned)
      showToast(pinned ? '已置顶到列表顶部' : '已取消置顶', 'success')
    } catch (err) {
      pinnedMessageIds.value = prev
      throw err
    }
  }

  async function setMailSnoozed(messageId: string, until: number | null) {
    const prev = { ...snoozedMessages.value }
    const next = { ...snoozedMessages.value }
    if (!until || until <= Date.now()) delete next[messageId]
    else next[messageId] = until
    snoozedMessages.value = next
    try {
      await auth.api.setMessageSnoozed(messageId, until)
      showToast(until ? '已设置稍后提醒' : '已取消稍后提醒并恢复至收件箱', 'success')
    } catch (err) {
      snoozedMessages.value = prev
      throw err
    }
  }

  async function trashMail(messageId: string) {
    await auth.api.trashMessage(messageId)
    mailMessages.value = mailMessages.value.filter(m => m.id !== messageId)
    delete detailCache.value[messageId]
    showToast('已移入原邮箱垃圾箱', 'success')
  }

  async function archiveMail(messageId: string) {
    await auth.api.archiveMessage(messageId)
    mailMessages.value = mailMessages.value.filter(m => m.id !== messageId)
    delete detailCache.value[messageId]
    showToast('已归档邮件', 'success')
  }

  async function spamMail(messageId: string) {
    await auth.api.spamMessage(messageId)
    mailMessages.value = mailMessages.value.filter(m => m.id !== messageId)
    delete detailCache.value[messageId]
    showToast('已标记为垃圾邮件', 'success')
  }

  async function moveMail(messageId: string, targetFolder: string) {
    await auth.api.moveMessage(messageId, targetFolder)
    mailMessages.value = mailMessages.value.filter(m => m.id !== messageId)
    delete detailCache.value[messageId]
    showToast('已移动到指定文件夹', 'success')
  }

  function getSignatureForSender(accountId: string, fromEmail?: string | null): string {
    const acc = accounts.value.find(a => a.id === accountId)
    if (!acc) return ''
    if (fromEmail) {
      const matched = (acc.identities || []).find(id => id.email.toLowerCase() === fromEmail.toLowerCase())
      if (matched?.signature?.trim()) return matched.signature.trim()
    }
    return (acc.signature || '').trim()
  }

  function allOwnAddresses(): string[] {
    const list: string[] = []
    for (const acc of accounts.value) {
      if (acc.email) list.push(acc.email)
      for (const id of acc.identities || []) {
        if (id.email) list.push(id.email)
      }
    }
    return list
  }

  async function permanentlyDeleteMail(messageId: string) {
    await auth.api.permanentlyDeleteMessage(messageId)
    mailMessages.value = mailMessages.value.filter(m => m.id !== messageId)
    delete detailCache.value[messageId]
    showToast('已从垃圾箱永久删除', 'success')
  }

  // Idempotent non-resending SMTP submission
  async function sendMailSafe(
    input: Omit<SendInput, 'requestId'> & { requestId?: string },
    files: File[] = [],
    conversationId?: string | null
  ): Promise<SendResult> {
    const requestId = input.requestId || generateUuid()
    const payload: SendInput = { ...input, requestId }

    const record: PendingSendRecord = {
      requestId,
      accountId: payload.accountId,
      from: payload.from,
      to: payload.to,
      subject: payload.subject,
      bodyText: payload.bodyText,
      createdAt: Date.now(),
      conversationId: conversationId ?? null,
      status: 'PENDING'
    }
    pendingSends.value = [record, ...pendingSends.value.filter(p => p.requestId !== requestId)]
    persistPendingSends()

    try {
      const result = await auth.api.sendMail(payload, files)
      if (result.status === 'SENT') {
        pendingSends.value = pendingSends.value.filter(p => p.requestId !== requestId)
        persistPendingSends()
        await refreshConversations()
        if (payload.draftId) {
          await refreshDrafts().catch(() => {})
        }
        return result
      }
      // Update pending record with non-SENT status (do NOT drop so user can check)
      pendingSends.value = pendingSends.value.map(p =>
        p.requestId === requestId ? { ...p, status: result.status } : p
      )
      persistPendingSends()
      return result
    } catch (err) {
      const isDefiniteClientReject =
        err instanceof MailisleApiError && err.status >= 400 && err.status < 500 && err.status !== 408 && err.status !== 429
      if (isDefiniteClientReject) {
        pendingSends.value = pendingSends.value.filter(p => p.requestId !== requestId)
        persistPendingSends()
      } else {
        // Network/timeout/5xx: SMTP delivery is non-idempotent — KEEP original requestId for status inquiry!
        pendingSends.value = pendingSends.value.map(p =>
          p.requestId === requestId
            ? { ...p, status: 'UNKNOWN', lastError: err instanceof Error ? err.message : '网络中断，状态待确认' }
            : p
        )
        persistPendingSends()
      }
      throw err
    }
  }

  async function queryPendingSend(requestId: string): Promise<SendResult | null> {
    try {
      const result = await auth.api.getSendStatus(requestId)
      if (result.status === 'SENT') {
        pendingSends.value = pendingSends.value.filter(p => p.requestId !== requestId)
        persistPendingSends()
        await refreshConversations()
        showToast('已确认原请求发送成功', 'success')
      } else if (result.status === 'FAILED') {
        pendingSends.value = pendingSends.value.map(p =>
          p.requestId === requestId ? { ...p, status: 'FAILED', lastError: '服务端确认该请求未发出，可安全重新撰写' } : p
        )
        persistPendingSends()
        showToast('服务端确认原请求发送失败', 'info')
      } else {
        pendingSends.value = pendingSends.value.map(p =>
          p.requestId === requestId ? { ...p, status: result.status } : p
        )
        persistPendingSends()
        showToast(`当前状态：${result.status}`, 'info')
      }
      return result
    } catch (err) {
      if (err instanceof MailisleApiError && err.status === 404) {
        pendingSends.value = pendingSends.value.filter(p => p.requestId !== requestId)
        persistPendingSends()
        showToast('服务端未记录该请求（未送达服务端）', 'info')
        return null
      }
      showToast(err instanceof Error ? err.message : '查询状态失败', 'error')
      return null
    }
  }

  function dismissPendingSend(requestId: string) {
    pendingSends.value = pendingSends.value.filter(p => p.requestId !== requestId)
    persistPendingSends()
  }

  // Synced drafts
  async function refreshDrafts(slot?: string) {
    loadingDrafts.value = true
    try {
      const res = await auth.api.listDrafts(slot)
      drafts.value = res.drafts || []
    } catch {
      // ignore transient error
    } finally {
      loadingDrafts.value = false
    }
  }

  async function saveSyncedDraft(id: string, write: DraftWrite, files: File[] = []): Promise<DraftView> {
    const view = await auth.api.saveDraft(id, write, files)
    await refreshDrafts()
    return view
  }

  async function deleteSyncedDraft(id: string, revision: string) {
    await auth.api.deleteDraft(id, revision)
    drafts.value = drafts.value.filter(d => d.id !== id)
    showToast('草稿已删除', 'success')
  }

  // Remote history search
  async function searchRemoteHistory(params: {
    keyword: string
    accountId?: string | null
    attachmentName?: boolean
    append?: boolean
  }) {
    const keyword = params.keyword.trim()
    if (!keyword) {
      historyResults.value = []
      historyWarnings.value = []
      historyMore.value = false
      historyCursors.value = {}
      return
    }
    const targetAccounts = params.accountId
      ? accounts.value.filter(a => a.id === params.accountId)
      : accounts.value
    if (targetAccounts.length === 0) return

    historySearching.value = true
    if (!params.append) {
      historyResults.value = []
      historyWarnings.value = []
      historyCursors.value = {}
    }

    try {
      let anyMore = false
      const collected = params.append ? [...historyResults.value] : []
      const seenIds = new Set(collected.map(m => m.id))
      const warnings = params.append ? [...historyWarnings.value] : []

      for (const acc of targetAccounts) {
        const cursor = params.append ? historyCursors.value[acc.id] || {} : {}
        if (params.append && Object.keys(cursor).length === 0) continue
        const res = await auth.api.searchHistory({
          accountId: acc.id,
          keyword,
          attachmentName: Boolean(params.attachmentName),
          cursor
        })
        for (const msg of res.messages || []) {
          if (!seenIds.has(msg.id)) {
            seenIds.add(msg.id)
            collected.push(msg)
          }
        }
        if (res.warnings?.length) warnings.push(...res.warnings)
        if (res.more) {
          anyMore = true
          historyCursors.value = { ...historyCursors.value, [acc.id]: res.cursor || {} }
        } else {
          const next = { ...historyCursors.value }
          delete next[acc.id]
          historyCursors.value = next
        }
      }
      collected.sort((a, b) => b.summary.receivedAt - a.summary.receivedAt)
      historyResults.value = collected
      historyWarnings.value = warnings
      historyMore.value = anyMore
    } catch (err) {
      showToast(err instanceof Error ? err.message : '搜索历史邮件失败', 'error')
    } finally {
      historySearching.value = false
    }
  }

  function clearUndoTimer() {
    if (undoCountdownTimer) {
      clearInterval(undoCountdownTimer)
      undoCountdownTimer = null
    }
  }

  async function flushQueuedSendNow(): Promise<SendResult | null> {
    const item = queuedSend.value
    if (!item) return null
    clearUndoTimer()
    queuedSend.value = null
    try {
      const res = await sendMailSafe(item.input, item.files, item.conversationId)
      if (res.status === 'SENT') {
        showToast('邮件已提交发送', 'success')
      } else {
        showToast(`发送状态：${res.status}，请勿重复发送，可稍后查询状态`, 'info')
      }
      item.onSent?.(res)
      return res
    } catch (err) {
      showToast(err instanceof Error ? err.message : '发送失败', 'error')
      return null
    }
  }

  function queueSendWithUndo(
    input: SendInput,
    files: File[] = [],
    options: {
      conversationId?: string | null
      delaySeconds?: number
      onUndo?: () => void
      onSent?: (result: SendResult) => void
    } = {}
  ) {
    // If another send is already queued, dispatch it first so nothing is lost
    if (queuedSend.value) {
      void flushQueuedSendNow()
    }
    const seconds = Math.max(1, options.delaySeconds ?? 5)
    queuedSend.value = {
      id: input.requestId,
      input,
      files: [...files],
      conversationId: options.conversationId,
      secondsLeft: seconds,
      toLabel: input.to.slice(0, 2).join(', ') + (input.to.length > 2 ? ` 等 ${input.to.length} 人` : ''),
      onUndo: options.onUndo,
      onSent: options.onSent
    }
    clearUndoTimer()
    undoCountdownTimer = setInterval(() => {
      if (!queuedSend.value) {
        clearUndoTimer()
        return
      }
      if (queuedSend.value.secondsLeft <= 1) {
        void flushQueuedSendNow()
      } else {
        queuedSend.value = {
          ...queuedSend.value,
          secondsLeft: queuedSend.value.secondsLeft - 1
        }
      }
    }, 1000)
  }

  function cancelQueuedSend() {
    const item = queuedSend.value
    if (!item) return
    clearUndoTimer()
    queuedSend.value = null
    showToast('已撤销发送，内容已恢复', 'info')
    item.onUndo?.()
  }

  async function searchContacts(query = '', limit = 12): Promise<ContactSuggestion[]> {
    try {
      const list = await auth.api.listContacts(query, limit)
      if (!query.trim()) contacts.value = list
      return list
    } catch {
      const q = query.trim().toLowerCase()
      return conversations.value
        .map(c => ({
          email: c.participants?.[0]?.email || '',
          name: c.participants?.[0]?.name || c.title || '',
          lastAt: c.lastAt,
          messageCount: c.messageCount,
          category: c.category || 'PEOPLE'
        }))
        .filter(item => item.email && (!q || item.email.toLowerCase().includes(q) || item.name.toLowerCase().includes(q)))
        .slice(0, limit)
    }
  }

  async function batchMail(ids: string[], action: BatchMailAction, folder?: string | null): Promise<BatchMailResult> {
    const result = await auth.api.batchMailAction({ ids, action, folder: folder ?? null })
    const okSet = new Set(result.succeeded || [])
    if (okSet.size > 0) {
      if (action === 'MARK_READ' || action === 'MARK_UNREAD') {
        const unread = action === 'MARK_UNREAD'
        mailMessages.value = mailMessages.value.map(m => (okSet.has(m.id) ? { ...m, unread } : m))
      } else {
        mailMessages.value = mailMessages.value.filter(m => !okSet.has(m.id))
        for (const id of okSet) delete detailCache.value[id]
      }
    }
    const actionLabel: Record<BatchMailAction, string> = {
      MARK_READ: '标为已读',
      MARK_UNREAD: '标为未读',
      ARCHIVE: '归档',
      SPAM: '标记垃圾邮件',
      TRASH: '移入垃圾箱',
      MOVE: `移动到 ${folder || '目标文件夹'}`
    }
    if (result.failed.length > 0) {
      showToast(
        `${actionLabel[action]}：成功 ${result.succeeded.length} 封，失败 ${result.failed.length} 封（${result.failed[0].message}）`,
        result.succeeded.length > 0 ? 'info' : 'error'
      )
    } else if (result.succeeded.length > 0) {
      showToast(`已将 ${result.succeeded.length} 封邮件${actionLabel[action]}`, 'success')
    }
    return result
  }

  async function refreshScheduledSends() {
    scheduledSends.value = await auth.api.listScheduledSends()
  }

  async function scheduleSendMail(input: SendInput, sendAt: number, files: File[] = []): Promise<ScheduledSendView> {
    const created = await auth.api.scheduleSend(input, sendAt, files)
    await refreshScheduledSends().catch(() => {})
    showToast(`已设定定时发送（${new Date(sendAt).toLocaleString('zh-CN')}）`, 'success')
    return created
  }

  async function cancelScheduledSend(id: string) {
    await auth.api.cancelScheduledSend(id)
    scheduledSends.value = scheduledSends.value.filter(s => s.id !== id)
    showToast('已取消定时发送', 'info')
  }

  async function snoozeConversation(conversationId: string, until: number | null) {
    await auth.api.snoozeConversation(conversationId, until)
    conversations.value = conversations.value.map(c =>
      c.id === conversationId ? { ...c, snoozedUntil: until } : c
    )
    showToast(until ? '已设为稍后处理' : '已取消稍后处理', 'success')
  }

  async function muteConversation(conversationId: string, muted: boolean) {
    await auth.api.muteConversation(conversationId, muted)
    conversations.value = conversations.value.map(c =>
      c.id === conversationId ? { ...c, muted } : c
    )
    showToast(muted ? '已静音该联系人' : '已取消静音', 'info')
  }

  async function createAccountFolder(accountId: string, name: string): Promise<FolderView> {
    const folder = await auth.api.createFolder(accountId, name)
    const current = foldersByAccount.value[accountId] || []
    foldersByAccount.value = { ...foldersByAccount.value, [accountId]: [...current, folder] }
    showToast(`已新建文件夹「${folder.name}」`, 'success')
    return folder
  }

  async function deleteAccountFolder(accountId: string, path: string) {
    await auth.api.deleteFolder(accountId, path)
    const current = foldersByAccount.value[accountId] || []
    foldersByAccount.value = {
      ...foldersByAccount.value,
      [accountId]: current.filter(f => f.path !== path)
    }
    showToast('已删除文件夹', 'info')
  }

  async function searchLocalMessages(params: {
    q: string
    accountId?: string | null
    hasAttachment?: boolean
    unreadOnly?: boolean
  }): Promise<MessageSummary[]> {
    return await auth.api.searchLocalMessages(params)
  }

  async function unsubscribeMessage(messageId: string): Promise<UnsubscribeResult> {
    const res = await auth.api.unsubscribeMessage(messageId)
    showToast(res.message, res.performed ? 'success' : 'info')
    return res
  }

  async function sendCalendarRsvp(
    messageId: string,
    status: 'ACCEPTED' | 'TENTATIVE' | 'DECLINED',
    comment?: string
  ): Promise<SendResult> {
    const res = await auth.api.sendCalendarRsvp(messageId, status, generateUuid(), comment)
    const label = status === 'ACCEPTED' ? '已接受' : status === 'TENTATIVE' ? '已回复待定' : '已谢绝'
    showToast(`${label}，已向组织者发送标准日历回执 (.ics)`, 'success')
    return res
  }

  async function refreshLabels() {
    const [list, map] = await Promise.all([
      auth.api.listLabels(),
      auth.api.getLabelAssignments()
    ])
    labels.value = list
    labelAssignments.value = map
  }

  async function createLabel(input: MailLabelInput) {
    const created = await auth.api.createLabel(input)
    labels.value = [...labels.value, created]
    showToast(`已创建标签「${created.name}」`, 'success')
    return created
  }

  async function deleteLabel(id: string) {
    await auth.api.deleteLabel(id)
    labels.value = labels.value.filter(l => l.id !== id)
    const nextMap: Record<string, string[]> = {}
    for (const [k, ids] of Object.entries(labelAssignments.value)) {
      const filtered = ids.filter(x => x !== id)
      if (filtered.length > 0) nextMap[k] = filtered
    }
    labelAssignments.value = nextMap
    showToast('已删除标签', 'info')
  }

  async function setMessageLabels(messageId: string, labelIds: string[]) {
    await auth.api.setMessageLabels(messageId, labelIds)
    labelAssignments.value = { ...labelAssignments.value, [messageId]: [...labelIds] }
  }

  async function getMessagesForLabel(labelId: string): Promise<MessageSummary[]> {
    return await auth.api.getMessagesForLabel(labelId)
  }

  async function getContactHistory(email: string, subject?: string, limit = 50) {
    return await auth.api.getContactHistory(email, subject, limit)
  }

  async function openHistoryEntry(conversationId: string, id: string, summaryId: string): Promise<MessageDetail> {
    if (!summaryId.startsWith('local:')) {
      try {
        const d = await auth.api.getMessageDetail(summaryId)
        detailCache.value[summaryId] = d
        return d
      } catch {
        // fall back to conversation cache detail (e.g. sent / local messages)
      }
    }
    const d = await auth.api.getConversationDetail(conversationId, id, false)
    detailCache.value[id] = d
    return d
  }

  async function refreshRules() {
    rules.value = await auth.api.listRules()
  }

  async function createRule(input: MailRuleInput) {
    const created = await auth.api.createRule(input)
    rules.value = [...rules.value, created]
    showToast(`已添加规则「${created.name}」`, 'success')
    return created
  }

  async function toggleRule(rule: MailRuleView) {
    const updated = await auth.api.updateRule(rule.id, { ...rule, enabled: !rule.enabled })
    rules.value = rules.value.map(r => (r.id === rule.id ? updated : r))
  }

  async function deleteRule(id: string) {
    await auth.api.deleteRule(id)
    rules.value = rules.value.filter(r => r.id !== id)
    showToast('已删除规则', 'info')
  }

  async function runRulesNow(): Promise<RuleRunResult> {
    const res = await auth.api.runRules(false)
    await Promise.all([refreshLabels().catch(() => {}), refreshConversations().catch(() => {})])
    showToast(`规则执行完成：匹配 ${res.matched} 封，执行 ${res.applied} 项动作`, 'success')
    return res
  }

  async function refreshTemplates() {
    templates.value = await auth.api.listTemplates()
  }

  async function createTemplate(input: MailTemplateInput) {
    const created = await auth.api.createTemplate(input)
    templates.value = [created, ...templates.value]
    showToast(`已保存模板「${created.name}」`, 'success')
    return created
  }

  async function deleteTemplate(id: string) {
    await auth.api.deleteTemplate(id)
    templates.value = templates.value.filter(t => t.id !== id)
    showToast('已删除模板', 'info')
  }

  // Accounts management + real round-trip self-test
  async function saveAccount(input: AccountInput, existingId?: string): Promise<AccountView> {
    const saved = existingId
      ? await auth.api.updateAccount(existingId, input)
      : await auth.api.createAccount(input)
    await refreshAccounts()
    triggerBackgroundSync()
    return saved
  }

  async function removeAccount(id: string) {
    await auth.api.deleteAccount(id)
    await refreshAccounts()
    await refreshConversations()
    showToast('已移除邮箱连接', 'success')
  }

  async function verifyRoundTrip(account: AccountView): Promise<{ verified: boolean; message: string }> {
    const token = `MAILISLE-VERIFY-${generateUuid().slice(0, 8).toUpperCase()}`
    const requestId = generateUuid()
    const sendResult = await auth.api.sendMail({
      requestId,
      accountId: account.id,
      from: account.email,
      to: [account.email],
      subject: `信屿真实收发验证 ${token}`,
      bodyText: `这是一封由信屿 MailIsle Web 发起的真实收发验证邮件。\n\n验证标识：${token}\n时间：${new Date().toISOString()}`
    })
    if (sendResult.status !== 'SENT') {
      return { verified: false, message: `SMTP 未确认发送（状态：${sendResult.status}）` }
    }
    // Poll INBOX up to ~20s for the unique token
    for (let attempt = 0; attempt < 6; attempt += 1) {
      await new Promise(resolve => setTimeout(resolve, 3000))
      const inbox = await auth.api.listMessages({ accountId: account.id, folder: 'INBOX', limit: 15 })
      const candidate = inbox.messages.find(m => m.subject.includes(token))
      if (candidate) {
        const detail = await auth.api.getMessageDetail(candidate.id)
        if ((detail.bodyText || '').includes(token) || (detail.bodyHtml || '').includes(token)) {
          return { verified: true, message: `收发验证成功（已通过收件箱核验唯一标识 ${token}）` }
        }
      }
    }
    return {
      verified: false,
      message: `SMTP 已接受发信，但 18 秒内尚未在 INBOX 检测到标识 ${token}（可能仍在投递或被归类）`
    }
  }

  return {
    accounts,
    providers,
    oauthProviders,
    conversations,
    selectedConversationId,
    selectedConversation,
    totalUnreadCount,
    timelineByConversation,
    timelineCursorByConversation,
    timelineReplyToByConversation,
    loadingTimeline,
    loadingEarlier,
    detailCache,
    syncing,
    syncFailures,
    syncWarnings,
    liveMode,
    fastPolling,
    selectedMailAccountId,
    selectedFolder,
    foldersByAccount,
    mailMessages,
    mailFailures,
    loadingMail,
    drafts,
    loadingDrafts,
    scheduledSends,
    labels,
    labelAssignments,
    pinnedMessageIds,
    snoozedMessages,
    rules,
    templates,
    pendingSends,
    contacts,
    queuedSend,
    historyResults,
    historyWarnings,
    historySearching,
    historyMore,
    toast,
    showToast,
    bootstrap,
    resetAll,
    refreshAccounts,
    refreshConversations,
    triggerBackgroundSync,
    startChangeLoop,
    stopChangeLoop,
    openConversation,
    loadEarlierMessages,
    fetchConversationDetail,
    markConversationRead,
    markAllRead,
    toggleStarred,
    trashConversationMessage,
    archiveConversationMessage,
    spamConversationMessage,
    moveConversationMessage,
    loadFolders,
    loadMailList,
    setMailSeen,
    setMailStarred,
    refreshMessageTriageState,
    setMailPinned,
    setMailSnoozed,
    trashMail,
    archiveMail,
    spamMail,
    moveMail,
    getSignatureForSender,
    allOwnAddresses,
    permanentlyDeleteMail,
    sendMailSafe,
    queueSendWithUndo,
    cancelQueuedSend,
    flushQueuedSendNow,
    searchContacts,
    batchMail,
    refreshScheduledSends,
    scheduleSendMail,
    cancelScheduledSend,
    snoozeConversation,
    muteConversation,
    createAccountFolder,
    deleteAccountFolder,
    searchLocalMessages,
    unsubscribeMessage,
    sendCalendarRsvp,
    refreshLabels,
    createLabel,
    deleteLabel,
    setMessageLabels,
    getMessagesForLabel,
    getContactHistory,
    openHistoryEntry,
    refreshRules,
    createRule,
    toggleRule,
    deleteRule,
    runRulesNow,
    refreshTemplates,
    createTemplate,
    deleteTemplate,
    queryPendingSend,
    dismissPendingSend,
    refreshDrafts,
    saveSyncedDraft,
    deleteSyncedDraft,
    searchRemoteHistory,
    saveAccount,
    removeAccount,
    verifyRoundTrip
  }
})
