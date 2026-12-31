<script setup lang="ts">
import type { RestoredComposeData } from '~/components/app/ComposeModal.vue'
import { useUiPrefs } from '~/composables/useUiPrefs'
import { useAuthStore } from '~/stores/auth'
import { useMailStore } from '~/stores/mail'
import type { CachedMail, DraftSummary, MessageDetail, MessageSummary } from '~/types/mailisle'
import { conversationUnreadForAccount } from '~/utils/changes'
import { extractAvatarChar, formatMailTime, isArchivedMail } from '~/utils/format'

definePageMeta({
  layout: false
})

const { t, isZh, toggleLocale } = useI18n()

useSeoMeta({
  title: () => t('Web Client', 'Web 客户端'),
  robots: 'noindex, nofollow'
})

const auth = useAuthStore()
const mail = useMailStore()
const ui = useUiPrefs()
const route = useRoute()
const router = useRouter()

async function exitDemoToSignUp() {
  await auth.logout()
  await router.replace({ path: '/app', query: { signup: '1' } })
}

const workspaceMode = ref<'chat' | 'mail'>('mail')
const mailWorkspaceRef = ref<{ openQuickView: (q: string) => void; focusSearch: () => void; resetSearch: () => void } | null>(null)
const isDesktopViewport = ref(false)
const useInlineSplitReader = computed(() =>
  workspaceMode.value === 'mail' && ui.splitPane.value && isDesktopViewport.value
)

const SPLIT_WIDTH_KEY = 'mailisle_split_list_width'
const DEFAULT_SPLIT_WIDTH = 440
const splitListWidth = ref(DEFAULT_SPLIT_WIDTH)
const resizingSplit = ref(false)

function clampSplitWidth(px: number): number {
  const maxWidth = import.meta.client ? Math.min(680, Math.floor(window.innerWidth * 0.52)) : 640
  return Math.max(320, Math.min(maxWidth, Math.round(px)))
}

function startSplitResize(e: MouseEvent) {
  if (!import.meta.client) return
  e.preventDefault()
  resizingSplit.value = true
  const startX = e.clientX
  const startW = splitListWidth.value
  const onMove = (ev: MouseEvent) => {
    splitListWidth.value = clampSplitWidth(startW + (ev.clientX - startX))
  }
  const onUp = () => {
    resizingSplit.value = false
    window.removeEventListener('mousemove', onMove)
    window.removeEventListener('mouseup', onUp)
    try {
      localStorage.setItem(SPLIT_WIDTH_KEY, String(splitListWidth.value))
    } catch {}
  }
  window.addEventListener('mousemove', onMove)
  window.addEventListener('mouseup', onUp)
}

function resetSplitWidth() {
  splitListWidth.value = DEFAULT_SPLIT_WIDTH
  try {
    localStorage.setItem(SPLIT_WIDTH_KEY, String(DEFAULT_SPLIT_WIDTH))
  } catch {}
}

function updateViewportMode() {
  if (!import.meta.client) return
  isDesktopViewport.value = window.innerWidth >= 1024
  splitListWidth.value = clampSplitWidth(splitListWidth.value)
}

const accountFilter = ref<string>('')
const triageFilter = ref<'ALL' | 'PEOPLE' | 'NOTIFICATIONS' | 'SNOOZED' | 'MUTED' | 'ARCHIVED'>('ALL')
const unreadOnly = ref(false)
const searchText = ref('')
const searchInputRef = ref<HTMLInputElement | null>(null)
const showHistorySearch = ref(false)
const historyAttachmentOnly = ref(false)
const showShortcutsHelp = ref(false)
const showCommandPalette = ref(false)
const showToolsMenu = ref(false)
const showAccountMenu = ref(false)

function closeTopMenus() {
  showToolsMenu.value = false
  showAccountMenu.value = false
}

// Modals
const showAccountsModal = ref(false)
const showSecurityModal = ref(false)
const showDraftsModal = ref(false)
const showScheduledModal = ref(false)
const showProductivityModal = ref(false)
const hubModalTab = ref<'attachments' | 'subscriptions' | null>(null)

async function openMessageByIdFromHub(id: string) {
  const existing = mail.messages.find((m) => m.id === id)
  if (existing) {
    await openMailSummary(existing)
    return
  }
  const detail = await auth.api.getMessageDetail(id)
  if (detail?.summary) {
    await openMailSummary(detail.summary)
  }
}
const showComposeModal = ref(false)
const composeMode = ref<'new' | 'reply' | 'replyAll' | 'forward' | 'draft'>('new')
const composeReplyDetail = ref<MessageDetail | null>(null)
const composeInitialDraft = ref<DraftSummary | null>(null)
const composeRestored = ref<RestoredComposeData | null>(null)

// Reader modal
const readerOpen = ref(false)
const readerLoading = ref(false)
const readerError = ref<string | null>(null)
const readerDetail = ref<MessageDetail | null>(null)
const readerContext = ref<{ kind: 'conversation'; conversationId: string; messageId: string } | { kind: 'mail'; messageId: string } | null>(null)

const triageCounts = computed(() => {
  let peopleUnread = 0
  let notificationsUnread = 0
  const now = Date.now()
  for (const conv of mail.conversations) {
    if (conv.archived || conv.muted || (conv.snoozedUntil && conv.snoozedUntil > now)) continue
    if (accountFilter.value && !(conv.accountIds || [conv.accountId]).includes(accountFilter.value)) {
      continue
    }
    const count = conversationUnreadForAccount(conv, accountFilter.value || null)
    if ((conv.category || 'PEOPLE') === 'NOTIFICATIONS') {
      notificationsUnread += count
    } else {
      peopleUnread += count
    }
  }
  return { peopleUnread, notificationsUnread }
})

const filteredConversations = computed(() => {
  const q = searchText.value.trim().toLowerCase()
  const now = Date.now()
  return mail.conversations.filter((conv) => {
    if (accountFilter.value && !(conv.accountIds || [conv.accountId]).includes(accountFilter.value)) {
      return false
    }
    const isSnoozed = Boolean(conv.snoozedUntil && conv.snoozedUntil > now)
    const isMuted = Boolean(conv.muted)
    if (triageFilter.value === 'ARCHIVED') {
      if (!conv.archived) return false
    } else if (conv.archived) {
      return false
    } else if (triageFilter.value === 'SNOOZED') {
      if (!isSnoozed) return false
    } else if (triageFilter.value === 'MUTED') {
      if (!isMuted) return false
    } else {
      if (isSnoozed || isMuted) return false
      if (triageFilter.value !== 'ALL' && (conv.category || 'PEOPLE') !== triageFilter.value) {
        return false
      }
    }
    if (unreadOnly.value && conversationUnreadForAccount(conv, accountFilter.value || null) <= 0) {
      return false
    }
    if (!q) return true
    const haystack = [
      conv.title,
      conv.lastSubject,
      conv.accountEmail,
      ...(conv.participants || []).map(p => `${p.name} ${p.email}`)
    ]
      .join(' ')
      .toLowerCase()
    return haystack.includes(q)
  })
})

function isTypingTarget(target: EventTarget | null): boolean {
  if (!(target instanceof HTMLElement)) return false
  const tag = target.tagName
  return tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || target.isContentEditable
}

