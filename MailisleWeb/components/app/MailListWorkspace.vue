<script setup lang="ts">
import { useMailStore } from '~/stores/mail'
import type { MessageSummary } from '~/types/mailisle'
import { formatAddress, formatMailTime } from '~/utils/format'

const emit = defineEmits<{
  openMessage: [summary: MessageSummary]
}>()

const mail = useMailStore()

const filterUnread = ref(false)
const filterStarred = ref(false)
const quickSearch = ref('')

const currentFolders = computed(() => {
  if (!mail.selectedMailAccountId) return []
  return mail.foldersByAccount[mail.selectedMailAccountId] || []
})

const filteredMessages = computed(() => {
  const q = quickSearch.value.trim().toLowerCase()
  return mail.mailMessages.filter((msg) => {
    if (filterUnread.value && !msg.unread) return false
    if (filterStarred.value && !msg.starred) return false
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

async function onAccountChange(accountId: string) {
  const normalized = accountId || null
  if (normalized) {
    await mail.loadFolders(normalized).catch(() => {})
    await mail.loadMailList(normalized, 'INBOX')
  } else {
    await mail.loadMailList(null, 'INBOX')
  }
}

async function onFolderChange(folderPath: string) {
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

      <input
        v-model="quickSearch"
        type="search"
        placeholder="筛选当前列表（主题/发件人/收件人）"
        class="min-w-[12rem] flex-1 rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-xs text-[#142e2a] focus:border-[#145a46] focus:outline-none"
      >

      <button
        type="button"
        class="rounded-lg border border-[#b9cabd] bg-white px-3 py-1.5 font-semibold text-[#145a46] hover:bg-[#e9f1e9]"
        :disabled="mail.loadingMail"
        @click="mail.loadMailList()"
      >
        {{ mail.loadingMail ? '刷新中…' : '刷新' }}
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

      <button
        v-for="msg in filteredMessages"
        :key="msg.id"
        type="button"
        class="flex w-full items-start justify-between gap-3 px-4 py-3 text-left transition hover:bg-[#f6f8f2]"
        @click="emit('openMessage', msg)"
      >
        <div class="min-w-0 flex-1">
          <div class="flex items-center gap-2">
            <span v-if="msg.unread" class="h-2 w-2 shrink-0 rounded-full bg-[#a84b34]" />
            <span class="truncate text-sm text-[#142e2a]" :class="msg.unread ? 'font-bold' : 'font-medium'">
              {{ msg.subject || '(无主题)' }}
            </span>
            <span v-if="msg.starred" class="text-xs text-[#b57c16]">★</span>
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
</template>
