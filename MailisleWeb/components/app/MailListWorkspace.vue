<script setup lang="ts">
import { inboxCounts } from '~/utils/changes'
import { useAuthStore } from '~/stores/auth'
import { useMailStore } from '~/stores/mail'
import type { BatchMailAction, MessageSummary } from '~/types/mailisle'
import {
  formatAddress,
  formatDateTimeWithTz,
  formatMailTime,
  isArchivedMail,
  localTimezoneLabel,
  toDatetimeLocalValue
} from '~/utils/format'
import { matchesLocalMailSearch, parseMailSearchQuery } from '~/utils/searchQuery'

const props = defineProps<{
  selectedMessageId?: string | null
  splitPaneActive?: boolean
}>()

const emit = defineEmits<{
  openMessage: [summary: MessageSummary]
  toggleSplitPane: []
}>()

const auth = useAuthStore()
const mail = useMailStore()
const { t } = useI18n()

const filterUnread = ref(false)
const filterStarred = ref(false)
const filterAttachments = ref(false)
const filterSnoozed = ref(false)
const threadMode = ref(false)
const expandedThreads = ref<Record<string, boolean>>({})
const quickSearch = ref('')
const searchInputRef = ref<HTMLInputElement | null>(null)
const focusedId = ref<string | null>(null)
const compactDensity = ref(false)
const showShortcutsModal = ref(false)
const showSearchHelper = ref(false)
const showViewMenu = ref(false)
const contextMenu = ref<{ x: number; y: number; msg: MessageSummary } | null>(null)
const listContainerRef = ref<HTMLElement | null>(null)

// Drag-and-drop organization state
const draggingIds = ref<string[]>([])
const activeDropTarget = ref<string | null>(null)

// Timezone-aware Snooze picker modal state
const snoozeTarget = ref<MessageSummary | null>(null)
const customSnoozeAt = ref('')
const snoozeBusy = ref(false)

function snoozePresets(): Array<{ label: string; at: number }> {
  const now = new Date()
  const in3h = now.getTime() + 3 * 3600_000
  const tonight = new Date(now.getFullYear(), now.getMonth(), now.getDate(), 19, 0, 0)
  if (tonight.getTime() <= now.getTime() + 60_000) tonight.setDate(tonight.getDate() + 1)
  const tomorrow = new Date(now.getFullYear(), now.getMonth(), now.getDate() + 1, 9, 0, 0)
  const deltaMon = (8 - now.getDay()) % 7 || 7
  const nextMon = new Date(now.getFullYear(), now.getMonth(), now.getDate() + deltaMon, 9, 0, 0)
  return [
    { label: t('In 3 hours', '3 小时后'), at: in3h },
    { label: t('Tonight 19:00', '今晚 19:00'), at: tonight.getTime() },
    { label: t('Tomorrow 09:00', '明早 09:00'), at: tomorrow.getTime() },
    { label: t('Next Monday 09:00', '下周一 09:00'), at: nextMon.getTime() }
  ]
}

function scrollRowIntoView(id: string) {
  nextTick(() => {
    const el = listContainerRef.value?.querySelector(`[data-msg-id="${CSS.escape(id)}"]`)
    if (el instanceof HTMLElement) {
      el.scrollIntoView({ block: 'nearest' })
    }
  })
}

function onRowDragStart(e: DragEvent, msg: MessageSummary) {
  const ids = selectedSet.value.has(msg.id) ? [...selectedIds.value] : [msg.id]
  draggingIds.value = ids
  activeDropTarget.value = null
  if (e.dataTransfer) {
    e.dataTransfer.effectAllowed = 'move'
    e.dataTransfer.setData('text/plain', ids.join(','))
  }
}

function onRowDragEnd() {
  draggingIds.value = []
  activeDropTarget.value = null
}

async function handleDropAction(kind: 'ARCHIVE' | 'TRASH' | 'MARK_READ' | 'MOVE' | 'LABEL', target?: string) {
  const ids = [...draggingIds.value]
  draggingIds.value = []
  activeDropTarget.value = null
  if (ids.length === 0 || batchBusy.value) return
  batchBusy.value = true
  try {
    if (kind === 'LABEL' && target) {
      await Promise.all(
        ids.map((id) => {
          const existing = new Set(mail.labelAssignments[id] || [])
          existing.add(target)
          return mail.setMessageLabels(id, Array.from(existing))
        })
      )
      const labelName = labelsById.value.get(target)?.name || ''
      mail.showToast(
        t(`Applied label "${labelName}" to ${ids.length} message(s)`, `已为 ${ids.length} 封邮件添加标签「${labelName}」`),
        'success'
      )
      return
    }
    if (ids.length === 1) {
      const id = ids[0]
      if (kind === 'ARCHIVE') await mail.archiveMail(id)
      else if (kind === 'TRASH') await mail.trashMail(id)
      else if (kind === 'MARK_READ') {
        await mail.setMailSeen(id, true)
        mail.showToast(t('Marked as read', '已标为已读'), 'success')
      } else if (kind === 'MOVE' && target) {
        await mail.moveMail(id, target)
      }
      if (kind !== 'MARK_READ') {
        fullTextResults.value = fullTextResults.value.filter(m => m.id !== id)
        labelResults.value = labelResults.value.filter(m => m.id !== id)
      }
      if (unreadResults.value) {
        unreadResults.value = unreadResults.value.filter(m => m.id !== id)
      }
      selectedIds.value = selectedIds.value.filter(item => item !== id)
      return
    }
    const result = await mail.batchMail(ids, kind as BatchMailAction, target)
    const done = new Set(result.succeeded)
    selectedIds.value = selectedIds.value.filter(id => !done.has(id))
    if (kind !== 'MARK_READ') {
      fullTextResults.value = fullTextResults.value.filter(m => !done.has(m.id))
      labelResults.value = labelResults.value.filter(m => !done.has(m.id))
    }
    if (unreadResults.value) {
      unreadResults.value = unreadResults.value.filter(m => !done.has(m.id))
    }
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Drag action failed', '拖拽整理失败'), 'error')
  } finally {
    batchBusy.value = false
  }
}

function applySearchOperator(token: string, runImmediately = true) {
  showSearchHelper.value = false
  const current = quickSearch.value.trim()
  quickSearch.value = current ? `${current} ${token}` : token
  if (runImmediately) {
    runLocalFullTextSearch()
  } else {
    nextTick(() => searchInputRef.value?.focus())
  }
}

function openQuickView(query: string) {
  quickSearch.value = query
  runLocalFullTextSearch()
}

async function handleSaveSmartView() {
  const q = quickSearch.value.trim()
  if (!q) return
  const name = window.prompt(t('Name this Smart View:', '为这个智能视图起个名称：'), q.slice(0, 28))
  if (!name || !name.trim()) return
  try {
    await mail.createSavedSearch({ name: name.trim(), query: q })
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to save smart view', '保存智能视图失败'), 'error')
  }
}

async function handleDeleteSmartView(id: string, name: string) {
  if (!window.confirm(t(`Delete smart view "${name}"?`, `确认删除智能视图「${name}」？`))) return
  try {
    await mail.deleteSavedSearch(id)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to delete smart view', '删除智能视图失败'), 'error')
  }
}

defineExpose({
  openQuickView,
  focusSearch: () => searchInputRef.value?.focus(),
  resetSearch
})
let searchVersion = 0
const fullTextMode = ref(false)
const fullTextSearching = ref(false)
const fullTextResults = ref<MessageSummary[]>([])
const unreadLoading = ref(false)
const unreadResults = ref<MessageSummary[] | null>(null)
let unreadVersion = 0
const filterLabelId = ref<string>('')
const labelResults = ref<MessageSummary[]>([])
const selectedIds = ref<string[]>([])

const labelsById = computed(() => {
  const m = new Map<string, { name: string; color: string }>()
  for (const l of mail.labels) m.set(l.id, l)
  return m
})

function messageLabels(msgId: string) {
  const ids = mail.labelAssignments[msgId] || []
  return ids.map(id => labelsById.value.get(id)).filter((v): v is { name: string; color: string } => Boolean(v))
}

async function onLabelFilterChange(id: string) {
  filterLabelId.value = id
  selectedIds.value = []
  if (!id) {
    labelResults.value = []
    return
  }
  try {
    const request = ++searchVersion
    const results = await mail.getMessagesForLabel(id)
    if (filterLabelId.value === id && request === searchVersion) labelResults.value = results
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to load labeled messages', '加载标签邮件失败'), 'error')
  }
}
const batchBusy = ref(false)
const markingAllRead = ref(false)
const showBatchMoveMenu = ref(false)

const unreadInCurrentView = computed(() => filteredMessages.value.filter(m => m.unread))