function handleGlobalKeydown(e: KeyboardEvent) {
  if (!auth.isAuthenticated) return
  if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
    e.preventDefault()
    showCommandPalette.value = !showCommandPalette.value
    return
  }
  if (e.key === 'Escape') {
    if (showToolsMenu.value || showAccountMenu.value) {
      closeTopMenus()
    } else if (showCommandPalette.value) {
      showCommandPalette.value = false
    } else if (showShortcutsHelp.value) {
      showShortcutsHelp.value = false
    } else if (readerOpen.value && !useInlineSplitReader.value) {
      readerOpen.value = false
    } else if (showComposeModal.value) {
      showComposeModal.value = false
    } else if (showDraftsModal.value) {
      showDraftsModal.value = false
    } else if (showAccountsModal.value) {
      showAccountsModal.value = false
    } else if (showSecurityModal.value) {
      showSecurityModal.value = false
    }
    return
  }
  if (showCommandPalette.value) return
  if (e.isComposing || e.metaKey || e.ctrlKey || e.altKey || isTypingTarget(e.target)) return
  if ((window.getSelection()?.toString() || '').trim().length > 0) return

  if (e.key === '?') {
    e.preventDefault()
    showShortcutsHelp.value = !showShortcutsHelp.value
    return
  }
  if ((readerOpen.value || useInlineSplitReader.value) && readerDetail.value) {
    if (e.key === 'r') {
      e.preventDefault()
      openReplyCompose(readerDetail.value)
      return
    } else if (e.key === 'a') {
      e.preventDefault()
      openReplyAllCompose(readerDetail.value)
      return
    } else if (e.key === 'f') {
      e.preventDefault()
      openForwardCompose(readerDetail.value)
      return
    } else if (e.key === 'e' && !readerDetail.value.summary.inTrash && !isArchivedMail(readerDetail.value.summary)) {
      e.preventDefault()
      handleReaderArchive(readerDetail.value)
      return
    }
    if (!useInlineSplitReader.value) return
  }
  if (showComposeModal.value || showAccountsModal.value || showSecurityModal.value || showDraftsModal.value) return

  if (e.key === 'c') {
    e.preventDefault()
    openNewCompose()
  } else if (e.key === '/') {
    e.preventDefault()
    searchInputRef.value?.focus()
  } else if ((e.key === 'j' || e.key === 'k') && workspaceMode.value === 'chat') {
    const list = filteredConversations.value
    if (list.length === 0) return
    e.preventDefault()
    const idx = list.findIndex(c => c.id === mail.selectedConversationId)
    const nextIdx = e.key === 'j' ? Math.min(list.length - 1, idx + 1) : Math.max(0, idx <= 0 ? 0 : idx - 1)
    mail.openConversation(list[nextIdx].id)
  }
}

onMounted(async () => {
  try {
    const savedW = Number(localStorage.getItem(SPLIT_WIDTH_KEY))
    if (Number.isFinite(savedW) && savedW >= 320 && savedW <= 680) {
      splitListWidth.value = savedW
    }
  } catch {}
  updateViewportMode()
  window.addEventListener('resize', updateViewportMode)
  window.addEventListener('keydown', handleGlobalKeydown)
  window.addEventListener('click', closeTopMenus)
  const alreadyAuthenticated = auth.isAuthenticated
  await auth.hydrate()
  if (!auth.isAuthenticated && route.query.demo === '1' && auth.demoEnabled) {
    try {
      await auth.enterDemo()
    } catch {
      // Fall back cleanly to the normal sign-in screen
    }
  }
  if (alreadyAuthenticated && auth.isAuthenticated) {
    await mail.bootstrap()
  }
})

watch(
  () => auth.isAuthenticated,
  async (loggedIn) => {
    if (loggedIn) {
      await mail.bootstrap()
    } else {
      readerRequest++
      readerDetail.value = null
      readerContext.value = null
      readerOpen.value = false
      mail.resetAll()
    }
  }
)

watch(
  () => mail.mailMessages,
  (nextList, prevList) => {
    if (!useInlineSplitReader.value || readerContext.value?.kind !== 'mail' || !readerDetail.value) return
    const openId = readerDetail.value.summary.id
    if (nextList.some(m => m.id === openId)) return
    const prevIdx = (prevList || []).findIndex(m => m.id === openId)
    if (prevIdx < 0) return
    const replacement = nextList[prevIdx] || nextList[prevIdx - 1] || null
    finishMailRemoval(replacement)
  }
)

onBeforeUnmount(() => {
  window.removeEventListener('resize', updateViewportMode)
  window.removeEventListener('keydown', handleGlobalKeydown)
  window.removeEventListener('click', closeTopMenus)
  mail.stopChangeLoop()
})

async function handleLogout() {
  mail.stopChangeLoop()
  await auth.logout()
  mail.resetAll()
}

function openNewCompose() {
  composeMode.value = 'new'
  composeReplyDetail.value = null
  composeInitialDraft.value = null
  composeRestored.value = null
  showComposeModal.value = true
}

function openReplyCompose(detail: MessageDetail) {
  readerOpen.value = false
  composeMode.value = 'reply'
  composeReplyDetail.value = detail
  composeInitialDraft.value = null
  composeRestored.value = null
  showComposeModal.value = true
}

function openReplyAllCompose(detail: MessageDetail) {
  readerOpen.value = false
  composeMode.value = 'replyAll'
  composeReplyDetail.value = detail
  composeInitialDraft.value = null
  composeRestored.value = null
  showComposeModal.value = true
}

function openForwardCompose(detail: MessageDetail) {
  readerOpen.value = false
  composeMode.value = 'forward'
  composeReplyDetail.value = detail
  composeInitialDraft.value = null
  composeRestored.value = null
  showComposeModal.value = true
}

function openDraftInCompose(draft: DraftSummary) {
  showDraftsModal.value = false
  composeMode.value = 'draft'
  composeReplyDetail.value = null
  composeInitialDraft.value = draft
  composeRestored.value = null
  showComposeModal.value = true
}

function handleComposeUndoRestore(data: RestoredComposeData) {
  composeMode.value = 'new'
  composeReplyDetail.value = null
  composeInitialDraft.value = null
  composeRestored.value = data
  showComposeModal.value = true
}

function handleCalendarRsvp(detail: MessageDetail, status: 'ACCEPTED' | 'TENTATIVE' | 'DECLINED') {
  const statusText = status === 'ACCEPTED' ? t('Accepted', '接受') : status === 'TENTATIVE' ? t('Tentative', '待定') : t('Declined', '拒绝')
  const invite = detail.calendarInvite
  const replyTo = detail.summary.replyTo?.[0]?.email || detail.summary.from.email
  readerOpen.value = false
  composeMode.value = 'new'
  composeReplyDetail.value = null
  composeInitialDraft.value = null
  composeRestored.value = {
    accountId: detail.summary.accountId || mail.accounts[0]?.id || '',
    fromEmail: detail.summary.accountEmail || mail.accounts[0]?.email || '',
    toText: replyTo,
    ccText: '',
    bccText: '',
    subject: `${statusText}: ${invite?.summary || detail.summary.subject}`,
    bodyText: t(
      `Hello, I have responded "${statusText}" to the meeting invitation "${invite?.summary || detail.summary.subject}"${invite?.start ? ` (Time: ${invite.start})` : ''}.`,
      `您好，我已${statusText}会议邀请「${invite?.summary || detail.summary.subject}」${invite?.start ? `（时间：${invite.start}）` : ''}。`
    ),
    inReplyTo: detail.messageId || detail.summary.messageId || null
  }
  showComposeModal.value = true
}

