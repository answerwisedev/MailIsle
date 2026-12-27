<script setup lang="ts">
import type { AttachmentHubItem, AttachmentHubPage, SubscriptionHubPage, SubscriptionItem } from '~/types/mailisle'

const props = withDefaults(defineProps<{ initialTab?: 'attachments' | 'subscriptions' }>(), {
  initialTab: 'attachments'
})

const emit = defineEmits<{
  close: []
  openMessageId: [id: string]
}>()

const mail = useMailStore()
const { t } = useI18n()
const auth = useAuthStore()

const tab = ref<'attachments' | 'subscriptions'>(props.initialTab)
const query = ref('')
const fileType = ref('all')
const loading = ref(false)
const error = ref('')
const notice = ref('')
const busyKey = ref<string | null>(null)

const attachmentsPage = ref<AttachmentHubPage>({ items: [], total: 0, hasMore: false, counts: {} })
const subscriptionsPage = ref<SubscriptionHubPage>({ items: [], totalSenders: 0, totalMessages: 0 })

let debounceTimer: ReturnType<typeof setTimeout> | null = null

function getApi() {
  return createMailisleApiClient({
    apiBase: auth.apiBase,
    getToken: () => auth.token,
    onUnauthorized: () => auth.handleUnauthorized()
  })
}

async function loadData() {
  loading.value = true
  error.value = ''
  try {
    const api = getApi()
    if (tab.value === 'attachments') {
      attachmentsPage.value = await api.listAttachmentsHub({
        accountId: mail.selectedAccountId,
        type: fileType.value,
        q: query.value
      })
    } else {
      subscriptionsPage.value = await api.listSubscriptionsHub({
        accountId: mail.selectedAccountId,
        q: query.value
      })
    }
  } catch (e: any) {
    error.value = e?.message || t('Failed to load', '加载失败')
  } finally {
    loading.value = false
  }
}

function scheduleLoad() {
  if (debounceTimer) clearTimeout(debounceTimer)
  debounceTimer = setTimeout(() => void loadData(), 250)
}

watch(tab, () => {
  query.value = ''
  notice.value = ''
  void loadData()
})

watch(fileType, () => {
  if (tab.value === 'attachments') void loadData()
})

onMounted(() => void loadData())
onBeforeUnmount(() => {
  if (debounceTimer) clearTimeout(debounceTimer)
})