async function handleMarkAllRead() {
  if (markingAllRead.value) return
  const targets = unreadInCurrentView.value
  const isInbox = (mail.selectedFolder || 'INBOX').toUpperCase() === 'INBOX'
  if (targets.length === 0 && !isInbox) {
    mail.showToast(t('No unread messages in this view', '当前列表没有未读邮件'), 'info')
    return
  }
  if (targets.length > 3 && !window.confirm(t(`Mark all ${targets.length} unread messages in this view as read?`, `确认将当前列表中的 ${targets.length} 封未读邮件全部标为已读？`))) {
    return
  }
  markingAllRead.value = true
  try {
    const ids = targets.map(m => m.id)
    for (let i = 0; i < ids.length; i += 50) {
      await mail.batchMail(ids.slice(i, i + 50), 'MARK_READ')
    }
    if (isInbox) {
      await mail.markAllRead(mail.selectedMailAccountId).catch(() => {})
    }
    mail.showToast(t('All marked as read', '已全部标为已读'), 'success')
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to mark all as read', '全部标为已读失败'), 'error')
  } finally {
    markingAllRead.value = false
  }
}

const currentFolders = computed(() => {
  if (!mail.selectedMailAccountId) return []
  return mail.foldersByAccount[mail.selectedMailAccountId] || []
})

const activeFolderObj = computed(() =>
  currentFolders.value.find(f => f.path === mail.selectedFolder) || null
)

const trashAccount = computed(() => activeFolderObj.value?.inTrash
  ? mail.accounts.find(account => account.id === mail.selectedMailAccountId) : undefined)

async function emptyTrash() {
  const account = trashAccount.value
  if (!account || batchBusy.value) return
  const folder = mail.selectedFolder
  batchBusy.value = true
  try {
    const preview = await auth.api.trashPreview(account.id)
    if (trashAccount.value?.id !== account.id || trashAccount.value.updatedAt !== account.updatedAt ||
        mail.selectedFolder !== folder) return
    const kept = preview.protectedCount ? t(` ${preview.protectedCount} other messages also belong to another folder and will be kept.`, `另有 ${preview.protectedCount} 封同时位于其他文件夹，将保留。`) : ''
    if (!preview.count) {
      mail.showToast(kept || t('Trash is empty', '垃圾箱为空'), 'info')
      return
    }
    if (!window.confirm(t(`Empty trash for ${account.email}? This will permanently delete ${preview.count} messages, including those not shown on this page, and cannot be undone.${kept}`, `清空 ${account.email} 的垃圾箱？将永久删除 ${preview.count} 封邮件，包括当前页面之外的邮件，无法撤销。${kept}`))) return
    resetSearch()
    await mail.emptyTrash(account.id, preview.confirmation)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Empty trash result unconfirmed. Please refresh to verify.', '清空结果未确认，请刷新核对'), 'error')
  } finally {
    batchBusy.value = false
  }
}

async function handleCreateFolder() {
  if (!mail.selectedMailAccountId) return
  const name = window.prompt(t('Enter new folder name:', '请输入新建文件夹名称：'))
  if (!name || !name.trim()) return
  try {
    await mail.createAccountFolder(mail.selectedMailAccountId, name.trim())
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to create folder', '新建文件夹失败'), 'error')
  }
}

async function handleDeleteFolder() {
  if (!mail.selectedMailAccountId || !activeFolderObj.value) return
  if (activeFolderObj.value.role) {
    mail.showToast(t('System folders cannot be deleted', '系统文件夹不允许删除'), 'info')
    return
  }
  if (!window.confirm(t(`Delete custom folder "${activeFolderObj.value.name}"?`, `确认删除自定义文件夹「${activeFolderObj.value.name}」？`))) return
  try {
    await mail.deleteAccountFolder(mail.selectedMailAccountId, activeFolderObj.value.path)
    await mail.loadMailList(mail.selectedMailAccountId, 'INBOX')
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to delete folder', '删除文件夹失败'), 'error')
  }
}

function resetSearch() {
  searchVersion++
  selectedIds.value = []
  fullTextMode.value = false
  fullTextSearching.value = false
  fullTextResults.value = []
  quickSearch.value = ''
  filterLabelId.value = ''
  labelResults.value = []
}

async function runLocalFullTextSearch() {
  const current = ++searchVersion
  const q = quickSearch.value.trim()
  if (!q) {
    resetSearch()
    return
  }
  fullTextSearching.value = true
  try {
    const results = await mail.searchLocalMessages({
      q,
      accountId: mail.selectedMailAccountId,
      hasAttachment: filterAttachments.value,
      unreadOnly: filterUnread.value
    })
    if (current !== searchVersion || q !== quickSearch.value.trim()) return
    filterLabelId.value = ''
    fullTextMode.value = true
    fullTextResults.value = results
    selectedIds.value = []
  } catch (err) {
    if (current === searchVersion) mail.showToast(err instanceof Error ? err.message : t('Full-text search failed', '全文搜索失败'), 'error')
  } finally {
    if (current === searchVersion) fullTextSearching.value = false
  }
}

const shouldQueryUnread = computed(() =>
  filterUnread.value
  && mail.selectedFolder.toUpperCase() === 'INBOX'
  && !filterLabelId.value
  && !fullTextMode.value
  && !quickSearch.value.trim()
)

async function loadUnreadInbox(refresh = false) {
  const current = ++unreadVersion
  const accountId = mail.selectedMailAccountId
  const folder = mail.selectedFolder
  if (!shouldQueryUnread.value) {
    unreadResults.value = null
    unreadLoading.value = false
    return
  }
  if (!refresh) unreadLoading.value = true
  try {
    const results = await mail.searchLocalMessages({
      q: 'in:inbox',
      accountId,
      hasAttachment: filterAttachments.value,
      unreadOnly: true,
      limit: 100
    })
    if (current !== unreadVersion || mail.selectedMailAccountId !== accountId || mail.selectedFolder !== folder || !shouldQueryUnread.value) return
    unreadResults.value = results
  } catch {
    // Fall back to locally loaded inbox messages if server search fails.
  } finally {
    if (current === unreadVersion) unreadLoading.value = false
  }
}

const sourceMessages = computed(() => {
  if (filterLabelId.value) return labelResults.value
  if (fullTextMode.value) return fullTextResults.value
  if (shouldQueryUnread.value && unreadResults.value && unreadResults.value.length > 0) {
    const byId = new Map<string, MessageSummary>()
    for (const m of unreadResults.value) byId.set(m.id, m)
    for (const m of mail.mailMessages) byId.set(m.id, m)
    return Array.from(byId.values()).sort((a, b) => b.receivedAt - a.receivedAt)
  }
  return mail.mailMessages
})

const pinnedSet = computed(() => new Set(mail.pinnedMessageIds))
const activeSnoozedCount = computed(() => {
  const now = Date.now()
  return Object.values(mail.snoozedMessages).filter(v => v > now).length
})
function isSnoozed(id: string): boolean {
  const until = mail.snoozedMessages[id]
  return Boolean(until && until > Date.now())
}

const filteredMessages = computed(() => {
  const rawQ = fullTextMode.value ? '' : quickSearch.value.trim()
  const parsed = rawQ ? parseMailSearchQuery(rawQ) : null
  const list = sourceMessages.value.filter((msg) => {
    const snoozed = isSnoozed(msg.id)
    if (filterSnoozed.value) {
      if (!snoozed) return false
    } else if (snoozed) {
      return false
    }
    if (filterUnread.value && !msg.unread) return false
    if (filterStarred.value && !msg.starred) return false
    if (filterAttachments.value && !(msg.attachmentNames && msg.attachmentNames.length > 0)) return false
    if (!parsed) return true
    const labels = messageLabels(msg.id).map(l => l.name)
    return matchesLocalMailSearch(msg, parsed, labels)
  })
  if (pinnedSet.value.size === 0 || list.length <= 1) return list
  const pinned: MessageSummary[] = []
  const regular: MessageSummary[] = []
  for (const item of list) {
    if (pinnedSet.value.has(item.id)) pinned.push(item)
    else regular.push(item)
  }
  return [...pinned, ...regular]
})

function normalizeThreadKey(msg: MessageSummary): string {
  const cleaned = (msg.subject || '')
    .trim()
    .replace(/^((re|fwd?|fw|回复|转发)\s*[:：]\s*)+/gi, '')
    .trim()
    .toLowerCase()
  return `${msg.accountId}|${cleaned || msg.id}`
}

const threadedGroups = computed(() => {
  const map = new Map<string, MessageSummary[]>()
  for (const msg of filteredMessages.value) {
    const key = normalizeThreadKey(msg)
    const bucket = map.get(key)
    if (bucket) bucket.push(msg)
    else map.set(key, [msg])
  }
  return Array.from(map.entries()).map(([key, items]) => ({
    key,
    latest: items[0],
    items,
    unreadCount: items.filter(i => i.unread).length
  }))
})

const selectedSet = computed(() => new Set(selectedIds.value))
const allVisibleSelected = computed(
  () => filteredMessages.value.length > 0 && filteredMessages.value.every(m => selectedSet.value.has(m.id))
)