let readerRequest = 0
const deleting = ref(false)
const canDelete = computed(() => {
  const detail = readerDetail.value
  const id = mail.selectedMailAccountId
  return !!(id && detail?.summary.inTrash && detail.summary.accountId === id &&
    readerContext.value?.kind === 'mail' && readerContext.value.messageId === detail.summary.id &&
    mail.foldersByAccount[id]?.some(f => f.path === mail.selectedFolder && f.inTrash))
})

async function openConversationEntry(entry: CachedMail) {
  const request = ++readerRequest
  readerOpen.value = true
  readerLoading.value = true
  readerError.value = null
  readerDetail.value = mail.detailCache[entry.id] || entry.detail || null
  readerContext.value = { kind: 'conversation', conversationId: entry.conversationId, messageId: entry.id }
  try {
    const detail = await mail.fetchConversationDetail(entry.conversationId, entry.id, true)
    if (request === readerRequest) readerDetail.value = detail
  } catch (err) {
    if (request === readerRequest) readerError.value = err instanceof Error ? err.message : t('Failed to load message body', '读取邮件正文失败')
  } finally {
    if (request === readerRequest) readerLoading.value = false
  }
}

async function openMailSummary(summary: MessageSummary) {
  const request = ++readerRequest
  readerOpen.value = true
  readerLoading.value = true
  readerError.value = null
  readerDetail.value = mail.detailCache[summary.id] || null
  readerContext.value = { kind: 'mail', messageId: summary.id }
  try {
    const detail = await auth.api.getMessageDetail(summary.id)
    if (request !== readerRequest || detail.summary.id !== summary.id) return
    mail.detailCache[summary.id] = detail
    readerDetail.value = detail
  } catch (err) {
    if (request === readerRequest) readerError.value = err instanceof Error ? err.message : t('Failed to load message body', '读取邮件正文失败')
  } finally {
    if (request === readerRequest) readerLoading.value = false
  }
}

async function handleReaderToggleStar(detail: MessageDetail) {
  if (readerContext.value?.kind === 'conversation') {
    await mail.toggleStarred(
      readerContext.value.conversationId,
      readerContext.value.messageId,
      !detail.summary.starred
    )
    if (readerDetail.value) {
      readerDetail.value = {
        ...readerDetail.value,
        summary: { ...readerDetail.value.summary, starred: !detail.summary.starred }
      }
    }
  } else {
    mail.showToast(t('Please toggle star in conversation view', '请在对话视图中切换星标收藏'), 'info')
  }
}

async function handleReaderToggleSeen(detail: MessageDetail) {
  try {
    const nextSeen = detail.summary.unread
    await mail.setMailSeen(detail.summary.id, nextSeen)
    if (readerDetail.value) {
      readerDetail.value = {
        ...readerDetail.value,
        summary: { ...readerDetail.value.summary, unread: !nextSeen }
      }
    }
    mail.showToast(nextSeen ? t('Marked as read', '已标为已读') : t('Marked as unread', '已标为未读'), 'success')
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to update read status', '更新已读状态失败'), 'error')
  }
}

function findNextMailAfterRemoval(removedId: string): MessageSummary | null {
  const idx = mail.mailMessages.findIndex(m => m.id === removedId)
  if (idx < 0) return mail.mailMessages[0] || null
  return mail.mailMessages[idx + 1] || mail.mailMessages[idx - 1] || null
}

function finishMailRemoval(next: MessageSummary | null) {
  if (useInlineSplitReader.value) {
    if (next) {
      void openMailSummary(next)
    } else {
      readerRequest++
      readerOpen.value = false
      readerDetail.value = null
      readerError.value = null
      readerContext.value = null
    }
  } else {
    readerOpen.value = false
  }
}

async function handleReaderTrash(detail: MessageDetail) {
  if (readerContext.value?.kind === 'conversation') {
    await mail.trashConversationMessage(readerContext.value.conversationId, readerContext.value.messageId)
    readerOpen.value = false
  } else {
    const next = findNextMailAfterRemoval(detail.summary.id)
    try {
      await mail.trashMail(detail.summary.id)
      finishMailRemoval(next)
    } catch (err) {
      mail.showToast(err instanceof Error ? err.message : t('Failed to move to trash', '移入垃圾箱失败'), 'error')
    }
  }
}

async function handleReaderArchive(detail: MessageDetail) {
  if (readerContext.value?.kind === 'conversation') {
    await mail.archiveConversationMessage(readerContext.value.conversationId, readerContext.value.messageId)
    readerOpen.value = false
  } else {
    const next = findNextMailAfterRemoval(detail.summary.id)
    try {
      await mail.archiveMail(detail.summary.id)
      finishMailRemoval(next)
    } catch (err) {
      mail.showToast(err instanceof Error ? err.message : t('Failed to archive', '归档失败'), 'error')
    }
  }
}

async function handleReaderSpam(detail: MessageDetail) {
  if (readerContext.value?.kind === 'conversation') {
    await mail.spamConversationMessage(readerContext.value.conversationId, readerContext.value.messageId)
    readerOpen.value = false
  } else {
    const next = findNextMailAfterRemoval(detail.summary.id)
    try {
      await mail.spamMail(detail.summary.id)
      finishMailRemoval(next)
    } catch (err) {
      mail.showToast(err instanceof Error ? err.message : t('Failed to mark as spam', '标记垃圾邮件失败'), 'error')
    }
  }
}

async function handleReaderMove(detail: MessageDetail, targetFolder: string) {
  if (readerContext.value?.kind === 'conversation') {
    await mail.moveConversationMessage(readerContext.value.conversationId, readerContext.value.messageId, targetFolder)
    readerOpen.value = false
  } else {
    const next = findNextMailAfterRemoval(detail.summary.id)
    try {
      await mail.moveMail(detail.summary.id, targetFolder)
      finishMailRemoval(next)
    } catch (err) {
      mail.showToast(err instanceof Error ? err.message : t('Failed to move message', '移动文件夹失败'), 'error')
    }
  }
}

async function handleReaderPermanentDelete(detail: MessageDetail) {
  if (deleting.value || !canDelete.value || detail.summary.id !== readerDetail.value?.summary.id) return
  deleting.value = true
  const request = readerRequest
  const next = findNextMailAfterRemoval(detail.summary.id)
  try {
    await mail.permanentlyDeleteMail(detail.summary.id)
    if (request === readerRequest) finishMailRemoval(next)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to permanently delete', '永久删除失败'), 'error')
  } finally {
    deleting.value = false
  }
}

async function runRemoteHistorySearch(append = false) {
  await mail.searchRemoteHistory({
    keyword: searchText.value,
    accountId: accountFilter.value || null,
    attachmentName: historyAttachmentOnly.value,
    append
  })
}
</script>

