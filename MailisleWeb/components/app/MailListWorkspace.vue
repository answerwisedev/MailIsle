<script setup lang="ts">
import { useMailStore } from '~/stores/mail'
import type { BatchMailAction, MessageSummary } from '~/types/mailisle'
import { formatAddress, formatMailTime } from '~/utils/format'

const emit = defineEmits<{
  openMessage: [summary: MessageSummary]
}>()

const mail = useMailStore()

const filterUnread = ref(false)
const filterStarred = ref(false)
const filterAttachments = ref(false)
const threadMode = ref(false)
const expandedThreads = ref<Record<string, boolean>>({})
const quickSearch = ref('')
const fullTextMode = ref(false)
const fullTextSearching = ref(false)
const fullTextResults = ref<MessageSummary[]>([])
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
    labelResults.value = await mail.getMessagesForLabel(id)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : '加载标签邮件失败', 'error')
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
    mail.showToast('当前列表没有未读邮件', 'info')
    return
  }
  if (targets.length > 3 && !window.confirm(`确认将当前列表中的 ${targets.length} 封未读邮件全部标为已读？`)) {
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
    mail.showToast('已全部标为已读', 'success')
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : '全部标为已读失败', 'error')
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

async function handleCreateFolder() {
  if (!mail.selectedMailAccountId) return
  const name = window.prompt('请输入新建文件夹名称：')
  if (!name || !name.trim()) return
  try {
    await mail.createAccountFolder(mail.selectedMailAccountId, name.trim())
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : '新建文件夹失败', 'error')
  }
}

async function handleDeleteFolder() {
  if (!mail.selectedMailAccountId || !activeFolderObj.value) return
  if (activeFolderObj.value.role) {
    mail.showToast('系统文件夹不允许删除', 'info')
    return
  }
  if (!window.confirm(`确认删除自定义文件夹「${activeFolderObj.value.name}」？`)) return
  try {
    await mail.deleteAccountFolder(mail.selectedMailAccountId, activeFolderObj.value.path)
    await mail.loadMailList(mail.selectedMailAccountId, 'INBOX')
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : '删除文件夹失败', 'error')
  }
}

async function runLocalFullTextSearch() {
  const q = quickSearch.value.trim()
  if (!q) {
    fullTextMode.value = false
    fullTextResults.value = []
    return
  }
  fullTextMode.value = true
  fullTextSearching.value = true
  try {
    fullTextResults.value = await mail.searchLocalMessages({
      q,
      accountId: mail.selectedMailAccountId,
      hasAttachment: filterAttachments.value,
      unreadOnly: filterUnread.value
    })
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : '全文搜索失败', 'error')
  } finally {
    fullTextSearching.value = false
  }
}

const sourceMessages = computed(() =>
  filterLabelId.value ? labelResults.value : fullTextMode.value ? fullTextResults.value : mail.mailMessages
)

const filteredMessages = computed(() => {
  const q = fullTextMode.value ? '' : quickSearch.value.trim().toLowerCase()
  return sourceMessages.value.filter((msg) => {
    if (filterUnread.value && !msg.unread) return false
    if (filterStarred.value && !msg.starred) return false
    if (filterAttachments.value && !(msg.attachmentNames && msg.attachmentNames.length > 0)) return false
    if (!q) return true
    const haystack = [
      msg.subject,
      msg.from?.name,
      msg.from?.email,
      ...(msg.to || []).map(a => `${a.name} ${a.email}`),
      ...(msg.cc || []).map(a => `${a.name} ${a.email}`)
    ]
      .join(' ')
      .toLowerCase()
    return haystack.includes(q)
  })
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
  () => mail.mailMessages,
  (list) => {
    const valid = new Set(list.map(m => m.id))
    selectedIds.value = selectedIds.value.filter(id => valid.has(id))
  }
)

function toggleSelect(id: string) {
  if (selectedSet.value.has(id)) {
    selectedIds.value = selectedIds.value.filter(item => item !== id)
  } else {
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
    await mail.batchMail(selectedIds.value, action, folder)
    selectedIds.value = []
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : '批量操作失败', 'error')
  } finally {
    batchBusy.value = false
  }
}

async function onAccountChange(accountId: string) {
  selectedIds.value = []
  const normalized = accountId || null
  if (normalized) {
    await mail.loadFolders(normalized).catch(() => {})
    await mail.loadMailList(normalized, 'INBOX')
  } else {
    await mail.loadMailList(null, 'INBOX')
  }
}

async function onFolderChange(folderPath: string) {
  selectedIds.value = []
  await mail.loadMailList(mail.selectedMailAccountId, folderPath)
}

onMounted(() => {
  if (mail.mailMessages.length === 0 && mail.accounts.length > 0) {
    mail.loadMailList(null, 'INBOX')
  }
})
</script>