watch(
  () => filteredMessages.value,
  (list) => {
    const valid = new Set(list.map(m => m.id))
    selectedIds.value = selectedIds.value.filter(id => valid.has(id))
  }
)

watch(
  [filterUnread, () => mail.selectedMailAccountId, () => mail.selectedFolder, filterAttachments, filterLabelId, fullTextMode, quickSearch],
  () => {
    if (shouldQueryUnread.value) {
      void loadUnreadInbox(unreadResults.value !== null)
    } else if (unreadResults.value !== null || unreadLoading.value) {
      unreadVersion++
      unreadResults.value = null
      unreadLoading.value = false
    }
  }
)

watch(() => mail.locationRevision, () => {
  if (filterLabelId.value) void onLabelFilterChange(filterLabelId.value)
  else if (fullTextMode.value || fullTextSearching.value) void runLocalFullTextSearch()
  else if (shouldQueryUnread.value) void loadUnreadInbox(true)
})

function toggleSelect(id: string) {
  if (selectedSet.value.has(id)) {
    selectedIds.value = selectedIds.value.filter(item => item !== id)
  } else {
    if (selectedIds.value.length >= 50) {
      mail.showToast(t('Select up to 50 messages at a time', '每次最多选择 50 封'), 'info')
      return
    }
    selectedIds.value = [...selectedIds.value, id]
  }
}

function toggleSelectAll() {
  if (allVisibleSelected.value) {
    selectedIds.value = []
  } else {
    selectedIds.value = filteredMessages.value.slice(0, 50).map(m => m.id)
  }
}

async function runBatch(action: BatchMailAction, folder?: string) {
  if (selectedIds.value.length === 0 || batchBusy.value) return
  showBatchMoveMenu.value = false
  batchBusy.value = true
  try {
    const ids = [...selectedIds.value]
    if (action === 'PERMANENT_DELETE') {
      const account = trashAccount.value
      if (!account || !ids.every(id => filteredMessages.value.some(m => m.id === id && m.inTrash && m.accountId === account.id))) {
        throw new Error(t('Only messages in the current trash folder can be selected', '只能选择当前垃圾箱内的邮件'))
      }
      if (!window.confirm(t(`Permanently delete ${ids.length} selected messages from ${account.email}? This cannot be undone.`, `从 ${account.email} 永久删除选中的 ${ids.length} 封邮件？此操作无法撤销。`))) return
    }
    const result = await mail.batchMail(ids, action, folder)
    const done = new Set(result.succeeded)
    selectedIds.value = selectedIds.value.filter(id => !done.has(id))
    if (action !== 'MARK_READ' && action !== 'MARK_UNREAD') {
      fullTextResults.value = fullTextResults.value.filter(m => !done.has(m.id))
      labelResults.value = labelResults.value.filter(m => !done.has(m.id))
      if (unreadResults.value) unreadResults.value = unreadResults.value.filter(m => !done.has(m.id))
    } else if (action === 'MARK_READ' && unreadResults.value) {
      unreadResults.value = unreadResults.value.filter(m => !done.has(m.id))
    }
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Batch action failed', '批量操作失败'), 'error')
  } finally {
    batchBusy.value = false
  }
}

async function onAccountChange(accountId: string) {
  resetSearch()
  const normalized = accountId || null
  if (normalized) {
    await mail.loadFolders(normalized).catch(() => {})
    await mail.loadMailList(normalized, 'INBOX')
  } else {
    await mail.loadMailList(null, 'INBOX')
  }
}

async function onFolderChange(folderPath: string) {
  resetSearch()
  await mail.loadMailList(mail.selectedMailAccountId, folderPath)
}

async function quickToggleSeen(msg: MessageSummary) {
  const markRead = msg.unread
  try {
    await mail.setMailSeen(msg.id, markRead)
    if (unreadResults.value) {
      unreadResults.value = markRead
        ? unreadResults.value.filter(m => m.id !== msg.id)
        : unreadResults.value.map(m => m.id === msg.id ? { ...m, unread: true } : m)
    }
    mail.showToast(markRead ? t('Marked as read', '已标为已读') : t('Marked as unread', '已标为未读'), 'info')
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Action failed', '操作失败'), 'error')
  }
}

async function quickToggleStar(msg: MessageSummary) {
  const next = !msg.starred
  try {
    await mail.setMailStarred(msg.id, next)
    if (unreadResults.value) {
      unreadResults.value = unreadResults.value.map(m => m.id === msg.id ? { ...m, starred: next } : m)
    }
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to update star', '星标更新失败'), 'error')
  }
}

async function quickTogglePin(msg: MessageSummary) {
  try {
    await mail.setMailPinned(msg.id, !pinnedSet.value.has(msg.id))
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to update pin', '置顶更新失败'), 'error')
  }
}

function quickSnooze(msg: MessageSummary) {
  snoozeTarget.value = msg
  const tomorrowMorning = new Date()
  tomorrowMorning.setDate(tomorrowMorning.getDate() + 1)
  tomorrowMorning.setHours(9, 0, 0, 0)
  customSnoozeAt.value = toDatetimeLocalValue(tomorrowMorning.getTime())
}

async function applySnooze(until: number | null) {
  const msg = snoozeTarget.value
  if (!msg || snoozeBusy.value) return
  if (until !== null && (!Number.isFinite(until) || until < Date.now() + 60_000)) {
    mail.showToast(t('Snooze time must be at least 1 minute in the future', '稍后提醒时间需晚于当前时间至少 1 分钟'), 'info')
    return
  }
  snoozeBusy.value = true
  try {
    await mail.setMailSnoozed(msg.id, until)
    snoozeTarget.value = null
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to update snooze', '设置稍后提醒失败'), 'error')
  } finally {
    snoozeBusy.value = false
  }
}

async function quickArchive(msg: MessageSummary) {
  if (msg.inTrash || isArchivedMail(msg)) return
  try {
    await mail.archiveMail(msg.id)
    if (unreadResults.value) unreadResults.value = unreadResults.value.filter(m => m.id !== msg.id)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to archive', '归档失败'), 'error')
  }
}

async function quickTrash(msg: MessageSummary) {
  if (msg.inTrash) return
  try {
    await mail.trashMail(msg.id)
    if (unreadResults.value) unreadResults.value = unreadResults.value.filter(m => m.id !== msg.id)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to move to trash', '移入垃圾箱失败'), 'error')
  }
}

async function quickSpam(msg: MessageSummary) {
  try {
    await mail.spamMail(msg.id)
    if (unreadResults.value) unreadResults.value = unreadResults.value.filter(m => m.id !== msg.id)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to mark as spam', '标记垃圾邮件失败'), 'error')
  }
}

function openRowContextMenu(e: MouseEvent, msg: MessageSummary) {
  e.preventDefault()
  focusedId.value = msg.id
  const menuW = 190
  const menuH = 260
  const x = Math.min(e.clientX, window.innerWidth - menuW - 8)
  const y = Math.min(e.clientY, window.innerHeight - menuH - 8)
  contextMenu.value = { x: Math.max(8, x), y: Math.max(8, y), msg }
}

function closeContextMenu() {
  contextMenu.value = null
  showSearchHelper.value = false
  showViewMenu.value = false
}

let hoverPrefetchTimer: ReturnType<typeof setTimeout> | null = null

function scheduleHoverPrefetch(messageId: string) {
  if (hoverPrefetchTimer) clearTimeout(hoverPrefetchTimer)
  hoverPrefetchTimer = setTimeout(() => {
    mail.prefetchMailDetail(messageId).catch(() => {})
  }, 120)
}

function cancelHoverPrefetch() {
  if (hoverPrefetchTimer) {
    clearTimeout(hoverPrefetchTimer)
    hoverPrefetchTimer = null
  }
}

function openMailRow(msg: MessageSummary) {
  cancelHoverPrefetch()
  focusedId.value = msg.id
  emit('openMessage', msg)
  mail.prefetchAdjacentMails(msg.id)
}

function runContextAction(action: 'open' | 'seen' | 'star' | 'pin' | 'snooze' | 'archive' | 'spam' | 'trash') {
  const target = contextMenu.value?.msg
  contextMenu.value = null
  if (!target) return
  if (action === 'open') openMailRow(target)
  else if (action === 'seen') quickToggleSeen(target)
  else if (action === 'star') quickToggleStar(target)
  else if (action === 'pin') quickTogglePin(target)
  else if (action === 'snooze') quickSnooze(target)
  else if (action === 'archive') quickArchive(target)
  else if (action === 'spam') quickSpam(target)
  else if (action === 'trash') quickTrash(target)
}

function isEditableTarget(el: EventTarget | null): boolean {
  if (!(el instanceof HTMLElement)) return false
  const tag = el.tagName
  return tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || el.isContentEditable
}