<template>
  <AppAuthGate v-if="!auth.isAuthenticated" />

  <div
    v-else
    class="flex h-screen flex-col overflow-hidden bg-[#f6f8f2] text-[#142e2a]"
    :class="ui.isDark.value ? 'mailisle-dark' : ''"
  >
    <!-- Read-only live demo banner -->
    <div
      v-if="auth.isDemo"
      class="flex shrink-0 flex-wrap items-center justify-between gap-2 border-b border-[#c5dccb] bg-[#eef8f1] px-4 py-1.5 text-xs text-[#145a46]"
    >
      <span>
        <strong>{{ t('Read-Only Live Demo', '只读演示模式') }}</strong>
        · {{ t('Explore sample emails, PDF preview & in-place HTML translation. Sending and account changes are disabled.', '正在免注册体验示例收件箱、PDF 预览与原位翻译（发送、删除与设置修改已锁定）。') }}
      </span>
      <button
        type="button"
        class="rounded-md bg-[#145a46] px-2.5 py-1 text-[11px] font-semibold text-white hover:bg-[#104b3b]"
        @click="exitDemoToSignUp"
      >
        {{ t('Sign Up Free →', '免费注册正式账号 →') }}
      </button>
    </div>

    <!-- App top navigation bar -->
    <header class="flex shrink-0 items-center justify-between gap-2 border-b border-[#d4ded5] bg-white px-3.5 py-2">
      <div class="flex min-w-0 items-center gap-2.5">
        <NuxtLink to="/" class="inline-flex shrink-0 items-center gap-2 text-[#142e2a] no-underline">
          <img src="/assets/mailisle.png" :alt="t('MailIsle', '信屿')" width="26" height="26" class="rounded-[24%]">
          <span class="text-sm font-bold sm:text-base">{{ t('MailIsle', '信屿') }}</span>
        </NuxtLink>

        <div class="flex shrink-0 rounded-lg border border-[#d4ded5] bg-[#f6f8f2] p-0.5 text-xs">
          <button
            type="button"
            class="rounded-md px-2.5 py-1 font-semibold transition"
            :class="workspaceMode === 'chat' ? 'bg-[#145a46] text-white' : 'text-[#52635c] hover:text-[#142e2a]'"
            @click="workspaceMode = 'chat'"
          >
            {{ t('Chats', '对话') }}
            <span v-if="mail.totalUnreadCount > 0" class="ml-1 rounded-full bg-black/15 px-1.5 text-[10px]">
              {{ mail.totalUnreadCount }}
            </span>
          </button>
          <button
            type="button"
            class="rounded-md px-2.5 py-1 font-semibold transition"
            :class="workspaceMode === 'mail' ? 'bg-[#145a46] text-white' : 'text-[#52635c] hover:text-[#142e2a]'"
            @click="workspaceMode = 'mail'"
          >
            {{ t('Mail & Folders', '邮件与文件夹') }}
          </button>
        </div>

        <span
          class="hidden shrink-0 items-center gap-1 rounded-full px-2.5 py-0.5 text-[11px] lg:inline-flex"
          :class="mail.liveMode ? 'bg-[#e8f3ea] text-[#145a46]' : 'bg-[#f0f3ee] text-[#52635c]'"
        >
          <span class="h-1.5 w-1.5 rounded-full" :class="mail.liveMode ? 'bg-[#145a46]' : 'bg-[#7d9187]'" />
          {{ mail.syncing ? t('Syncing…', '同步中…') : mail.liveMode ? t('Live', '实时收信') : mail.fastPolling ? t('Polling', '轻量轮询') : t('Online', '在线') }}
        </span>
      </div>

      <div class="flex shrink-0 items-center gap-1.5 text-xs">
        <button
          type="button"
          class="rounded-lg bg-[#145a46] px-3 py-1.5 font-semibold text-white hover:bg-[#104b3b]"
          @click="openNewCompose"
        >
          {{ t('+ Compose', '+ 写邮件') }}
        </button>
        <button
          type="button"
          class="hidden items-center gap-1.5 rounded-lg border border-[#b9cabd] bg-[#f6f8f2] px-2.5 py-1.5 font-medium text-[#142e2a] hover:bg-[#e9f1e9] md:inline-flex"
          :title="t('Open Command Palette (⌘/Ctrl+K)', '打开快捷命令面板 (⌘/Ctrl+K)')"
          @click="showCommandPalette = true"
        >
          <span>{{ t('Command', '命令') }}</span>
          <kbd class="rounded border border-[#c3d3c6] bg-white px-1 py-0.2 font-mono text-[10px] text-[#52635c]">⌘K</kbd>
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
          :disabled="mail.syncing"
          @click="mail.triggerBackgroundSync(true)"
        >
          {{ mail.syncing ? t('Syncing…', '同步中…') : t('Sync', '同步') }}
        </button>

        <!-- Consolidated Workspace Tools Menu -->
        <div class="relative">
          <button
            type="button"
            class="inline-flex items-center gap-1 rounded-lg border px-2.5 py-1.5 font-medium transition"
            :class="showToolsMenu ? 'border-[#145a46] bg-[#e8f3ea] text-[#145a46]' : 'border-[#b9cabd] bg-white text-[#142e2a] hover:bg-[#e9f1e9]'"
            @click.stop="showToolsMenu = !showToolsMenu; showAccountMenu = false"
          >
            <span>{{ t('Workspace', '工具箱') }}</span>
            <span
              v-if="mail.drafts.length + mail.scheduledSends.length > 0"
              class="rounded-full bg-[#e8f3ea] px-1.5 text-[10px] font-bold text-[#145a46]"
            >
              {{ mail.drafts.length + mail.scheduledSends.length }}
            </span>
            <span class="text-[10px] text-[#52635c]">▾</span>
          </button>
          <div
            v-if="showToolsMenu"
            class="absolute right-0 z-40 mt-1.5 w-56 rounded-xl border border-[#c3d3c6] bg-white py-1.5 text-xs text-[#142e2a] shadow-xl"
            @click.stop
          >
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-2 text-left hover:bg-[#e8f3ea]"
              @click="closeTopMenus(); showDraftsModal = true"
            >
              <span>{{ t('Synced Drafts', '同步草稿箱') }}</span>
              <span v-if="mail.drafts.length > 0" class="rounded-full bg-[#e8f3ea] px-1.5 text-[10px] font-bold text-[#145a46]">{{ mail.drafts.length }}</span>
            </button>
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-2 text-left hover:bg-[#e8f3ea]"
              @click="closeTopMenus(); showScheduledModal = true"
            >
              <span>{{ t('Scheduled Sends', '定时发送队列') }}</span>
              <span v-if="mail.scheduledSends.length > 0" class="rounded-full bg-[#e8f3ea] px-1.5 text-[10px] font-bold text-[#145a46]">{{ mail.scheduledSends.length }}</span>
            </button>
            <div class="my-1 border-t border-[#e6ede7]" />
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-2 text-left hover:bg-[#e8f3ea]"
              @click="closeTopMenus(); hubModalTab = 'attachments'"
            >
              <span>{{ t('Attachments Hub', '附件中心') }}</span>
            </button>
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-2 text-left hover:bg-[#e8f3ea]"
              @click="closeTopMenus(); hubModalTab = 'subscriptions'"
            >
              <span>{{ t('Subscriptions & Unsubscribe', '订阅与一键退订') }}</span>
            </button>
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-2 text-left hover:bg-[#e8f3ea]"
              @click="closeTopMenus(); showProductivityModal = true"
            >
              <span>{{ t('Labels, Rules & Templates', '标签 / 规则 / 模板') }}</span>
            </button>
            <div class="my-1 border-t border-[#e6ede7]" />
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-2 text-left hover:bg-[#e8f3ea]"
              @click="closeTopMenus(); showAccountsModal = true"
            >
              <span>{{ t('Mailbox Accounts', '邮箱连接与管理') }}</span>
              <span class="text-[11px] text-[#52635c]">{{ mail.accounts.length }}</span>
            </button>
          </div>
        </div>

        <button
          type="button"
          class="rounded-lg border border-[#d4ded5] bg-[#f6f8f2] px-2 py-1.5 text-[#52635c] hover:text-[#142e2a]"
          :title="t('Cycle theme (System/Light/Dark)', '切换主题（跟随系统/浅色/深色）')"
          @click="ui.cycleTheme()"
        >
          {{ ui.theme.value === 'dark' ? '🌙' : ui.theme.value === 'light' ? '☀️' : '🌓' }}
        </button>

        <!-- Consolidated Account & Preferences Menu -->
        <div class="relative">
          <button
            type="button"
            class="inline-flex items-center gap-1.5 rounded-lg border px-2.5 py-1.5 font-medium transition"
            :class="showAccountMenu ? 'border-[#145a46] bg-[#e8f3ea] text-[#145a46]' : 'border-[#d4ded5] bg-[#f6f8f2] text-[#142e2a] hover:bg-[#e9f1e9]'"
            :title="t(`Signed in as: ${auth.owner?.username}`, `当前账号：${auth.owner?.username}`)"
            @click.stop="showAccountMenu = !showAccountMenu; showToolsMenu = false"
          >
            <span class="grid h-4 w-4 shrink-0 place-items-center rounded-full bg-[#145a46] text-[10px] font-bold text-white">
              {{ extractAvatarChar(auth.owner?.username) }}
            </span>
            <span class="hidden max-w-[96px] truncate sm:inline">{{ auth.owner?.username }}</span>
            <span class="text-[10px] text-[#52635c]">▾</span>
          </button>
          <div
            v-if="showAccountMenu"
            class="absolute right-0 z-40 mt-1.5 w-56 rounded-xl border border-[#c3d3c6] bg-white py-1.5 text-xs text-[#142e2a] shadow-xl"
            @click.stop
          >
            <div class="border-b border-[#e6ede7] px-3 py-2">
              <div class="truncate font-semibold text-[#142e2a]">{{ auth.owner?.username }}</div>
              <div class="text-[10px] text-[#52635c]">
                {{ auth.isDemo ? t('Read-Only Live Demo', '只读演示账号') : t(`${mail.accounts.length} mailbox(es) connected`, `已连接 ${mail.accounts.length} 个邮箱`) }}
              </div>
            </div>
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-2 text-left hover:bg-[#e8f3ea]"
              @click="ui.toggleDesktopNotifications()"
            >
              <span>{{ t('Desktop Notifications', '桌面新邮件通知') }}</span>
              <span class="text-[11px] text-[#52635c]">{{ ui.desktopNotifications.value ? '🔔' : '🔕' }}</span>
            </button>
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-2 text-left hover:bg-[#e8f3ea]"
              @click="toggleLocale()"
            >
              <span>{{ t('Language', '界面语言') }}</span>
              <span class="font-mono text-[11px] text-[#145a46]">{{ isZh ? '中文 → EN' : 'EN → 中文' }}</span>
            </button>
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-2 text-left hover:bg-[#e8f3ea]"
              @click="closeTopMenus(); showShortcutsHelp = true"
            >
              <span>{{ t('Keyboard Shortcuts', '键盘快捷键') }}</span>
              <kbd class="rounded border border-[#c3d3c6] bg-[#f6f8f2] px-1 font-mono text-[10px] text-[#52635c]">?</kbd>
            </button>
            <div class="my-1 border-t border-[#e6ede7]" />
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-2 text-left hover:bg-[#e8f3ea]"
              @click="closeTopMenus(); showSecurityModal = true"
            >
              <span>{{ t('Account Security & AI/MCP', '账户安全与 AI / MCP') }}</span>
            </button>
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-2 text-left text-[#8a3a26] hover:bg-[#fdf5f2]"
              @click="closeTopMenus(); handleLogout()"
            >
              <span>{{ t('Sign out', '退出登录') }}</span>
            </button>
          </div>
        </div>
      </div>
    </header>

    <!-- Sync failure banner -->
    <div
      v-if="mail.syncFailures.length > 0"
      class="shrink-0 border-b border-[#e3c4b8] bg-[#fdf5f2] px-4 py-1.5 text-xs text-[#8a3a26]"
    >
      <span v-for="fail in mail.syncFailures" :key="fail.accountId" class="mr-4">
        <strong>{{ fail.accountName }}{{ t(': ', '：') }}</strong>{{ fail.message }}
      </span>
    </div>

    <!-- Main workspace -->
    <div class="min-h-0 flex-1 overflow-hidden">
      <!-- Chat view: desktop dual-column, mobile single-column -->
      <div v-if="workspaceMode === 'chat'" class="flex h-full min-h-0">
        <!-- Left sidebar -->
        <aside
          class="flex h-full w-full shrink-0 flex-col border-r border-[#d4ded5] bg-white md:w-80 lg:w-96"
          :class="mail.selectedConversation ? 'hidden md:flex' : 'flex'"
        >
          <div class="space-y-2 border-b border-[#d4ded5] bg-[#f6f8f2] p-3">
            <div class="flex items-center gap-1.5">
              <select
                v-model="accountFilter"
                class="min-w-0 flex-1 rounded-lg border border-[#b9cabd] bg-white px-2 py-1.5 text-xs text-[#142e2a]"
              >
                <option value="">{{ t('All accounts', '全部邮箱') }}</option>
                <option v-for="acc in mail.accounts" :key="acc.id" :value="acc.id">
                  {{ acc.name }}
                </option>
              </select>
              <button
                type="button"
                class="rounded-lg border px-2.5 py-1.5 text-xs font-medium"
                :class="unreadOnly ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#b9cabd] bg-white text-[#142e2a]'"
                @click="unreadOnly = !unreadOnly"
              >
                {{ t('Unread', '未读') }}
              </button>
              <button
                v-if="mail.totalUnreadCount > 0"
                type="button"
                class="rounded-lg border border-[#b9cabd] bg-white px-2 py-1.5 text-xs text-[#52635c] hover:text-[#145a46]"
                :title="t('Mark all unread as read', '将全部未读标为已读')"
                @click="mail.markAllRead(accountFilter || null)"
              >
                {{ t('Read all', '全已读') }}
              </button>
            </div>

            <div class="grid grid-cols-3 gap-0.5 rounded-lg border border-[#d4ded5] bg-white p-0.5 text-[11px]">
              <button
                type="button"
                class="rounded-md px-1 py-1 font-semibold transition"
                :class="triageFilter === 'ALL' ? 'bg-[#145a46] text-white' : 'text-[#52635c] hover:text-[#142e2a]'"
                @click="triageFilter = 'ALL'"
              >
                {{ t('All', '全部') }}
              </button>
              <button
                type="button"
                class="rounded-md px-1 py-1 font-semibold transition"
                :class="triageFilter === 'PEOPLE' ? 'bg-[#145a46] text-white' : 'text-[#52635c] hover:text-[#142e2a]'"
                @click="triageFilter = 'PEOPLE'"
              >
                {{ t('People', '人际') }}
              </button>
              <button
                type="button"
                class="rounded-md px-1 py-1 font-semibold transition"
                :class="triageFilter === 'NOTIFICATIONS' ? 'bg-[#145a46] text-white' : 'text-[#52635c] hover:text-[#142e2a]'"
                @click="triageFilter = 'NOTIFICATIONS'"
              >
                {{ t('Notify', '通知') }}
              </button>
              <button
                type="button"
                class="rounded-md px-1 py-1 font-semibold transition"
                :class="triageFilter === 'SNOOZED' ? 'bg-[#145a46] text-white' : 'text-[#52635c] hover:text-[#142e2a]'"
                @click="triageFilter = 'SNOOZED'"
              >
                {{ t('Snoozed', '稍后') }}
              </button>
              <button
                type="button"
                class="rounded-md px-1 py-1 font-semibold transition"
                :class="triageFilter === 'MUTED' ? 'bg-[#145a46] text-white' : 'text-[#52635c] hover:text-[#142e2a]'"
                @click="triageFilter = 'MUTED'"
              >
                {{ t('Muted', '静音') }}
              </button>
              <button
                type="button"
                class="rounded-md px-1 py-1 font-semibold transition"
                :class="triageFilter === 'ARCHIVED' ? 'bg-[#145a46] text-white' : 'text-[#52635c] hover:text-[#142e2a]'"
                @click="triageFilter = 'ARCHIVED'"
              >
                {{ t('Archived', '已归档') }}
              </button>
            </div>

            <div class="flex gap-1.5">
              <input
                ref="searchInputRef"
                v-model="searchText"
                type="search"
                :placeholder="t('Filter contacts / subject, or search history… (/)', '筛选联系人 / 主题，或搜历史邮件… (/)')"
                class="min-w-0 flex-1 rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-xs text-[#142e2a] focus:border-[#145a46] focus:outline-none"
                @keyup.enter="showHistorySearch = true; runRemoteHistorySearch(false)"
              >
              <button
                v-if="searchText.trim()"
                type="button"
                class="rounded-lg border border-[#145a46] bg-white px-2.5 py-1.5 text-xs font-semibold text-[#145a46] hover:bg-[#e8f3ea]"
                :disabled="mail.historySearching"
                @click="showHistorySearch = true; runRemoteHistorySearch(false)"
              >
                {{ mail.historySearching ? '…' : t('History', '搜历史') }}
              </button>
            </div>

            <div v-if="showHistorySearch" class="flex items-center justify-between text-[11px] text-[#52635c]">
              <label class="inline-flex items-center gap-1">
                <input v-model="historyAttachmentOnly" type="checkbox">
                {{ t('Search by attachment name', '按附件名搜索') }}
              </label>
              <button type="button" class="text-[#145a46] hover:underline" @click="showHistorySearch = false">
                {{ t('Back to contacts', '返回联系人列表') }}
              </button>
            </div>
          </div>

          <!-- Remote history search results -->
          <div v-if="showHistorySearch" class="min-h-0 flex-1 overflow-y-auto divide-y divide-[#e6ede7]">
            <div v-if="mail.historyWarnings.length" class="bg-[#fbf8ee] px-3 py-2 text-[11px] text-[#6e5624]">
              {{ mail.historyWarnings.join(t('; ', '；')) }}
            </div>
            <div v-if="mail.historySearching && mail.historyResults.length === 0" class="py-10 text-center text-xs text-[#52635c]">
              {{ t('Searching server history…', '正在搜索服务器历史邮件…') }}
            </div>
            <div v-else-if="mail.historyResults.length === 0" class="py-10 text-center text-xs text-[#52635c]">
              {{ t('No matching history messages found.', '未找到匹配的历史邮件。') }}
            </div>
            <button
              v-for="item in mail.historyResults"
              :key="item.id"
              type="button"
              class="w-full px-3.5 py-2.5 text-left hover:bg-[#f6f8f2]"
              @click="openConversationEntry(item)"
            >
              <div class="flex items-center justify-between gap-2 text-xs">
                <span class="truncate font-semibold text-[#142e2a]">{{ item.summary.subject || t('(No subject)', '(无主题)') }}</span>
                <span class="shrink-0 text-[11px] text-[#52635c]">{{ formatMailTime(item.summary.receivedAt) }}</span>
              </div>
              <div class="mt-0.5 truncate text-[11px] text-[#52635c]">
                {{ item.summary.from.name || item.summary.from.email }} · {{ item.summary.accountName }}
              </div>
            </button>
            <div v-if="mail.historyMore" class="p-3 text-center">
              <button
                type="button"
                class="rounded-lg border border-[#b9cabd] bg-white px-3 py-1 text-xs font-medium text-[#145a46]"
                :disabled="mail.historySearching"
                @click="runRemoteHistorySearch(true)"
              >
                {{ mail.historySearching ? t('Loading…', '加载中…') : t('Load more history', '继续加载更多历史') }}
              </button>
            </div>
          </div>

          <!-- Contact conversations list -->
          <div v-else class="min-h-0 flex-1 overflow-y-auto divide-y divide-[#edf2ee]">
            <div v-if="mail.accounts.length === 0" class="p-6 text-center">
              <p class="text-sm font-semibold text-[#142e2a]">{{ t('No email accounts connected yet', '还没有连接邮箱') }}</p>
              <p class="mt-1 text-xs text-[#52635c]">{{ t('Connect QQ, 163, Gmail, Outlook, or JMAP accounts to start reading.', '连接 QQ / 163 / Gmail / Outlook 或 JMAP 邮箱后即可开始聚合阅读。') }}</p>
              <button
                type="button"
                class="mt-3 rounded-lg bg-[#145a46] px-4 py-2 text-xs font-semibold text-white hover:bg-[#104b3b]"
                @click="showAccountsModal = true"
              >
                {{ t('Connect an account', '立即连接邮箱') }}
              </button>
            </div>

            <div v-else-if="filteredConversations.length === 0" class="p-6 text-center text-xs text-[#52635c]">
              {{ t('No matching conversations.', '暂无符合条件的联系人对话。') }}
            </div>

            <button
              v-for="conv in filteredConversations"
              :key="conv.id"
              type="button"
              class="flex w-full items-center gap-3 px-3.5 py-3 text-left transition"
              :class="
                mail.selectedConversationId === conv.id
                  ? 'bg-[#e8f3ea]'
                  : 'hover:bg-[#f6f8f2]'
              "
              @click="mail.openConversation(conv.id)"
            >
              <div class="grid h-9 w-9 shrink-0 place-items-center rounded-full bg-[#cce6d6] text-sm font-bold text-[#142e2a]">
                {{ extractAvatarChar(conv.title, conv.participants?.[0]?.email) }}
              </div>
              <div class="min-w-0 flex-1">
                <div class="flex items-center justify-between gap-2">
                  <span class="flex min-w-0 items-center gap-1.5">
                    <span class="truncate text-sm text-[#142e2a]" :class="conversationUnreadForAccount(conv, accountFilter || null) > 0 ? 'font-bold' : 'font-medium'">
                      {{ conv.title }}
                    </span>
                    <span
                      v-if="conv.category === 'NOTIFICATIONS'"
                      class="shrink-0 rounded bg-[#edf2ee] px-1.5 py-0.5 text-[10px] font-medium text-[#52635c]"
                    >
                      {{ t('Notify', '通知') }}
                    </span>
                  </span>
                  <span class="shrink-0 text-[11px] text-[#52635c]">
                    {{ formatMailTime(conv.lastAt) }}
                  </span>
                </div>
                <div class="mt-0.5 flex items-center justify-between gap-2">
                  <span class="truncate text-xs text-[#52635c]">
                    {{ conv.lastOutgoing ? t('Me: ', '我：') : '' }}{{ conv.lastSubject || t('(No subject)', '(无主题)') }}
                  </span>
                  <span
                    v-if="conversationUnreadForAccount(conv, accountFilter || null) > 0"
                    class="shrink-0 rounded-full bg-[#a84b34] px-1.5 py-0.5 text-[10px] font-bold leading-none text-white"
                  >
                    {{ conversationUnreadForAccount(conv, accountFilter || null) }}
                  </span>
                </div>
              </div>
            </button>
          </div>
        </aside>

        <!-- Right chat pane -->
        <section
          class="min-w-0 flex-1"
          :class="mail.selectedConversation ? 'block' : 'hidden md:flex md:items-center md:justify-center'"
        >
          <AppChatWorkspace
            v-if="mail.selectedConversation"
            :conversation="mail.selectedConversation"
            @back="mail.selectedConversationId = null"
            @open-message="openConversationEntry"
          />
          <div v-else class="px-6 text-center text-[#52635c]">
            <img src="/assets/mailisle.png" alt="" width="48" height="48" class="mx-auto rounded-[24%] opacity-80">
            <p class="mt-3 text-sm font-semibold text-[#142e2a]">{{ t('Select a contact to read or reply', '选择一个联系人开始阅读或回复') }}</p>
            <p class="mt-1 text-xs">{{ t('Messages with the same contact across accounts are grouped into one conversation.', '同一个联系人的跨邮箱往来会自动汇总在一条对话中。') }}</p>
          </div>
        </section>
      </div>

      <!-- Mail & folders view (desktop split-pane or full-width list + modal) -->
      <div v-else class="flex h-full min-h-0 overflow-hidden" :class="resizingSplit ? 'select-none' : ''">
        <div
          class="flex h-full min-h-0 flex-col"
          :class="useInlineSplitReader ? 'shrink-0' : 'min-w-0 flex-1'"
          :style="useInlineSplitReader ? { width: `${splitListWidth}px` } : undefined"
        >
          <AppMailListWorkspace
            ref="mailWorkspaceRef"
            :selected-message-id="readerDetail?.summary.id || null"
            :split-pane-active="useInlineSplitReader"
            @open-message="openMailSummary"
            @toggle-split-pane="ui.toggleSplitPane()"
          />
        </div>
        <div
          v-if="useInlineSplitReader"
          role="separator"
          aria-orientation="vertical"
          :title="t('Drag to resize mail list width · Double-click to reset', '拖动调节邮件列表宽度 · 双击恢复默认')"
          class="group relative w-1.5 shrink-0 cursor-col-resize border-r border-[#d4ded5] bg-transparent transition hover:bg-[#145a46]/25"
          :class="resizingSplit ? 'bg-[#145a46]/35' : ''"
          @mousedown="startSplitResize"
          @dblclick="resetSplitWidth"
        />
        <section
          v-if="useInlineSplitReader"
          class="flex h-full min-h-0 min-w-0 flex-1 flex-col overflow-hidden bg-white"
        >
          <AppMessageReaderModal
            v-if="readerOpen || readerDetail || readerLoading || readerError"
            :inline="true"
            :detail="readerDetail"
            :loading="readerLoading"
            :error="readerError"
            :allow-trash="true"
            :allow-permanent-delete="canDelete && !deleting"
            @close="readerOpen = false; readerDetail = null; readerError = null"
            @reply="openReplyCompose"
            @reply-all="openReplyAllCompose"
            @forward="openForwardCompose"
            @rsvp="handleCalendarRsvp"
            @toggle-star="handleReaderToggleStar"
            @toggle-seen="handleReaderToggleSeen"
            @archive="handleReaderArchive"
            @spam="handleReaderSpam"
            @move="handleReaderMove"
            @trash="handleReaderTrash"
            @permanent-delete="handleReaderPermanentDelete"
            @select-detail="(d) => { readerDetail = d }"
          />
          <div v-else class="flex h-full flex-col items-center justify-center px-6 text-center text-[#52635c]">
            <img src="/assets/mailisle.png" alt="" width="48" height="48" class="rounded-[24%] opacity-80">
            <p class="mt-3 text-sm font-semibold text-[#142e2a]">
              {{ t('Select a message to read here', '选择左侧邮件即可在此直接阅读') }}
            </p>
            <p class="mt-1 max-w-sm text-xs leading-relaxed">
              {{ t('Use ↑/↓ to skim emails, ⌘/Ctrl+K for quick commands, or switch to modal view anytime.', '支持 ↑/↓ 快速浏览、⌘/Ctrl+K 打开命令面板，也可随时切换为弹窗阅读。') }}
            </p>
            <button
              v-if="mail.mailMessages.length > 0"
              type="button"
              class="mt-4 rounded-lg border border-[#b9cabd] bg-[#f6f8f2] px-3.5 py-1.5 text-xs font-semibold text-[#145a46] hover:bg-[#e8f3ea]"
              @click="openMailSummary(mail.mailMessages[0])"
            >
              {{ t('Open latest message', '打开最新一封邮件') }}
            </button>
          </div>
        </section>
      </div>
    </div>

    <!-- 5-second Undo Send countdown banner -->
    <div
      v-if="mail.queuedSend"
      class="fixed bottom-5 left-1/2 z-50 flex -translate-x-1/2 items-center gap-3 rounded-xl border border-[#145a46] bg-[#142e2a] px-4 py-2.5 text-xs text-white shadow-2xl"
    >
      <span>
        {{ t('Sending to ', '正在发送给 ') }}<strong>{{ mail.queuedSend.toLabel }}</strong>{{ t(` (${mail.queuedSend.secondsLeft}s)…`, `（${mail.queuedSend.secondsLeft}s）…`) }}
      </span>
      <button
        type="button"
        class="rounded-lg bg-white px-2.5 py-1 font-semibold text-[#142e2a] hover:bg-[#e8f3ea]"
        @click="mail.cancelQueuedSend()"
      >
        {{ t('Undo send', '撤销发送') }}
      </button>
      <button
        type="button"
        class="rounded-lg border border-white/30 px-2.5 py-1 font-medium text-white hover:bg-white/10"
        @click="mail.flushQueuedSendNow()"
      >
        {{ t('Send now', '立即发送') }}
      </button>
    </div>

    <!-- Global toast -->
    <div
      v-if="mail.toast"
      class="fixed bottom-5 right-5 z-50 rounded-xl border px-4 py-2.5 text-xs font-medium shadow-lg"
      :class="
        mail.toast.kind === 'error'
          ? 'border-[#e3c4b8] bg-[#fdf5f2] text-[#8a3a26]'
          : mail.toast.kind === 'success'
            ? 'border-[#b9d8c4] bg-[#eef8f1] text-[#145a46]'
            : 'border-[#d4ded5] bg-white text-[#142e2a]'
      "
    >
      {{ mail.toast.text }}
      <button v-if="mail.toast.undoToken" type="button" class="ml-3 font-bold underline underline-offset-2"
        @click="mail.undoMove()">{{ t('Undo', '撤销') }}</button>
    </div>

    <!-- Modals -->
    <AppMessageReaderModal
      v-if="readerOpen && !useInlineSplitReader"
      :detail="readerDetail"
      :loading="readerLoading"
      :error="readerError"
      :allow-trash="true"
      :allow-permanent-delete="canDelete && !deleting"
      @close="readerOpen = false"
      @reply="openReplyCompose"
      @reply-all="openReplyAllCompose"
      @forward="openForwardCompose"
      @rsvp="handleCalendarRsvp"
      @toggle-star="handleReaderToggleStar"
      @toggle-seen="handleReaderToggleSeen"
      @archive="handleReaderArchive"
      @spam="handleReaderSpam"
      @move="handleReaderMove"
      @trash="handleReaderTrash"
      @permanent-delete="handleReaderPermanentDelete"
      @select-detail="(d) => { readerDetail = d }"
    />

    <AppCommandPaletteModal
      v-if="showCommandPalette"
      :split-pane-active="useInlineSplitReader"
      @close="showCommandPalette = false"
      @compose="openNewCompose"
      @sync="mail.triggerBackgroundSync(true)"
      @open-quick-view="(q) => { workspaceMode = 'mail'; nextTick(() => mailWorkspaceRef?.openQuickView(q)) }"
      @open-drafts="showDraftsModal = true"
      @open-scheduled="showScheduledModal = true"
      @open-hub="(tab) => { hubModalTab = tab }"
      @open-productivity="showProductivityModal = true"
      @open-accounts="showAccountsModal = true"
      @open-security="showSecurityModal = true"
      @select-account="(id) => { workspaceMode = 'mail'; mail.loadMailList(id, 'INBOX') }"
      @toggle-split-pane="ui.toggleSplitPane()"
      @run-search="(q) => { workspaceMode = 'mail'; nextTick(() => mailWorkspaceRef?.openQuickView(q)) }"
    />

    <AppComposeModal
      v-if="showComposeModal"
      :mode="composeMode"
      :reply-detail="composeReplyDetail"
      :initial-draft="composeInitialDraft"
      :restored="composeRestored"
      @close="showComposeModal = false"
      @undo-restore="handleComposeUndoRestore"
    />

    <!-- Keyboard shortcuts help modal -->
    <div
      v-if="showShortcutsHelp"
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-4"
      @click.self="showShortcutsHelp = false"
    >
      <div class="w-full max-w-md rounded-2xl border border-[#d4ded5] bg-white p-5 text-xs shadow-2xl">
        <div class="flex items-center justify-between border-b border-[#e6ede7] pb-3">
          <h3 class="text-sm font-bold text-[#142e2a]">{{ t('Keyboard Shortcuts', '键盘快捷键') }}</h3>
          <button type="button" class="text-[#52635c] hover:text-[#142e2a]" @click="showShortcutsHelp = false">
            {{ t('Close (Esc)', '关闭 (Esc)') }}
          </button>
        </div>
        <div class="mt-3 grid grid-cols-2 gap-y-2 text-[#142e2a]">
          <div><kbd class="rounded border border-[#c3d3c6] bg-[#f6f8f2] px-1.5 py-0.5 font-mono">⌘/Ctrl+K</kbd> {{ t('Command palette', '命令面板') }}</div>
          <div><kbd class="rounded border border-[#c3d3c6] bg-[#f6f8f2] px-1.5 py-0.5 font-mono">c</kbd> {{ t('Compose new email', '撰写新邮件') }}</div>
          <div><kbd class="rounded border border-[#c3d3c6] bg-[#f6f8f2] px-1.5 py-0.5 font-mono">/</kbd> {{ t('Focus search', '聚焦搜索框') }}</div>
          <div><kbd class="rounded border border-[#c3d3c6] bg-[#f6f8f2] px-1.5 py-0.5 font-mono">j</kbd> / <kbd class="rounded border border-[#c3d3c6] bg-[#f6f8f2] px-1.5 py-0.5 font-mono">k</kbd> {{ t('Switch conversation', '切换对话') }}</div>
          <div><kbd class="rounded border border-[#c3d3c6] bg-[#f6f8f2] px-1.5 py-0.5 font-mono">r</kbd> {{ t('Reply (in reader)', '回复（阅读页）') }}</div>
          <div><kbd class="rounded border border-[#c3d3c6] bg-[#f6f8f2] px-1.5 py-0.5 font-mono">a</kbd> {{ t('Reply all (in reader)', '回复全部（阅读页）') }}</div>
          <div><kbd class="rounded border border-[#c3d3c6] bg-[#f6f8f2] px-1.5 py-0.5 font-mono">f</kbd> {{ t('Forward (in reader)', '转发（阅读页）') }}</div>
          <div><kbd class="rounded border border-[#c3d3c6] bg-[#f6f8f2] px-1.5 py-0.5 font-mono">e</kbd> {{ t('Archive (in reader)', '归档（阅读页）') }}</div>
          <div><kbd class="rounded border border-[#c3d3c6] bg-[#f6f8f2] px-1.5 py-0.5 font-mono">⌘/Ctrl+↵</kbd> {{ t('Send email', '发送邮件') }}</div>
        </div>
        <div class="mt-4 border-t border-[#e6ede7] pt-3">
          <div class="mb-2 text-xs font-bold text-[#142e2a]">{{ t('Support & Feedback', '帮助与反馈') }}</div>
          <div class="flex flex-wrap gap-2">
            <a
              href="mailto:support@mailisle.com?subject=MailIsle%20Web%20Feedback"
              class="rounded-lg border border-[#b9cabd] bg-[#f6f8f2] px-2.5 py-1.5 font-medium text-[#145a46] hover:bg-[#e9f1e9]"
            >
              {{ t('Email support@mailisle.com', '发邮件给 support@mailisle.com') }}
            </a>
            <a
              href="https://github.com/answerwisedev/MailIsle/issues/new"
              target="_blank"
              rel="noopener noreferrer"
              class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
            >
              {{ t('Report Issue on GitHub ↗', '在 GitHub 提交反馈 ↗') }}
            </a>
            <NuxtLink
              to="/support"
              class="rounded-lg border border-[#d4ded5] bg-white px-2.5 py-1.5 font-medium text-[#52635c] hover:text-[#142e2a]"
            >
              {{ t('Help & Docs', '帮助文档') }}
            </NuxtLink>
          </div>
        </div>
      </div>
    </div>

    <AppAccountsModal
      v-if="showAccountsModal"
      @close="showAccountsModal = false"
    />

    <AppSecurityModal
      v-if="showSecurityModal"
      @close="showSecurityModal = false"
    />

    <AppDraftsModal
      v-if="showDraftsModal"
      @close="showDraftsModal = false"
      @open-draft="openDraftInCompose"
    />

    <AppScheduledSendsModal
      v-if="showScheduledModal"
      @close="showScheduledModal = false"
    />

    <AppProductivityModal
      v-if="showProductivityModal"
      @close="showProductivityModal = false"
    />

    <AppHubModal
      v-if="hubModalTab"
      :initial-tab="hubModalTab"
      @close="hubModalTab = null"
      @open-message-id="openMessageByIdFromHub"
    />
  </div>
</template>