<template>
  <div class="flex h-full min-h-0 flex-col bg-white">
    <!-- Controls -->
    <div class="flex flex-wrap items-center gap-2 border-b border-[#d4ded5] bg-[#f6f8f2] px-4 py-3 text-xs">
      <select
        :value="mail.selectedMailAccountId || ''"
        class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-xs text-[#142e2a]"
        @change="onAccountChange(($event.target as HTMLSelectElement).value)"
      >
        <option value="">全部邮箱（统一收件箱）</option>
        <option v-for="acc in mail.accounts" :key="acc.id" :value="acc.id">
          {{ acc.name }} ({{ acc.email }})
        </option>
      </select>

      <select
        v-if="mail.selectedMailAccountId && currentFolders.length > 0"
        :value="mail.selectedFolder"
        class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-xs text-[#142e2a]"
        @change="onFolderChange(($event.target as HTMLSelectElement).value)"
      >
        <option v-for="folder in currentFolders" :key="folder.path" :value="folder.path">
          {{ folder.name }} {{ folder.inTrash ? '(垃圾箱)' : '' }}
        </option>
      </select>

      <button
        v-if="mail.selectedMailAccountId"
        type="button"
        class="rounded-lg border border-[#b9cabd] bg-white px-2 py-1.5 font-medium text-[#145a46] hover:bg-[#e9f1e9]"
        title="新建服务器文件夹"
        @click="handleCreateFolder"
      >
        + 文件夹
      </button>
      <button
        v-if="mail.selectedMailAccountId && activeFolderObj && !activeFolderObj.role"
        type="button"
        class="rounded-lg border border-[#e3c4b8] bg-white px-2 py-1.5 font-medium text-[#8a3a26] hover:bg-[#fdf5f2]"
        title="删除当前自定义文件夹"
        @click="handleDeleteFolder"
      >
        删文件夹
      </button>

      <select
        v-if="mail.labels.length > 0"
        :value="filterLabelId"
        class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-xs text-[#142e2a]"
        @change="onLabelFilterChange(($event.target as HTMLSelectElement).value)"
      >
        <option value="">全部标签</option>
        <option v-for="l in mail.labels" :key="l.id" :value="l.id">🏷 {{ l.name }}</option>
      </select>

      <button
        type="button"
        class="rounded-lg border px-2.5 py-1.5 font-medium"
        :class="filterUnread ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#b9cabd] bg-white text-[#142e2a]'"
        @click="filterUnread = !filterUnread"
      >
        仅未读
      </button>

      <button
        type="button"
        class="rounded-lg border px-2.5 py-1.5 font-medium"
        :class="filterStarred ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#b9cabd] bg-white text-[#142e2a]'"
        @click="filterStarred = !filterStarred"
      >
        仅收藏
      </button>

      <button
        type="button"
        class="rounded-lg border px-2.5 py-1.5 font-medium"
        :class="filterAttachments ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#b9cabd] bg-white text-[#142e2a]'"
        @click="filterAttachments = !filterAttachments"
      >
        含附件
      </button>

      <button
        type="button"
        class="rounded-lg border px-2.5 py-1.5 font-medium"
        :class="threadMode ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#b9cabd] bg-white text-[#142e2a]'"
        @click="threadMode = !threadMode"
      >
        按主题聚合
      </button>

      <input
        v-model="quickSearch"
        type="search"
        placeholder="筛选或回车全文搜索（支持 from: / has:attachment / is:unread）"
        class="min-w-[12rem] flex-1 rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-xs text-[#142e2a] focus:border-[#145a46] focus:outline-none"
        @keyup.enter="runLocalFullTextSearch"
      >

      <button
        v-if="quickSearch.trim()"
        type="button"
        class="rounded-lg border border-[#145a46] bg-white px-2.5 py-1.5 font-semibold text-[#145a46] hover:bg-[#e8f3ea]"
        :disabled="fullTextSearching"
        @click="runLocalFullTextSearch"
      >
        {{ fullTextSearching ? '搜索中…' : '全文搜' }}
      </button>
      <button
        v-if="fullTextMode"
        type="button"
        class="rounded-lg border border-[#c3d3c6] bg-white px-2 py-1.5 text-[#52635c]"
        @click="fullTextMode = false; fullTextResults = []"
      >
        返回列表
      </button>

      <button
        type="button"
        class="rounded-lg border border-[#b9cabd] bg-white px-3 py-1.5 font-semibold text-[#145a46] hover:bg-[#e9f1e9] disabled:opacity-50"
        :disabled="markingAllRead || mail.loadingMail"
        title="将当前视图未读邮件一键标为已读"
        @click="handleMarkAllRead"
      >
        {{ markingAllRead ? '处理中…' : unreadInCurrentView.length > 0 ? `全部已读 (${unreadInCurrentView.length})` : '全部已读' }}
      </button>

      <button
        type="button"
        class="rounded-lg border border-[#b9cabd] bg-white px-3 py-1.5 font-semibold text-[#145a46] hover:bg-[#e9f1e9]"
        :disabled="mail.loadingMail"
        @click="mail.loadMailList()"
      >
        {{ mail.loadingMail ? '刷新中…' : '刷新' }}
      </button>
    </div>

    <!-- Batch action toolbar -->
    <div
      v-if="selectedIds.length > 0"
      class="flex flex-wrap items-center gap-2 border-b border-[#bcd8c5] bg-[#e8f3ea] px-4 py-2 text-xs text-[#142e2a]"
    >
      <label class="inline-flex cursor-pointer items-center gap-1.5 font-semibold">
        <input type="checkbox" :checked="allVisibleSelected" @change="toggleSelectAll">
        已选 {{ selectedIds.length }} 封
      </label>
      <div class="flex flex-wrap items-center gap-1.5">
        <button
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 font-medium hover:bg-[#f6f8f2]"
          :disabled="batchBusy"
          @click="runBatch('MARK_READ')"
        >
          标为已读
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 font-medium hover:bg-[#f6f8f2]"
          :disabled="batchBusy"
          @click="runBatch('MARK_UNREAD')"
        >
          标为未读
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 font-medium hover:bg-[#f6f8f2]"
          :disabled="batchBusy"
          @click="runBatch('ARCHIVE')"
        >
          归档
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#e3c4b8] bg-white px-2.5 py-1 font-medium text-[#8a3a26] hover:bg-[#fdf5f2]"
          :disabled="batchBusy"
          @click="runBatch('SPAM')"
        >
          垃圾邮件
        </button>
        <div v-if="mail.selectedMailAccountId && currentFolders.length > 0" class="relative">
          <button
            type="button"
            class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 font-medium hover:bg-[#f6f8f2]"
            :disabled="batchBusy"
            @click="showBatchMoveMenu = !showBatchMoveMenu"
          >
            移动到 ▾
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
          @click="runBatch('TRASH')"
        >
          移入垃圾箱
        </button>
      </div>
      <button
        type="button"
        class="ml-auto text-[#52635c] hover:text-[#142e2a]"
        @click="selectedIds = []"
      >
        取消选择
      </button>
    </div>

    <!-- Partial failure alerts -->
    <div
      v-if="mail.mailFailures.length > 0"
      class="border-b border-[#e3c4b8] bg-[#fdf5f2] px-4 py-2 text-xs text-[#8a3a26]"
    >
      <div v-for="fail in mail.mailFailures" :key="fail.accountId">
        <strong>{{ fail.accountName }} 读取失败：</strong>{{ fail.message }}
      </div>
    </div>

    <!-- Messages list -->
    <div class="min-h-0 flex-1 overflow-y-auto divide-y divide-[#e6ede7]">
      <div v-if="mail.loadingMail && mail.mailMessages.length === 0" class="py-16 text-center text-sm text-[#52635c]">
        正在加载邮件列表…
      </div>

      <div v-else-if="filteredMessages.length === 0" class="py-16 text-center text-sm text-[#52635c]">
        当前文件夹下没有符合筛选条件的邮件。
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
                    {{ group.latest.subject || '(无主题)' }}
                  </span>
                  <span
                    v-if="group.items.length > 1"
                    class="rounded-full bg-[#e8f3ea] px-1.5 py-0.5 text-[10px] font-bold text-[#145a46]"
                  >
                    {{ group.items.length }} 封 {{ expandedThreads[group.key] ? '▴' : '▾' }}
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
                {{ formatAddress(sub.from) }} — {{ sub.subject || '(无主题)' }}
              </span>
              <span class="shrink-0 text-[11px] text-[#52635c]">{{ formatMailTime(sub.receivedAt) }}</span>
            </button>
          </div>
        </div>
      </template>

      <div
        v-for="msg in (threadMode ? [] : filteredMessages)"
        :key="msg.id"
        class="flex items-start gap-2.5 px-4 py-3 transition hover:bg-[#f6f8f2]"
        :class="selectedSet.has(msg.id) ? 'bg-[#eff7f1]' : ''"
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
          @click="emit('openMessage', msg)"
        >
          <div class="min-w-0 flex-1">
            <div class="flex items-center gap-2">
              <span v-if="msg.unread" class="h-2 w-2 shrink-0 rounded-full bg-[#a84b34]" />
              <span class="truncate text-sm text-[#142e2a]" :class="msg.unread ? 'font-bold' : 'font-medium'">
                {{ msg.subject || '(无主题)' }}
              </span>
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
              <span v-if="msg.inTrash" class="rounded bg-[#f3dfd3] px-1.5 py-0.5 text-[10px] text-[#8a3a26]">垃圾箱</span>
            </div>
            <div class="mt-0.5 truncate text-xs text-[#52635c]">
              {{ formatAddress(msg.from) }} · {{ msg.accountName }}
            </div>
          </div>
          <div class="shrink-0 text-xs text-[#52635c]">
            {{ formatMailTime(msg.receivedAt) }}
          </div>
        </button>
      </div>
    </div>
  </div>
</template>