function onWindowKeydown(e: KeyboardEvent) {
  if (e.key === 'Escape') {
    if (snoozeTarget.value) {
      snoozeTarget.value = null
      return
    }
    if (showSearchHelper.value) {
      showSearchHelper.value = false
      return
    }
    if (showViewMenu.value) {
      showViewMenu.value = false
      return
    }
    if (contextMenu.value) {
      contextMenu.value = null
      return
    }
    if (showShortcutsModal.value) {
      showShortcutsModal.value = false
      return
    }
    if (selectedIds.value.length > 0) {
      selectedIds.value = []
      return
    }
    return
  }
  if (e.metaKey || e.ctrlKey || e.altKey || isEditableTarget(e.target)) return

  if (e.key === '?') {
    e.preventDefault()
    showShortcutsModal.value = !showShortcutsModal.value
    return
  }
  if (e.key === '/') {
    e.preventDefault()
    searchInputRef.value?.focus()
    return
  }
  if (e.shiftKey && e.key.toLowerCase() === 'r') {
    e.preventDefault()
    mail.loadMailList()
    return
  }
  const list = filteredMessages.value
  if (list.length === 0) return

  if (e.key === 'ArrowDown' || e.key === 'j') {
    e.preventDefault()
    const idx = list.findIndex(m => m.id === focusedId.value)
    const next = list[idx < 0 ? 0 : Math.min(idx + 1, list.length - 1)]
    focusedId.value = next.id
    scrollRowIntoView(next.id)
    if (props.splitPaneActive) openMailRow(next)
    return
  }
  if (e.key === 'ArrowUp' || e.key === 'k') {
    e.preventDefault()
    const idx = list.findIndex(m => m.id === focusedId.value)
    const prev = list[idx <= 0 ? 0 : idx - 1]
    focusedId.value = prev.id
    scrollRowIntoView(prev.id)
    if (props.splitPaneActive) openMailRow(prev)
    return
  }
  const active = list.find(m => m.id === focusedId.value)
  if (!active) return
  if (e.key === 'Enter') {
    e.preventDefault()
    emit('openMessage', active)
  } else if (e.key === 'e') {
    e.preventDefault()
    quickArchive(active)
  } else if (e.key === 's') {
    e.preventDefault()
    quickToggleStar(active)
  } else if (e.key === 'p') {
    e.preventDefault()
    quickTogglePin(active)
  } else if (e.key === 'b') {
    e.preventDefault()
    quickSnooze(active)
  } else if (e.key === 'u') {
    e.preventDefault()
    quickToggleSeen(active)
  } else if (e.key === 'Backspace' || e.key === 'Delete') {
    e.preventDefault()
    quickTrash(active)
  }
}

const unreadByAccount = computed(() => inboxCounts(mail.conversations, mail.mailMessages))

function toggleCompactDensity() {
  compactDensity.value = !compactDensity.value
  try {
    localStorage.setItem('mailisle_compact_list', compactDensity.value ? '1' : '0')
  } catch {}
}

onMounted(() => {
  try {
    compactDensity.value = localStorage.getItem('mailisle_compact_list') === '1'
  } catch {}
  if (mail.mailMessages.length === 0 && mail.accounts.length > 0) {
    mail.loadMailList(null, 'INBOX')
  }
  mail.refreshMessageTriageState()
  window.addEventListener('keydown', onWindowKeydown)
  window.addEventListener('click', closeContextMenu)
})

onBeforeUnmount(() => {
  window.removeEventListener('keydown', onWindowKeydown)
  window.removeEventListener('click', closeContextMenu)
})
</script>