function formatSize(bytes: number): string {
  if (!bytes || bytes <= 0) return ''
  if (bytes < 1024) return `${bytes} B`
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`
}

async function downloadAttachment(item: AttachmentHubItem) {
  if (!item.part || item.needsDetail) {
    emit('openMessageId', item.messageId)
    emit('close')
    return
  }
  const key = `${item.downloadMessageId}:${item.part}`
  busyKey.value = key
  try {
    const blob = await getApi().downloadAttachmentBlob(item.downloadMessageId, item.part)
    const url = URL.createObjectURL(blob)
    const a = document.createElement('a')
    a.href = url
    a.download = item.name || 'attachment'
    a.click()
    setTimeout(() => URL.revokeObjectURL(url), 5000)
  } catch (e: any) {
    error.value = e?.message || t('Download failed', '下载失败')
  } finally {
    busyKey.value = null
  }
}

async function handleUnsubscribe(item: SubscriptionItem) {
  busyKey.value = `unsub:${item.senderEmail}`
  notice.value = ''
  error.value = ''
  try {
    const res = await getApi().unsubscribeSubscription({
      messageId: item.sampleMessageId,
      senderEmail: item.senderEmail
    })
    notice.value = res.message
  } catch (e: any) {
    error.value = e?.message || t('Unsubscribe failed', '退订失败')
  } finally {
    busyKey.value = null
  }
}

async function handleCleanup(item: SubscriptionItem, action: 'ARCHIVE' | 'TRASH') {
  const prompt = action === 'TRASH'
    ? t(`Move to Trash all ${item.messageCount} messages from ${item.senderName}?`, `确定要将 ${item.senderName} 的 ${item.messageCount} 封邮件全部移入垃圾箱吗？`)
    : t(`Archive all ${item.messageCount} messages from ${item.senderName}?`, `确定要将 ${item.senderName} 的 ${item.messageCount} 封邮件全部归档吗？`)
  if (!window.confirm(prompt)) {
    return
  }
  busyKey.value = `clean:${item.senderEmail}`
  notice.value = ''
  error.value = ''
  try {
    const res = await getApi().cleanupSubscription({
      senderEmail: item.senderEmail,
      action,
      accountId: mail.selectedAccountId
    })
    notice.value = t(`Cleaned up ${res.succeeded.length} messages`, `已清理 ${res.succeeded.length} 封邮件`)
    await mail.loadMailList(true)
    await loadData()
  } catch (e: any) {
    error.value = e?.message || t('Cleanup failed', '批量清理失败')
  } finally {
    busyKey.value = null
  }
}

const fileTypes = computed(() => [
  { code: 'all', label: t('All', '全部') },
  { code: 'image', label: t('Images', '图片') },
  { code: 'pdf', label: 'PDF' },
  { code: 'document', label: t('Docs', '文档') },
  { code: 'archive', label: t('Archives', '压缩包') },
  { code: 'other', label: t('Other', '其他') }
])
</script>

<template>
  <div
    class="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-4"
    @click.self="emit('close')"
  >
    <div class="flex max-h-[85vh] w-full max-w-3xl flex-col rounded-2xl border border-[#d4ded5] bg-white shadow-2xl dark:border-[#2a3b35] dark:bg-[#131d1a]">
      <div class="flex items-center justify-between border-b border-[#e5ede6] px-5 py-3.5 dark:border-[#24342f]">
        <div class="flex items-center gap-2">
          <button
            type="button"
            class="rounded-lg px-3 py-1.5 text-sm font-semibold transition"
            :class="tab === 'attachments'
              ? 'bg-[#145a46] text-white'
              : 'text-[#4e6058] hover:bg-[#edf4ee] dark:text-[#b4c4bc] dark:hover:bg-[#1e2d28]'"
            @click="tab = 'attachments'"
          >
            📎 {{ t('Attachments', '附件中心') }}
          </button>
          <button
            type="button"
            class="rounded-lg px-3 py-1.5 text-sm font-semibold transition"
            :class="tab === 'subscriptions'
              ? 'bg-[#145a46] text-white'
              : 'text-[#4e6058] hover:bg-[#edf4ee] dark:text-[#b4c4bc] dark:hover:bg-[#1e2d28]'"
            @click="tab = 'subscriptions'"
          >
            📰 {{ t('Subscriptions', '订阅管理') }}
          </button>
        </div>
        <div class="flex items-center gap-2">
          <button
            type="button"
            class="rounded-lg border border-[#d4ded5] px-2.5 py-1 text-xs text-[#4e6058] hover:bg-[#f2f6f2] dark:border-[#2a3b35] dark:text-[#b4c4bc]"
            :disabled="loading"
            @click="loadData"
          >
            {{ t('Refresh', '刷新') }}
          </button>
          <button
            type="button"
            class="rounded-lg px-2 py-1 text-sm text-[#52635c] hover:bg-[#edf4ee] dark:text-[#b4c4bc]"
            @click="emit('close')"
          >
            ✕
          </button>
        </div>
      </div>

      <div class="space-y-3 border-b border-[#eef3ef] px-5 py-3 dark:border-[#22312c]">
        <input
          v-model="query"
          type="search"
          class="w-full rounded-xl border border-[#cfdcd2] bg-[#f8faf7] px-3.5 py-2 text-sm text-[#142e2a] outline-none focus:border-[#145a46] dark:border-[#2a3b35] dark:bg-[#192622] dark:text-[#e8f0ec]"
          :placeholder="tab === 'attachments'
            ? t('Search attachments by filename, subject, or sender…', '按文件名、主题或发件人搜索附件…')
            : t('Filter subscriptions by sender, domain, or subject…', '按发件人、域名或主题筛选订阅源…')"
          @input="scheduleLoad"
        >
        <div v-if="tab === 'attachments'" class="flex flex-wrap gap-1.5">
          <button
            v-for="ft in fileTypes"
            :key="ft.code"
            type="button"
            class="rounded-full px-3 py-1 text-xs font-medium transition"
            :class="fileType === ft.code
              ? 'bg-[#145a46] text-white'
              : 'bg-[#eef4ef] text-[#354a42] hover:bg-[#e1ece3] dark:bg-[#1e2d28] dark:text-[#c7d7cf]'"
            @click="fileType = ft.code"
          >
            {{ ft.label }}
            <span v-if="attachmentsPage.counts[ft.code] !== undefined" class="ml-0.5 opacity-80">
              ({{ attachmentsPage.counts[ft.code] }})
            </span>
          </button>
        </div>
        <div v-else class="text-xs text-[#5b6d65] dark:text-[#9ab0a6]">
          {{ t(
            `${subscriptionsPage.totalSenders} subscription senders · ${subscriptionsPage.totalMessages} messages`,
            `共识别 ${subscriptionsPage.totalSenders} 个订阅/通知发件源 · ${subscriptionsPage.totalMessages} 封邮件`
          ) }}
        </div>
        <p v-if="notice" class="rounded-lg bg-[#e8f5ee] px-3 py-1.5 text-xs text-[#145a46] dark:bg-[#163126] dark:text-[#86d4b3]">
          {{ notice }}
        </p>
        <p v-if="error" class="rounded-lg bg-red-50 px-3 py-1.5 text-xs text-red-700 dark:bg-red-950/50 dark:text-red-300">
          {{ error }}
        </p>
      </div>

      <div class="flex-1 overflow-y-auto px-5 py-3">
        <div v-if="loading" class="py-12 text-center text-sm text-[#60736b]">
          {{ t('Loading…', '加载中…') }}
        </div>

        <template v-else-if="tab === 'attachments'">
          <div v-if="attachmentsPage.items.length === 0" class="py-12 text-center text-sm text-[#60736b]">
            {{ t('No matching attachments', '暂无匹配的附件') }}
          </div>
          <div v-else class="divide-y divide-[#eef3ef] dark:divide-[#21302b]">
            <div
              v-for="(item, idx) in attachmentsPage.items"
              :key="`${item.messageId}-${item.part || idx}`"
              class="flex items-center justify-between gap-3 py-2.5"
            >
              <div class="min-w-0 flex-1">
                <p class="truncate text-sm font-semibold text-[#142e2a] dark:text-[#e8f0ec]">
                  {{ item.name }}
                </p>
                <p class="truncate text-xs text-[#60736b] dark:text-[#98aea4]">
                  {{ item.from.name || item.from.email }} · {{ item.subject || t('(No subject)', '(无主题)') }}
                  <span v-if="item.size > 0"> · {{ formatSize(item.size) }}</span>
                </p>
              </div>
              <div class="flex shrink-0 items-center gap-1.5">
                <button
                  type="button"
                  class="rounded-lg border border-[#cfdcd2] px-2.5 py-1 text-xs text-[#29423a] hover:bg-[#edf4ee] dark:border-[#2a3b35] dark:text-[#c7d7cf]"
                  @click="emit('openMessageId', item.messageId); emit('close')"
                >
                  {{ t('Open', '原邮件') }}
                </button>
                <button
                  type="button"
                  class="rounded-lg bg-[#145a46] px-2.5 py-1 text-xs font-medium text-white hover:bg-[#0f4838] disabled:opacity-50"
                  :disabled="busyKey === `${item.downloadMessageId}:${item.part}`"
                  @click="downloadAttachment(item)"
                >
                  {{ item.needsDetail ? t('Open', '打开下载') : t('Download', '下载') }}
                </button>
              </div>
            </div>
          </div>
        </template>

        <template v-else>
          <div v-if="subscriptionsPage.items.length === 0" class="py-12 text-center text-sm text-[#60736b]">
            {{ t('No newsletters or automated senders found', '暂未识别到订阅或自动通知邮件') }}
          </div>
          <div v-else class="divide-y divide-[#eef3ef] dark:divide-[#21302b]">
            <div
              v-for="item in subscriptionsPage.items"
              :key="item.senderEmail"
              class="flex flex-col gap-2 py-3 sm:flex-row sm:items-center sm:justify-between"
            >
              <div class="min-w-0 flex-1">
                <div class="flex items-center gap-2">
                  <span class="truncate text-sm font-semibold text-[#142e2a] dark:text-[#e8f0ec]">{{ item.senderName }}</span>
                  <span class="rounded-full bg-[#e8f5ee] px-2 py-0.5 text-[11px] font-semibold text-[#145a46] dark:bg-[#19352a] dark:text-[#86d4b3]">
                    {{ t(`${item.messageCount}`, `${item.messageCount} 封`) }}
                  </span>
                  <span v-if="item.unreadCount > 0" class="text-[11px] text-amber-600">
                    {{ t(`${item.unreadCount} unread`, `${item.unreadCount} 未读`) }}
                  </span>
                </div>
                <p class="truncate text-xs text-[#60736b] dark:text-[#98aea4]">{{ item.senderEmail }}</p>
                <p class="truncate text-xs text-[#3a5048] dark:text-[#c7d7cf]">{{ item.latestSubject }}</p>
              </div>
              <div class="flex flex-wrap items-center gap-1.5">
                <button
                  v-if="item.canUnsubscribe"
                  type="button"
                  class="rounded-lg bg-[#145a46] px-2.5 py-1 text-xs font-medium text-white hover:bg-[#0f4838] disabled:opacity-50"
                  :disabled="busyKey === `unsub:${item.senderEmail}`"
                  @click="handleUnsubscribe(item)"
                >
                  {{ item.oneClickUnsubscribe ? t('1-Click Unsub', '一键退订') : t('Unsubscribe', '退订') }}
                </button>
                <button
                  type="button"
                  class="rounded-lg border border-[#cfdcd2] px-2.5 py-1 text-xs text-[#29423a] hover:bg-[#edf4ee] disabled:opacity-50 dark:border-[#2a3b35] dark:text-[#c7d7cf]"
                  :disabled="busyKey === `clean:${item.senderEmail}`"
                  @click="handleCleanup(item, 'ARCHIVE')"
                >
                  {{ t('Archive All', '全部归档') }}
                </button>
                <button
                  type="button"
                  class="rounded-lg border border-red-200 px-2.5 py-1 text-xs text-red-700 hover:bg-red-50 disabled:opacity-50 dark:border-red-900 dark:text-red-300"
                  :disabled="busyKey === `clean:${item.senderEmail}`"
                  @click="handleCleanup(item, 'TRASH')"
                >
                  {{ t('Trash All', '批量删除') }}
                </button>
              </div>
            </div>
          </div>
        </template>
      </div>
    </div>
  </div>
</template>