<template>
  <div class="flex h-full min-h-0 flex-col bg-white">
    <!-- Controls -->
    <div class="space-y-2 border-b border-[#d4ded5] bg-[#f6f8f2] px-3.5 py-2.5 text-xs">
      <!-- Row 1: Mailbox / Folder + Refresh + View Options -->
      <div class="flex items-center gap-1.5">
        <select
          :value="mail.selectedMailAccountId || ''"
          class="min-w-0 flex-1 rounded-lg border border-[#b9cabd] bg-white px-2 py-1.5 text-xs text-[#142e2a]"
          @change="onAccountChange(($event.target as HTMLSelectElement).value)"
        >
          <option value="">
            {{ t('Unified Inbox', '统一收件箱') }}{{ unreadByAccount.total > 0 ? t(` · ${unreadByAccount.total} unread`, ` · ${unreadByAccount.total} 未读`) : '' }}
          </option>
          <option v-for="acc in mail.accounts" :key="acc.id" :value="acc.id">
            {{ acc.name }} ({{ acc.email }}){{ unreadByAccount.byAccount[acc.id] ? t(` · ${unreadByAccount.byAccount[acc.id]} unread`, ` · ${unreadByAccount.byAccount[acc.id]} 未读`) : '' }}
          </option>
        </select>

        <select
          v-if="mail.selectedMailAccountId && currentFolders.length > 0"
          :value="mail.selectedFolder"
          class="max-w-[132px] shrink-0 rounded-lg border border-[#b9cabd] bg-white px-2 py-1.5 text-xs text-[#142e2a]"
          @change="onFolderChange(($event.target as HTMLSelectElement).value)"
        >
          <option v-for="folder in currentFolders" :key="folder.path" :value="folder.path">
            {{ folder.name }} {{ folder.inTrash ? t('(Trash)', '(垃圾箱)') : '' }}
          </option>
        </select>

        <button
          v-if="trashAccount"
          type="button"
          :disabled="batchBusy"
          class="shrink-0 rounded-lg border border-[#e3c4b8] bg-white px-2 py-1.5 font-medium text-[#8a3a26] hover:bg-[#fdf5f2]"
          @click="emptyTrash"
        >
          {{ t('Empty', '清空') }}
        </button>

        <button
          type="button"
          class="shrink-0 rounded-lg border border-[#b9cabd] bg-white px-2 py-1.5 font-semibold text-[#145a46] hover:bg-[#e9f1e9]"
          :disabled="mail.loadingMail"
          :title="t('Refresh mail list (Shift+R)', '刷新邮件列表 (Shift+R)')"
          @click="mail.loadMailList()"
        >
          {{ mail.loadingMail ? '…' : '↻' }}
        </button>

        <div class="relative shrink-0">
          <button
            type="button"
            class="rounded-lg border px-2 py-1.5 font-semibold transition"
            :class="showViewMenu ? 'border-[#145a46] bg-[#e8f3ea] text-[#145a46]' : 'border-[#b9cabd] bg-white text-[#52635c] hover:bg-[#e9f1e9]'"
            :title="t('List & view options', '列表与视图选项')"
            @click.stop="showViewMenu = !showViewMenu; showSearchHelper = false"
          >
            ···
          </button>
          <div
            v-if="showViewMenu"
            class="absolute right-0 top-full z-30 mt-1 w-52 rounded-xl border border-[#c3d3c6] bg-white py-1.5 text-xs text-[#142e2a] shadow-xl"
            @click.stop
          >
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-1.5 text-left hover:bg-[#e8f3ea] disabled:opacity-50"
              :disabled="markingAllRead || mail.loadingMail"
              @click="showViewMenu = false; handleMarkAllRead()"
            >
              <span>{{ t('Mark all read', '当前视图全部已读') }}</span>
              <span v-if="unreadInCurrentView.length > 0" class="rounded-full bg-[#e8f3ea] px-1.5 text-[10px] font-bold text-[#145a46]">{{ unreadInCurrentView.length }}</span>
            </button>
            <div class="my-1 border-t border-[#e6ede7]" />
            <button
              type="button"
              class="hidden w-full items-center justify-between px-3 py-1.5 text-left hover:bg-[#e8f3ea] lg:flex"
              @click="showViewMenu = false; emit('toggleSplitPane')"
            >
              <span>{{ t('Split-Pane Reader', '分栏阅读模式') }}</span>
              <span v-if="splitPaneActive" class="font-bold text-[#145a46]">✓</span>
            </button>
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-1.5 text-left hover:bg-[#e8f3ea]"
              @click="showViewMenu = false; toggleCompactDensity()"
            >
              <span>{{ t('Compact List', '紧凑列表密度') }}</span>
              <span v-if="compactDensity" class="font-bold text-[#145a46]">✓</span>
            </button>
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-1.5 text-left hover:bg-[#e8f3ea]"
              @click="showViewMenu = false; threadMode = !threadMode"
            >
              <span>{{ t('Group by Thread', '按主题聚合') }}</span>
              <span v-if="threadMode" class="font-bold text-[#145a46]">✓</span>
            </button>
            <template v-if="mail.selectedMailAccountId">
              <div class="my-1 border-t border-[#e6ede7]" />
              <button
                type="button"
                class="flex w-full items-center justify-between px-3 py-1.5 text-left text-[#145a46] hover:bg-[#e8f3ea]"
                @click="showViewMenu = false; handleCreateFolder()"
              >
                <span>{{ t('+ New Folder…', '+ 新建服务器文件夹…') }}</span>
              </button>
              <button
                v-if="activeFolderObj && !activeFolderObj.role"
                type="button"
                class="flex w-full items-center justify-between px-3 py-1.5 text-left text-[#8a3a26] hover:bg-[#fdf5f2]"
                @click="showViewMenu = false; handleDeleteFolder()"
              >
                <span>{{ t('Delete Current Folder', '删除当前自定义文件夹') }}</span>
              </button>
            </template>
            <div class="my-1 border-t border-[#e6ede7]" />
            <button
              type="button"
              class="flex w-full items-center justify-between px-3 py-1.5 text-left hover:bg-[#e8f3ea]"
              @click="showViewMenu = false; showShortcutsModal = true"
            >
              <span>{{ t('Keyboard Shortcuts', '键盘快捷键') }}</span>
              <kbd class="rounded border border-[#c3d3c6] bg-[#f6f8f2] px-1 font-mono text-[10px] text-[#52635c]">?</kbd>
            </button>
          </div>
        </div>
      </div>

      <!-- Row 2: Search input + Operators -->
      <div class="relative flex items-center gap-1.5">
        <input
          ref="searchInputRef"
          v-model="quickSearch"
          type="search"
          :placeholder="t('Search mail (from:, filename:, newer_than:7d, -exclude)…', '搜索邮件（支持 from:、filename:、newer_than:7d、-排除）')"
          class="min-w-0 flex-1 rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-xs text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          @keyup.enter="runLocalFullTextSearch"
        >
        <button
          type="button"
          class="shrink-0 rounded-lg border border-[#b9cabd] bg-white px-2 py-1.5 font-medium text-[#52635c] hover:bg-[#e9f1e9]"
          :title="t('Insert search operators', '快捷插入搜索语法')"
          @click.stop="showSearchHelper = !showSearchHelper; showViewMenu = false"
        >
          {{ t('Filters ▾', '语法 ▾') }}
        </button>
        <button
          v-if="quickSearch.trim()"
          type="button"
          class="shrink-0 rounded-lg border border-[#145a46] bg-white px-2 py-1.5 font-semibold text-[#145a46] hover:bg-[#e8f3ea]"
          :disabled="fullTextSearching"
          @click="runLocalFullTextSearch"
        >
          {{ fullTextSearching ? '…' : t('Go', '搜') }}
        </button>
        <button
          v-if="quickSearch.trim()"
          type="button"
          class="shrink-0 rounded-lg border border-[#b9cabd] bg-white px-2 py-1.5 font-medium text-[#145a46] hover:bg-[#e8f3ea]"
          :title="t('Save current search as a synced Smart View', '将当前搜索条件收藏为跨端智能视图')"
          @click="handleSaveSmartView"
        >
          ★
        </button>
        <button
          v-if="fullTextMode"
          type="button"
          class="shrink-0 rounded-lg border border-[#c3d3c6] bg-white px-2 py-1.5 text-[#52635c] hover:bg-[#e9f1e9]"
          :title="t('Back to mail list', '返回邮件列表')"
          @click="resetSearch"
        >
          ✕
        </button>

        <div
          v-if="showSearchHelper"
          class="absolute right-0 top-full z-30 mt-1 w-64 rounded-xl border border-[#c3d3c6] bg-white p-1.5 text-xs shadow-xl"
          @click.stop
        >
          <div class="px-2 py-1 text-[10px] font-semibold uppercase tracking-wide text-[#52635c]">
            {{ t('Quick search operators', '常用搜索语法') }}
          </div>
          <button type="button" class="flex w-full items-center justify-between rounded-lg px-2 py-1.5 text-left hover:bg-[#f1f6f1]" @click="applySearchOperator('newer_than:7d', true)">
            <span>{{ t('Last 7 days', '近 7 天') }}</span>
            <code class="text-[10px] text-[#145a46]">newer_than:7d</code>
          </button>
          <button type="button" class="flex w-full items-center justify-between rounded-lg px-2 py-1.5 text-left hover:bg-[#f1f6f1]" @click="applySearchOperator('newer_than:30d', true)">
            <span>{{ t('Last 30 days', '近 30 天') }}</span>
            <code class="text-[10px] text-[#145a46]">newer_than:30d</code>
          </button>
          <button type="button" class="flex w-full items-center justify-between rounded-lg px-2 py-1.5 text-left hover:bg-[#f1f6f1]" @click="applySearchOperator('filename:pdf', true)">
            <span>{{ t('PDF attachments', 'PDF 附件') }}</span>
            <code class="text-[10px] text-[#145a46]">filename:pdf</code>
          </button>
          <button type="button" class="flex w-full items-center justify-between rounded-lg px-2 py-1.5 text-left hover:bg-[#f1f6f1]" @click="applySearchOperator('is:starred in:anywhere', true)">
            <span>{{ t('All starred mail', '全部星标邮件') }}</span>
            <code class="text-[10px] text-[#145a46]">is:starred</code>
          </button>
          <button type="button" class="flex w-full items-center justify-between rounded-lg px-2 py-1.5 text-left hover:bg-[#f1f6f1]" @click="applySearchOperator('in:anywhere', true)">
            <span>{{ t('All folders', '全部文件夹') }}</span>
            <code class="text-[10px] text-[#145a46]">in:anywhere</code>
          </button>
          <div class="my-1 border-t border-[#e6ede7]" />
          <button type="button" class="flex w-full items-center justify-between rounded-lg px-2 py-1.5 text-left hover:bg-[#f1f6f1]" @click="applySearchOperator('from:', false)">
            <span>{{ t('From sender', '指定发件人') }}</span>
            <code class="text-[10px] text-[#52635c]">from:</code>
          </button>
          <button type="button" class="flex w-full items-center justify-between rounded-lg px-2 py-1.5 text-left hover:bg-[#f1f6f1]" @click="applySearchOperator('-from:', false)">
            <span>{{ t('Exclude sender', '排除发件人') }}</span>
            <code class="text-[10px] text-[#52635c]">-from:</code>
          </button>
          <button type="button" class="flex w-full items-center justify-between rounded-lg px-2 py-1.5 text-left hover:bg-[#f1f6f1]" @click="applySearchOperator('after:', false)">
            <span>{{ t('After date', '晚于日期') }}</span>
            <code class="text-[10px] text-[#52635c]">after:YYYY-MM-DD</code>
          </button>
        </div>
      </div>

      <!-- Row 3: Compact Filter Chips -->
      <div class="flex flex-wrap items-center gap-1.5 text-[11px]">
        <button
          type="button"
          class="rounded-full border px-2.5 py-0.5 font-medium transition"
          :class="filterUnread ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#c3d3c6] bg-white text-[#52635c] hover:text-[#142e2a]'"
          @click="filterUnread = !filterUnread"
        >
          {{ t('Unread', '未读') }}
        </button>
        <button
          type="button"
          class="rounded-full border px-2.5 py-0.5 font-medium transition"
          :class="filterStarred ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#c3d3c6] bg-white text-[#52635c] hover:text-[#142e2a]'"
          @click="filterStarred = !filterStarred"
        >
          {{ t('Starred', '星标') }}
        </button>
        <button
          type="button"
          class="rounded-full border px-2.5 py-0.5 font-medium transition"
          :class="filterAttachments ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#c3d3c6] bg-white text-[#52635c] hover:text-[#142e2a]'"
          @click="filterAttachments = !filterAttachments"
        >
          {{ t('Attachments', '含附件') }}
        </button>
        <button
          type="button"
          class="rounded-full border px-2.5 py-0.5 font-medium transition"
          :class="fullTextMode && quickSearch.trim() === 'in:sent' ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#c3d3c6] bg-white text-[#52635c] hover:text-[#142e2a]'"
          @click="fullTextMode && quickSearch.trim() === 'in:sent' ? resetSearch() : openQuickView('in:sent')"
        >
          {{ t('Sent', '已发送') }}
        </button>
        <button
          v-if="activeSnoozedCount > 0 || filterSnoozed"
          type="button"
          class="rounded-full border px-2.5 py-0.5 font-medium transition"
          :class="filterSnoozed ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#c3d3c6] bg-white text-[#52635c] hover:text-[#142e2a]'"
          @click="filterSnoozed = !filterSnoozed"
        >
          {{ t(`⏰ Snoozed (${activeSnoozedCount})`, `⏰ 稍后 (${activeSnoozedCount})`) }}
        </button>
        <button
          v-if="threadMode"
          type="button"
          class="rounded-full border border-[#145a46] bg-[#e8f3ea] px-2.5 py-0.5 font-medium text-[#145a46]"
          @click="threadMode = false"
        >
          {{ t('Threads ×', '主题聚合 ×') }}
        </button>
        <select
          v-if="mail.labels.length > 0"
          :value="filterLabelId"
          class="rounded-full border border-[#c3d3c6] bg-white px-2 py-0.5 text-[11px] text-[#52635c]"
          @change="onLabelFilterChange(($event.target as HTMLSelectElement).value)"
        >
          <option value="">{{ t('Labels', '全部标签') }}</option>
          <option v-for="l in mail.labels" :key="l.id" :value="l.id">🏷 {{ l.name }}</option>
        </select>
      </div>
    </div>

    <!-- Synced Smart Views bar -->
    <div
      v-if="mail.savedSearches.length > 0"
      class="flex flex-wrap items-center gap-1.5 border-b border-[#e3ebe4] bg-[#fafcf9] px-4 py-1.5 text-[11px]"
    >
      <span class="font-semibold text-[#52635c]">{{ t('Smart Views:', '智能视图：') }}</span>
      <div
        v-for="sv in mail.savedSearches"
        :key="sv.id"
        class="inline-flex items-center overflow-hidden rounded-full border transition"
        :class="fullTextMode && quickSearch.trim() === sv.query ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#c3d3c6] bg-white text-[#142e2a] hover:bg-[#eef8f1]'"
      >
        <button
          type="button"
          class="px-2.5 py-0.5 font-medium"
          :title="sv.query"
          @click="fullTextMode && quickSearch.trim() === sv.query ? resetSearch() : openQuickView(sv.query)"
        >
          ★ {{ sv.name }}
        </button>
        <button
          type="button"
          class="px-1.5 py-0.5 opacity-65 hover:opacity-100"
          :title="t('Delete smart view', '删除智能视图')"
          @click.stop="handleDeleteSmartView(sv.id, sv.name)"
        >
          ×
        </button>
      </div>
    </div>

    <!-- Batch action toolbar -->
    <div
      v-if="selectedIds.length > 0"
      class="flex flex-wrap items-center gap-2 border-b border-[#bcd8c5] bg-[#e8f3ea] px-4 py-2 text-xs text-[#142e2a]"
    >
      <label class="inline-flex cursor-pointer items-center gap-1.5 font-semibold">
        <input type="checkbox" :checked="allVisibleSelected" @change="toggleSelectAll">
        {{ t(`${selectedIds.length} selected`, `已选 ${selectedIds.length} 封`) }}
      </label>
      <div class="flex flex-wrap items-center gap-1.5">
        <button
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 font-medium hover:bg-[#f6f8f2]"
          :disabled="batchBusy"
          @click="runBatch('MARK_READ')"
        >
          {{ t('Mark read', '标为已读') }}
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 font-medium hover:bg-[#f6f8f2]"
          :disabled="batchBusy"
          @click="runBatch('MARK_UNREAD')"
        >
          {{ t('Mark unread', '标为未读') }}
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 font-medium hover:bg-[#f6f8f2]"
          :disabled="batchBusy"
          @click="runBatch('ARCHIVE')"
        >
          {{ t('Archive', '归档') }}
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#e3c4b8] bg-white px-2.5 py-1 font-medium text-[#8a3a26] hover:bg-[#fdf5f2]"
          :disabled="batchBusy"
          @click="runBatch('SPAM')"
        >
          {{ t('Spam', '垃圾邮件') }}
        </button>
        <div v-if="mail.selectedMailAccountId && currentFolders.length > 0" class="relative">
          <button
            type="button"
            class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 font-medium hover:bg-[#f6f8f2]"
            :disabled="batchBusy"
            @click="showBatchMoveMenu = !showBatchMoveMenu"
          >
            {{ t('Move to ▾', '移动到 ▾') }}
          </button>
          <div
            v-if="showBatchMoveMenu"
            class="absolute left-0 z-20 mt-1 max-h-56 w-48 overflow-y-auto rounded-xl border border-[#d4ded5] bg-white py-1 shadow-lg"
          >
            <button
              v-for="folder in currentFolders"
              :key="folder.path"
              type="button"
              class="block w-full truncate px-3 py-1.5 text-left text-xs text-[#142e2a] hover:bg-[#e8f3ea]"
              :disabled="folder.path === mail.selectedFolder"
              @click="runBatch('MOVE', folder.path)"
            >
              {{ folder.name }}
            </button>
          </div>
        </div>
        <button
          type="button"
          class="rounded-lg border border-[#e3c4b8] bg-white px-2.5 py-1 font-medium text-[#8a3a26] hover:bg-[#fdf5f2]"
          :disabled="batchBusy"
          @click="runBatch(trashAccount ? 'PERMANENT_DELETE' : 'TRASH')"
        >
          {{ trashAccount ? t('Delete forever', '永久删除所选') : t('Trash', '移入垃圾箱') }}
        </button>
      </div>
      <button
        type="button"
        class="ml-auto text-[#52635c] hover:text-[#142e2a]"
        @click="selectedIds = []"
      >
        {{ t('Clear selection', '取消选择') }}
      </button>
    </div>

    <!-- Partial failure alerts -->
    <div
      v-if="mail.mailFailures.length > 0"
      class="border-b border-[#e3c4b8] bg-[#fdf5f2] px-4 py-2 text-xs text-[#8a3a26]"
    >
      <div v-for="fail in mail.mailFailures" :key="fail.accountId">
        <strong>{{ t(`${fail.accountName} failed to load:`, `${fail.accountName} 读取失败：`) }}</strong>{{ fail.message }}
      </div>
    </div>

    <!-- Drag-to-Organize Drop Target Bar -->
    <div
      v-if="draggingIds.length > 0"
      class="flex flex-wrap items-center gap-2 border-b-2 border-dashed border-[#145a46] bg-[#eef8f1] px-4 py-2 text-xs text-[#142e2a]"
    >
      <span class="font-semibold text-[#145a46]">
        {{ t(`Drop ${draggingIds.length} email(s) onto:`, `拖放 ${draggingIds.length} 封邮件到：`) }}
      </span>
      <div
        class="rounded-lg border px-2.5 py-1 font-medium transition"
        :class="activeDropTarget === 'archive' ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#b9cabd] bg-white text-[#142e2a]'"
        @dragover.prevent="activeDropTarget = 'archive'"
        @dragleave="activeDropTarget === 'archive' && (activeDropTarget = null)"
        @drop.prevent="handleDropAction('ARCHIVE')"
      >
        {{ t('📥 Archive', '📥 归档') }}
      </div>
      <div
        class="rounded-lg border px-2.5 py-1 font-medium transition"
        :class="activeDropTarget === 'read' ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#b9cabd] bg-white text-[#142e2a]'"
        @dragover.prevent="activeDropTarget = 'read'"
        @dragleave="activeDropTarget === 'read' && (activeDropTarget = null)"
        @drop.prevent="handleDropAction('MARK_READ')"
      >
        {{ t('✓ Mark read', '✓ 标为已读') }}
      </div>
      <div
        class="rounded-lg border px-2.5 py-1 font-medium transition"
        :class="activeDropTarget === 'trash' ? 'border-[#a83824] bg-[#a83824] text-white' : 'border-[#e3c4b8] bg-white text-[#8a3a26]'"
        @dragover.prevent="activeDropTarget = 'trash'"
        @dragleave="activeDropTarget === 'trash' && (activeDropTarget = null)"
        @drop.prevent="handleDropAction('TRASH')"
      >
        {{ t('🗑 Trash', '🗑 垃圾箱') }}
      </div>
      <div
        v-for="folder in currentFolders.filter(f => f.path !== mail.selectedFolder).slice(0, 6)"
        :key="`drop-folder-${folder.path}`"
        class="rounded-lg border px-2.5 py-1 font-medium transition"
        :class="activeDropTarget === `folder:${folder.path}` ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#b9cabd] bg-white text-[#142e2a]'"
        @dragover.prevent="activeDropTarget = `folder:${folder.path}`"
        @dragleave="activeDropTarget === `folder:${folder.path}` && (activeDropTarget = null)"
        @drop.prevent="handleDropAction('MOVE', folder.path)"
      >
        📁 {{ folder.name }}
      </div>
      <div
        v-for="lbl in mail.labels.slice(0, 6)"
        :key="`drop-label-${lbl.id}`"
        class="inline-flex items-center gap-1 rounded-full border px-2.5 py-1 font-medium transition"
        :class="activeDropTarget === `label:${lbl.id}` ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#c3d3c6] bg-white text-[#142e2a]'"
        @dragover.prevent="activeDropTarget = `label:${lbl.id}`"
        @dragleave="activeDropTarget === `label:${lbl.id}` && (activeDropTarget = null)"
        @drop.prevent="handleDropAction('LABEL', lbl.id)"
      >
        <span class="h-2 w-2 rounded-full" :style="{ backgroundColor: lbl.color }" />
        <span>{{ lbl.name }}</span>
      </div>
    </div>

    <!-- Messages list -->
    <div ref="listContainerRef" class="min-h-0 flex-1 overflow-y-auto divide-y divide-[#e6ede7]">
      <div v-if="(mail.loadingMail && mail.mailMessages.length === 0) || (unreadLoading && unreadResults === null)" class="py-16 text-center text-sm text-[#52635c]">
        {{ t('Loading messages…', '正在加载邮件列表…') }}
      </div>

      <div v-else-if="filteredMessages.length === 0" class="py-16 text-center text-sm text-[#52635c]">
        {{ shouldQueryUnread
          ? (activeSnoozedCount > 0 ? t('No other unread messages in Inbox. Some unread messages may be in Snoozed.', '收件箱没有其他未读邮件，部分未读可能在「稍后提醒」中。') : t('No unread messages in Inbox.', '当前收件箱没有未读邮件。'))
          : t('No messages match the current filters in this folder.', '当前文件夹下没有符合筛选条件的邮件。') }}
      </div>

      <template v-else-if="threadMode">
        <div v-for="group in threadedGroups" :key="group.key" class="divide-y divide-[#edf2ee]">
          <div class="flex items-start gap-2.5 px-4 py-3 transition hover:bg-[#f6f8f2]">
            <input
              type="checkbox"
              class="mt-1 h-4 w-4 shrink-0 cursor-pointer accent-[#145a46]"
              :checked="selectedSet.has(group.latest.id)"
              @change="toggleSelect(group.latest.id)"
            >
            <button
              type="button"
              class="flex min-w-0 flex-1 items-start justify-between gap-3 text-left"
              @click="group.items.length > 1 ? (expandedThreads[group.key] = !expandedThreads[group.key]) : emit('openMessage', group.latest)"
            >
              <div class="min-w-0 flex-1">
                <div class="flex items-center gap-2">
                  <span v-if="group.unreadCount > 0" class="h-2 w-2 shrink-0 rounded-full bg-[#a84b34]" />
                  <span class="truncate text-sm text-[#142e2a]" :class="group.unreadCount > 0 ? 'font-bold' : 'font-medium'">
                    {{ group.latest.subject || t('(No subject)', '(无主题)') }}
                  </span>
                  <span
                    v-if="group.items.length > 1"
                    class="rounded-full bg-[#e8f3ea] px-1.5 py-0.5 text-[10px] font-bold text-[#145a46]"
                  >
                    {{ t(`${group.items.length} msgs`, `${group.items.length} 封`) }} {{ expandedThreads[group.key] ? '▴' : '▾' }}
                  </span>
                </div>
                <div class="mt-0.5 truncate text-xs text-[#52635c]">
                  {{ formatAddress(group.latest.from) }} · {{ group.latest.accountName }}
                </div>
              </div>
              <div class="shrink-0 text-xs text-[#52635c]">
                {{ formatMailTime(group.latest.receivedAt) }}
              </div>
            </button>
          </div>
          <div v-if="group.items.length > 1 && expandedThreads[group.key]" class="bg-[#f6f8f2] pl-10">
            <button
              v-for="sub in group.items"
              :key="sub.id"
              type="button"
              class="flex w-full items-center justify-between gap-3 border-t border-[#e6ede7] px-4 py-2 text-left text-xs hover:bg-white"
              @click="emit('openMessage', sub)"
            >
              <span class="truncate text-[#142e2a]" :class="sub.unread ? 'font-bold' : ''">
                {{ formatAddress(sub.from) }} — {{ sub.subject || t('(No subject)', '(无主题)') }}
              </span>
              <span class="shrink-0 text-[11px] text-[#52635c]">{{ formatMailTime(sub.receivedAt) }}</span>
            </button>
          </div>
        </div>
      </template>

      <div
        v-for="msg in (threadMode ? [] : filteredMessages)"
        :key="msg.id"
        :data-msg-id="msg.id"
        draggable="true"
        class="group flex items-start gap-2.5 px-4 transition hover:bg-[#f6f8f2]"
        :class="[
          compactDensity ? 'py-2' : 'py-3',
          selectedSet.has(msg.id) ? 'bg-[#eff7f1]' : '',
          props.selectedMessageId === msg.id ? 'border-l-2 border-l-[#145a46] bg-[#e8f3ea]' : '',
          focusedId === msg.id && props.selectedMessageId !== msg.id ? 'ring-1 ring-inset ring-[#145a46]/40 bg-[#f1f7f3]' : '',
          draggingIds.includes(msg.id) ? 'opacity-50' : ''
        ]"
        @dragstart="onRowDragStart($event, msg)"
        @dragend="onRowDragEnd"
        @mouseenter="scheduleHoverPrefetch(msg.id)"
        @mouseleave="cancelHoverPrefetch()"
        @contextmenu="openRowContextMenu($event, msg)"
      >
        <input
          type="checkbox"
          class="mt-1 h-4 w-4 shrink-0 cursor-pointer accent-[#145a46]"
          :checked="selectedSet.has(msg.id)"
          @change="toggleSelect(msg.id)"
        >
        <button
          type="button"
          class="flex min-w-0 flex-1 items-start justify-between gap-3 text-left"
          @click="openMailRow(msg)"
        >
          <div class="min-w-0 flex-1">
            <div class="flex items-center gap-2">
              <span v-if="msg.unread" class="h-2 w-2 shrink-0 rounded-full bg-[#a84b34]" />
              <span class="truncate text-sm text-[#142e2a]" :class="msg.unread ? 'font-bold' : 'font-medium'">
                {{ msg.subject || t('(No subject)', '(无主题)') }}
              </span>
              <span v-if="pinnedSet.has(msg.id)" class="text-xs text-[#145a46]" :title="t('Pinned', '已置顶')">📌</span>
              <span v-if="msg.starred" class="text-xs text-[#b57c16]">★</span>
              <span v-if="msg.attachmentNames?.length" class="text-[11px] text-[#52635c]">📎</span>
              <span
                v-for="lbl in messageLabels(msg.id)"
                :key="lbl.name"
                class="shrink-0 rounded-full px-1.5 py-0.5 text-[10px] font-semibold text-white"
                :style="{ backgroundColor: lbl.color }"
              >
                {{ lbl.name }}
              </span>
              <span v-if="msg.inTrash" class="rounded bg-[#f3dfd3] px-1.5 py-0.5 text-[10px] text-[#8a3a26]">{{ t('Trash', '垃圾箱') }}</span>
            </div>
            <div class="mt-0.5 truncate text-xs text-[#52635c]">
              {{ formatAddress(msg.from) }} · {{ msg.accountName }}
            </div>
            <div
              v-if="msg.snippet"
              class="mt-0.5 text-xs text-[#6e7e77]"
              :class="compactDensity ? 'truncate' : 'line-clamp-2'"
            >
              {{ msg.snippet }}
            </div>
          </div>
          <div class="shrink-0 text-xs text-[#52635c] group-hover:hidden">
            {{ formatMailTime(msg.receivedAt) }}
          </div>
        </button>
        <!-- Hover Quick Actions -->
        <div class="hidden shrink-0 items-center gap-1 rounded-lg border border-[#d4ded5] bg-white px-1 py-0.5 shadow-sm group-hover:flex">
          <button
            type="button"
            class="rounded px-1.5 py-0.5 text-[11px] text-[#145a46] hover:bg-[#e8f3ea]"
            :title="msg.unread ? t('Mark as read (U)', '标为已读 (U)') : t('Mark as unread (U)', '标为未读 (U)')"
            @click.stop="quickToggleSeen(msg)"
          >
            {{ msg.unread ? t('Read', '已读') : t('Unread', '未读') }}
          </button>
          <button
            type="button"
            class="rounded px-1.5 py-0.5 text-[11px] text-[#805638] hover:bg-[#fdf5e8]"
            :title="msg.starred ? t('Remove star (S)', '取消星标 (S)') : t('Add star (S)', '添加星标 (S)')"
            @click.stop="quickToggleStar(msg)"
          >
            {{ msg.starred ? '★' : '☆' }}
          </button>
          <button
            type="button"
            class="rounded px-1.5 py-0.5 text-[11px] text-[#145a46] hover:bg-[#e8f3ea]"
            :title="pinnedSet.has(msg.id) ? t('Unpin (P)', '取消置顶 (P)') : t('Pin (P)', '置顶 (P)')"
            @click.stop="quickTogglePin(msg)"
          >
            📌
          </button>
          <button
            v-if="!msg.inTrash"
            type="button"
            class="rounded px-1.5 py-0.5 text-[11px] text-[#142e2a] hover:bg-[#e9f1e9]"
            :title="t('Archive (E)', '归档 (E)')"
            @click.stop="quickArchive(msg)"
          >
            {{ t('Archive', '归档') }}
          </button>
          <button
            v-if="!msg.inTrash"
            type="button"
            class="rounded px-1.5 py-0.5 text-[11px] text-[#8a3a26] hover:bg-[#fdf5f2]"
            :title="t('Move to trash (Delete)', '移入垃圾箱 (Delete)')"
            @click.stop="quickTrash(msg)"
          >
            {{ t('Trash', '删除') }}
          </button>
        </div>
      </div>
    </div>

    <!-- Right-Click Context Menu -->
    <div
      v-if="contextMenu"
      class="fixed z-50 w-44 rounded-xl border border-[#d4ded5] bg-white py-1 text-xs text-[#142e2a] shadow-xl"
      :style="{ left: `${contextMenu.x}px`, top: `${contextMenu.y}px` }"
      @click.stop
    >
      <button type="button" class="flex w-full items-center justify-between px-3 py-1.5 hover:bg-[#e8f3ea]" @click="runContextAction('open')">
        <span>{{ t('Open message', '打开邮件') }}</span><span class="text-[10px] text-[#52635c]">Enter</span>
      </button>
      <button type="button" class="flex w-full items-center justify-between px-3 py-1.5 hover:bg-[#e8f3ea]" @click="runContextAction('seen')">
        <span>{{ contextMenu.msg.unread ? t('Mark as read', '标为已读') : t('Mark as unread', '标为未读') }}</span><span class="text-[10px] text-[#52635c]">U</span>
      </button>
      <button type="button" class="flex w-full items-center justify-between px-3 py-1.5 hover:bg-[#e8f3ea]" @click="runContextAction('star')">
        <span>{{ contextMenu.msg.starred ? t('Remove star', '取消星标') : t('Add star', '添加星标') }}</span><span class="text-[10px] text-[#52635c]">S</span>
      </button>
      <button type="button" class="flex w-full items-center justify-between px-3 py-1.5 hover:bg-[#e8f3ea]" @click="runContextAction('pin')">
        <span>{{ pinnedSet.has(contextMenu.msg.id) ? t('Unpin', '取消置顶') : t('Pin message', '置顶邮件') }}</span><span class="text-[10px] text-[#52635c]">P</span>
      </button>
      <button type="button" class="flex w-full items-center justify-between px-3 py-1.5 hover:bg-[#e8f3ea]" @click="runContextAction('snooze')">
        <span>{{ isSnoozed(contextMenu.msg.id) ? t('Cancel snooze', '取消稍后提醒') : t('Snooze…', '稍后提醒…') }}</span><span class="text-[10px] text-[#52635c]">B</span>
      </button>
      <button v-if="!contextMenu.msg.inTrash && !isArchivedMail(contextMenu.msg)" type="button" class="flex w-full items-center justify-between px-3 py-1.5 hover:bg-[#e8f3ea]" @click="runContextAction('archive')">
        <span>{{ t('Archive', '归档') }}</span><span class="text-[10px] text-[#52635c]">E</span>
      </button>
      <div class="my-1 border-t border-[#e6ede7]" />
      <button v-if="!contextMenu.msg.inTrash" type="button" class="flex w-full items-center justify-between px-3 py-1.5 hover:bg-[#fdf5f2] text-[#8a3a26]" @click="runContextAction('spam')">
        <span>{{ t('Mark as spam', '标记为垃圾邮件') }}</span>
      </button>
      <button v-if="!contextMenu.msg.inTrash" type="button" class="flex w-full items-center justify-between px-3 py-1.5 hover:bg-[#fdf5f2] text-[#8a3a26]" @click="runContextAction('trash')">
        <span>{{ t('Move to trash', '移入垃圾箱') }}</span><span class="text-[10px]">⌫</span>
      </button>
    </div>

    <!-- Timezone-Aware Snooze Modal -->
    <div
      v-if="snoozeTarget"
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/40 p-4"
      @click.self="snoozeTarget = null"
    >
      <div class="w-full max-w-sm rounded-2xl border border-[#d4ded5] bg-white p-5 text-xs shadow-2xl">
        <div class="flex items-start justify-between gap-2 border-b border-[#e6ede7] pb-3">
          <div class="min-w-0">
            <h3 class="text-sm font-bold text-[#142e2a]">
              {{ t('Snooze until…', '稍后提醒 (Snooze)') }}
            </h3>
            <p class="mt-0.5 truncate text-[11px] text-[#52635c]">
              {{ snoozeTarget.subject || t('(No subject)', '(无主题)') }}
            </p>
          </div>
          <span class="shrink-0 rounded-full bg-[#e8f3ea] px-2 py-0.5 font-mono text-[10px] font-semibold text-[#145a46]">
            {{ localTimezoneLabel() }}
          </span>
        </div>
        <div class="mt-3 space-y-1.5">
          <button
            v-for="preset in snoozePresets()"
            :key="preset.label"
            type="button"
            class="flex w-full items-center justify-between rounded-xl border border-[#e6ede7] bg-[#fafcf9] px-3 py-2 text-left transition hover:border-[#145a46] hover:bg-[#eef8f1]"
            :disabled="snoozeBusy"
            @click="applySnooze(preset.at)"
          >
            <span class="font-semibold text-[#142e2a]">{{ preset.label }}</span>
            <span class="font-mono text-[11px] text-[#52635c]">{{ formatDateTimeWithTz(preset.at) }}</span>
          </button>
        </div>
        <div class="mt-3 border-t border-[#e6ede7] pt-3">
          <label class="block text-[11px] font-semibold text-[#52635c]">
            {{ t(`Custom date & time (${localTimezoneLabel()})`, `自定义提醒时间（${localTimezoneLabel()}）`) }}
          </label>
          <div class="mt-1.5 flex gap-2">
            <input
              v-model="customSnoozeAt"
              type="datetime-local"
              class="min-w-0 flex-1 rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-xs text-[#142e2a]"
            >
            <button
              type="button"
              class="rounded-lg bg-[#145a46] px-3 py-1.5 font-semibold text-white hover:bg-[#104b3b] disabled:opacity-50"
              :disabled="snoozeBusy || !customSnoozeAt"
              @click="applySnooze(new Date(customSnoozeAt).getTime())"
            >
              {{ t('Set', '确定') }}
            </button>
          </div>
        </div>
        <div class="mt-3 flex items-center justify-between border-t border-[#e6ede7] pt-3">
          <button
            v-if="isSnoozed(snoozeTarget.id)"
            type="button"
            class="rounded-lg border border-[#e3c4b8] bg-[#fdf5f2] px-2.5 py-1.5 font-semibold text-[#8a3a26] hover:bg-[#f9e5de]"
            :disabled="snoozeBusy"
            @click="applySnooze(null)"
          >
            {{ t('Unsnooze now', '取消提醒并恢复') }}
          </button>
          <button
            type="button"
            class="ml-auto rounded-lg border border-[#c3d3c6] bg-white px-3 py-1.5 text-[#52635c] hover:bg-[#e9f1e9]"
            @click="snoozeTarget = null"
          >
            {{ t('Cancel', '取消') }}
          </button>
        </div>
      </div>
    </div>

    <!-- Shortcuts Cheat Sheet Modal -->
    <div
      v-if="showShortcutsModal"
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/40 p-4"
      @click.self="showShortcutsModal = false"
    >
      <div class="w-full max-w-md rounded-2xl border border-[#d4ded5] bg-white p-5 shadow-2xl">
        <div class="mb-3 flex items-center justify-between">
          <h3 class="text-base font-bold text-[#142e2a]">{{ t('Keyboard Shortcuts', '键盘快捷键') }}</h3>
          <button
            type="button"
            class="rounded-lg border border-[#c3d3c6] px-2.5 py-1 text-xs text-[#52635c] hover:bg-[#e9f1e9]"
            @click="showShortcutsModal = false"
          >
            {{ t('Close', '关闭') }}
          </button>
        </div>
        <div class="space-y-2 text-xs text-[#142e2a]">
          <div class="flex items-center justify-between py-1"><span>{{ t('Next / previous message', '下一封 / 上一封邮件') }}</span><span class="font-mono font-semibold text-[#145a46]">{{ t('↓ / ↑ or J / K', '↓ / ↑ 或 J / K') }}</span></div>
          <div class="flex items-center justify-between py-1"><span>{{ t('Open selected message', '打开选中邮件') }}</span><span class="font-mono font-semibold text-[#145a46]">Enter</span></div>
          <div class="flex items-center justify-between py-1"><span>{{ t('Archive selected message', '归档选中邮件') }}</span><span class="font-mono font-semibold text-[#145a46]">E</span></div>
          <div class="flex items-center justify-between py-1"><span>{{ t('Star / unstar', '添加 / 取消星标') }}</span><span class="font-mono font-semibold text-[#145a46]">S</span></div>
          <div class="flex items-center justify-between py-1"><span>{{ t('Mark read / unread', '标记已读 / 未读') }}</span><span class="font-mono font-semibold text-[#145a46]">U</span></div>
          <div class="flex items-center justify-between py-1"><span>{{ t('Move to trash', '移入垃圾箱') }}</span><span class="font-mono font-semibold text-[#145a46]">Backspace / Delete</span></div>
          <div class="flex items-center justify-between py-1"><span>{{ t('Focus search', '聚焦搜索框') }}</span><span class="font-mono font-semibold text-[#145a46]">{{ t('/ or ⌘K', '/ 或 ⌘K') }}</span></div>
          <div class="flex items-center justify-between py-1"><span>{{ t('Refresh list', '刷新列表') }}</span><span class="font-mono font-semibold text-[#145a46]">Shift + R</span></div>
          <div class="flex items-center justify-between py-1"><span>{{ t('Toggle this panel', '打开 / 关闭此面板') }}</span><span class="font-mono font-semibold text-[#145a46]">?</span></div>
        </div>
      </div>
    </div>
  </div>
</template>
