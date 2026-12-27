<script setup lang="ts">
import { MAX_SEND_ATTACHMENT_BYTES, MAX_SEND_ATTACHMENTS } from '~/composables/useMailisleApi'
import { useMailStore } from '~/stores/mail'
import type { CachedMail, ConversationView } from '~/types/mailisle'
import {
  extractVerificationCode,
  formatBytes,
  formatDayDivider,
  formatMailTime,
  isArchivedMail,
  generateUuid,
  normalizeReplySubject
} from '~/utils/format'

const props = defineProps<{
  conversation: ConversationView
}>()

const emit = defineEmits<{
  back: []
  openMessage: [entry: CachedMail]
}>()

const mail = useMailStore()
const { t } = useI18n()

const replyAccountId = ref<string>(props.conversation.accountId)
const replySubject = ref<string>(normalizeReplySubject(props.conversation.lastSubject))
const replyBody = ref<string>('')
const replyFiles = ref<File[]>([])
const sending = ref(false)
const draftSaving = ref(false)
const draftStatusText = ref<string>('')
const draftId = ref<string | null>(null)
const draftRevision = ref<string | null>(null)
const fileInputRef = ref<HTMLInputElement | null>(null)
const scrollContainerRef = ref<HTMLElement | null>(null)
const showSnoozeMenu = ref(false)
let draftTimer: ReturnType<typeof setTimeout> | null = null

function snoozeOptions(): Array<{ label: string; until: number }> {
  const now = new Date()
  const tonight = new Date(now)
  tonight.setHours(18, 0, 0, 0)
  if (tonight.getTime() <= now.getTime() + 60_000) tonight.setDate(tonight.getDate() + 1)
  const tomorrow = new Date(now)
  tomorrow.setDate(tomorrow.getDate() + 1)
  tomorrow.setHours(9, 0, 0, 0)
  const nextMonday = new Date(now)
  const daysToMon = ((8 - nextMonday.getDay()) % 7) || 7
  nextMonday.setDate(nextMonday.getDate() + daysToMon)
  nextMonday.setHours(9, 0, 0, 0)
  return [
    { label: t('In 1 hour', '1 小时后'), until: now.getTime() + 3_600_000 },
    { label: t('Tonight 18:00', '今晚 18:00'), until: tonight.getTime() },
    { label: t('Tomorrow 09:00', '明早 09:00'), until: tomorrow.getTime() },
    { label: t('Next Mon 09:00', '下周一 09:00'), until: nextMonday.getTime() }
  ]
}

async function applySnooze(until: number | null) {
  showSnoozeMenu.value = false
  try {
    await mail.snoozeConversation(props.conversation.id, until)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Action failed', '操作失败'), 'error')
  }
}

async function toggleArchive() {
  try {
    await mail.archiveConversation(props.conversation.id, !props.conversation.archived)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to archive conversation', '会话归档失败'), 'error')
  }
}

async function toggleMute() {
  try {
    await mail.muteConversation(props.conversation.id, !props.conversation.muted)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Action failed', '操作失败'), 'error')
  }
}

const entries = computed(() => mail.timelineByConversation[props.conversation.id] || [])
const hasEarlier = computed(() => Boolean(mail.timelineCursorByConversation[props.conversation.id]))

const recipientEmail = computed(() => {
  const fromTimeline = mail.timelineReplyToByConversation[props.conversation.id]
  if (fromTimeline) return fromTimeline
  return props.conversation.participants?.[0]?.email || props.conversation.title
})

const selectedAccount = computed(() =>
  mail.accounts.find(a => a.id === replyAccountId.value) || mail.accounts[0] || null
)

const conversationPendingSends = computed(() =>
  mail.pendingSends.filter(p => p.conversationId === props.conversation.id)
)

const groupedEntries = computed(() => {
  const result: Array<{ kind: 'day'; key: string; label: string } | { kind: 'mail'; key: string; entry: CachedMail; repeatSubject: boolean }> = []
  let lastDay = ''
  let lastSubject = ''
  for (const entry of entries.value) {
    const day = formatDayDivider(entry.summary.receivedAt)
    if (day && day !== lastDay) {
      result.push({ kind: 'day', key: `day-${day}-${entry.id}`, label: day })
      lastDay = day
    }
    const subj = (entry.summary.subject || '').trim()
    const repeatSubject = Boolean(subj && lastSubject && subj.replace(/^(re|回复)\s*[:：]\s*/i, '') === lastSubject.replace(/^(re|回复)\s*[:：]\s*/i, ''))
    lastSubject = subj
    result.push({ kind: 'mail', key: entry.id, entry, repeatSubject })
  }
  return result
})

function scrollToBottom() {
  nextTick(() => {
    if (scrollContainerRef.value) {
      scrollContainerRef.value.scrollTop = scrollContainerRef.value.scrollHeight
    }
  })
}

watch(
  () => props.conversation.id,
  () => {
    replyAccountId.value = props.conversation.accountId
    replySubject.value = normalizeReplySubject(props.conversation.lastSubject)
    replyBody.value = ''
    replyFiles.value = []
    draftId.value = null
    draftRevision.value = null
    draftStatusText.value = ''
    scrollToBottom()
  },
  { immediate: true }
)

watch(
  () => entries.value.length,
  (nextLen, prevLen) => {
    if (nextLen > (prevLen || 0) && !mail.loadingEarlier) {
      scrollToBottom()
    }
  }
)

function scheduleDraftSync() {
  if (draftTimer) clearTimeout(draftTimer)
  if (!replyBody.value.trim() && replyFiles.value.length === 0) {
    draftStatusText.value = ''
    return
  }
  draftTimer = setTimeout(async () => {
    const acc = selectedAccount.value
    if (!acc || !recipientEmail.value) return
    draftSaving.value = true
    try {
      const id = draftId.value || generateUuid()
      const nextRev = generateUuid()
      const slot = /^[0-9a-f]{64}$/.test(props.conversation.id)
        ? `chat-draft:${props.conversation.id}`
        : 'draft'
      const saved = await mail.saveSyncedDraft(
        id,
        {
          slot,
          revision: nextRev,
          expectedRevision: draftRevision.value,
          content: {
            accountId: acc.id,
            from: acc.email,
            toText: recipientEmail.value,
            ccText: '',
            subject: replySubject.value,
            bodyText: replyBody.value,
            contactEmail: recipientEmail.value
          },
          reuseFiles: replyFiles.value.length === 0
        },
        replyFiles.value
      )
      draftId.value = saved.summary.id
      draftRevision.value = saved.summary.revision
      draftStatusText.value = t('Draft synced', '草稿已同步')
    } catch {
      draftStatusText.value = t('Draft saved locally', '草稿暂存本地')
    } finally {
      draftSaving.value = false
    }
  }, 1500)
}

watch([replyBody, replySubject], () => {
  scheduleDraftSync()
})

function onPickFiles(event: Event) {
  const input = event.target as HTMLInputElement
  const picked = Array.from(input.files || [])
  input.value = ''
  if (picked.length === 0) return

  const combined = [...replyFiles.value, ...picked]
  if (combined.length > MAX_SEND_ATTACHMENTS) {
    mail.showToast(t(`Up to ${MAX_SEND_ATTACHMENTS} attachments per email`, `每封邮件最多 ${MAX_SEND_ATTACHMENTS} 个附件`), 'error')
    return
  }
  const totalBytes = combined.reduce((s, f) => s + f.size, 0)
  if (totalBytes > MAX_SEND_ATTACHMENT_BYTES) {
    mail.showToast(t('Total attachment size cannot exceed 10 MB', '附件合计不能超过 10 MB'), 'error')
    return
  }
  replyFiles.value = combined
  scheduleDraftSync()
}

function removeFile(idx: number) {
  replyFiles.value = replyFiles.value.filter((_, i) => i !== idx)
  scheduleDraftSync()
}

async function handleSend() {
  if (sending.value) return
  const acc = selectedAccount.value
  if (!acc) {
    mail.showToast(t('Please connect at least one email account in Accounts first', '请先在“邮箱管理”中连接至少一个发件邮箱'), 'error')
    return
  }
  if (!replyBody.value.trim() && replyFiles.value.length === 0) {
    mail.showToast(t('Please enter a message or attach a file before sending', '请输入正文或添加附件后再发送'), 'error')
    return
  }
  if (draftTimer) clearTimeout(draftTimer)

  const latest = entries.value[entries.value.length - 1]
  const inReplyTo = latest?.summary.messageId || null
  const references = entries.value
    .map(e => e.summary.messageId)
    .filter((id): id is string => Boolean(id))
    .slice(-20)

  const savedBody = replyBody.value
  const savedFiles = [...replyFiles.value]
  const savedSubject = replySubject.value
  const savedDraftId = draftId.value
  const savedDraftRev = draftRevision.value

  replyBody.value = ''
  replyFiles.value = []
  draftId.value = null
  draftRevision.value = null
  draftStatusText.value = ''

  mail.queueSendWithUndo(
    {
      requestId: savedDraftRev || generateUuid(),
      accountId: acc.id,
      from: acc.email,
      to: [recipientEmail.value],
      subject: savedSubject.trim() || t('(No subject)', '(无主题)'),
      bodyText: savedBody,
      inReplyTo,
      references,
      draftId: savedDraftId
    },
    savedFiles,
    {
      conversationId: props.conversation.id,
      delaySeconds: 5,
      onUndo: () => {
        replyBody.value = savedBody
        replyFiles.value = savedFiles
        replySubject.value = savedSubject
        draftId.value = savedDraftId
        draftRevision.value = savedDraftRev
      },
      onSent: () => {
        scrollToBottom()
      }
    }
  )
}

function entryOtp(entry: CachedMail): string | null {
  if (entry.outgoing) return null
  const cached = mail.detailCache[entry.id] || entry.detail
  return extractVerificationCode(entry.summary.subject, cached?.bodyText)
}

async function copyEntryOtp(code: string) {
  try {
    await navigator.clipboard.writeText(code)
    mail.showToast(t(`Verification code copied: ${code}`, `已复制验证码：${code}`), 'success')
  } catch {
    mail.showToast(t(`Verification code: ${code}`, `验证码：${code}`), 'info')
  }
}

function onKeydown(e: KeyboardEvent) {
  if ((e.metaKey || e.ctrlKey) && e.key === 'Enter') {
    e.preventDefault()
    handleSend()
  }
}

function snippetText(entry: CachedMail): string {
  const cached = mail.detailCache[entry.id] || entry.detail
  if (cached?.bodyText?.trim()) {
    return cached.bodyText.trim().slice(0, 420)
  }
  return entry.summary.subject || t('(Click to view message body)', '(点击查看邮件正文)')
}

onBeforeUnmount(() => {
  if (draftTimer) clearTimeout(draftTimer)
})
</script>

<template>
  <div class="flex h-full min-h-0 flex-col bg-[#f5f8f5]">
    <!-- Top bar -->
    <div class="flex items-center justify-between gap-3 border-b border-[#d4ded5] bg-white px-4 py-3">
      <div class="flex min-w-0 items-center gap-2.5">
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] px-2 py-1 text-xs font-semibold text-[#142e2a] md:hidden"
          @click="emit('back')"
        >
          {{ t('← Back', '← 返回') }}
        </button>
        <div class="min-w-0">
          <div class="truncate text-sm font-bold text-[#142e2a]">
            {{ conversation.title }}
          </div>
          <div class="truncate text-xs text-[#52635c]">
            {{ recipientEmail }} · {{ t(`${conversation.messageCount} messages`, `共 ${conversation.messageCount} 封往来`) }}
          </div>
        </div>
      </div>

      <div class="flex max-w-[55%] flex-wrap items-center justify-end gap-1.5 sm:max-w-none">
        <button
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-2 py-1 text-xs font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
          :title="t('Organizes conversation list only; original emails are kept', '仅整理会话列表，保留原邮件')"
          @click="toggleArchive"
        >
          {{ conversation.archived ? t('Unarchive', '恢复会话') : t('Archive', '归档会话') }}
        </button>
        <div class="relative">
          <button
            type="button"
            class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 text-xs font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
            @click="showSnoozeMenu = !showSnoozeMenu"
          >
            {{ conversation.snoozedUntil ? t('⏰ Snoozed', '⏰ 已设稍后') : t('⏰ Snooze', '⏰ 稍后') }}
          </button>
          <div
            v-if="showSnoozeMenu"
            class="absolute right-0 z-20 mt-1 w-40 rounded-xl border border-[#d4ded5] bg-white py-1 text-xs shadow-lg"
          >
            <button
              v-for="opt in snoozeOptions()"
              :key="opt.label"
              type="button"
              class="block w-full px-3 py-1.5 text-left text-[#142e2a] hover:bg-[#e8f3ea]"
              @click="applySnooze(opt.until)"
            >
              {{ opt.label }}
            </button>
            <button
              v-if="conversation.snoozedUntil"
              type="button"
              class="block w-full border-t border-[#e6ede7] px-3 py-1.5 text-left text-[#8a3a26] hover:bg-[#fdf5f2]"
              @click="applySnooze(null)"
            >
              {{ t('Cancel snooze', '取消稍后处理') }}
            </button>
          </div>
        </div>
        <button
          type="button"
          class="rounded-lg border px-2.5 py-1 text-xs font-medium"
          :class="conversation.muted ? 'border-[#8a3a26] bg-[#fdf5f2] text-[#8a3a26]' : 'border-[#b9cabd] bg-white text-[#52635c] hover:bg-[#e9f1e9]'"
          @click="toggleMute"
        >
          {{ conversation.muted ? t('Muted', '已静音') : t('Mute', '静音') }}
        </button>
        <button
          v-if="conversation.unreadCount > 0"
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 text-xs font-medium text-[#145a46] hover:bg-[#e9f1e9]"
          @click="mail.markConversationRead(conversation.id)"
        >
          {{ t('Mark all read', '全部标为已读') }}
        </button>
      </div>
    </div>

    <!-- Pending non-idempotent send alerts -->
    <div
      v-if="conversationPendingSends.length > 0"
      class="border-b border-[#e5dec9] bg-[#fbf8ee] px-4 py-2 text-xs text-[#6e5624]"
    >
      <div
        v-for="item in conversationPendingSends"
        :key="item.requestId"
        class="flex flex-wrap items-center justify-between gap-2 py-1"
      >
        <span>
          <strong>{{ t(`Pending send (${item.status}):`, `待确认发送（${item.status}）：`) }}</strong>
          {{ item.subject }} — {{ item.lastError || t('Check the original request status first to avoid resending', '请先查询原请求结果，避免重复发送') }}
        </span>
        <div class="flex items-center gap-1.5">
          <button
            type="button"
            class="rounded bg-[#145a46] px-2.5 py-1 font-semibold text-white hover:bg-[#104b3b]"
            @click="mail.queryPendingSend(item.requestId)"
          >
            {{ t('Check status', '查询原请求状态') }}
          </button>
          <button
            type="button"
            class="rounded border border-[#d7c89c] bg-white px-2 py-1 text-[#6e5624]"
            @click="mail.dismissPendingSend(item.requestId)"
          >
            {{ t('Dismiss', '忽略') }}
          </button>
        </div>
      </div>
    </div>

    <!-- Message timeline -->
    <div ref="scrollContainerRef" class="min-h-0 flex-1 overflow-y-auto px-4 py-4">
      <div v-if="hasEarlier" class="mb-4 text-center">
        <button
          type="button"
          class="rounded-full border border-[#b9cabd] bg-white px-4 py-1.5 text-xs font-medium text-[#145a46] hover:bg-[#e9f1e9] disabled:opacity-60"
          :disabled="mail.loadingEarlier"
          @click="mail.loadEarlierMessages(conversation.id)"
        >
          {{ mail.loadingEarlier ? t('Loading earlier messages…', '正在加载更早记录…') : t('Load earlier messages', '加载更早邮件') }}
        </button>
      </div>

      <div v-if="mail.loadingTimeline && entries.length === 0" class="py-12 text-center text-sm text-[#52635c]">
        {{ t('Loading conversation…', '正在加载对话记录…') }}
      </div>

      <div v-else-if="entries.length === 0" class="py-12 text-center text-sm text-[#52635c]">
        {{ t('No messages yet. Send the first message below.', '暂无往来邮件，可以在下方直接发送第一封消息。') }}
      </div>

      <div v-else class="space-y-3">
        <template v-for="row in groupedEntries" :key="row.key">
          <div v-if="row.kind === 'day'" class="py-1 text-center">
            <span class="rounded-full bg-[#e7f0e9] px-3 py-0.5 text-[11px] font-medium text-[#52635c]">
              {{ row.label }}
            </span>
          </div>

          <div
            v-else
            class="flex flex-col"
            :class="row.entry.outgoing ? 'items-end' : 'items-start'"
          >
            <div
              class="max-w-[88%] sm:max-w-[76%] rounded-2xl border px-3.5 py-2.5 text-sm shadow-sm transition"
              :class="
                row.entry.outgoing
                  ? 'rounded-tr-sm border-[#bcd8c5] bg-[#d9eadf] text-[#142e2a]'
                  : 'rounded-tl-sm border-[#d4ded5] bg-white text-[#142e2a]'
              "
            >
              <div v-if="!row.repeatSubject && row.entry.summary.subject" class="mb-1 flex items-center gap-1.5 text-xs font-bold text-[#142e2a]">
                <span class="truncate">{{ row.entry.summary.subject }}</span>
                <span v-if="row.entry.summary.unread && !row.entry.outgoing" class="h-2 w-2 shrink-0 rounded-full bg-[#a84b34]" :title="t('Unread', '未读')" />
              </div>

              <div class="whitespace-pre-wrap break-words text-[13px] leading-relaxed text-[#1d3b36]">
                {{ snippetText(row.entry) }}
              </div>

              <div v-if="entryOtp(row.entry)" class="mt-2">
                <button
                  type="button"
                  class="inline-flex items-center gap-1.5 rounded-lg border border-[#b9d8c4] bg-[#eef8f1] px-2.5 py-1 text-xs font-semibold text-[#145a46] hover:bg-[#def0e4]"
                  @click="copyEntryOtp(entryOtp(row.entry)!)"
                >
                  <span>{{ t('Copy code', '复制验证码') }}</span>
                  <span class="font-mono tracking-wider">{{ entryOtp(row.entry) }}</span>
                </button>
              </div>

              <div
                v-if="row.entry.summary.attachmentNames?.length"
                class="mt-2 flex flex-wrap gap-1.5"
              >
                <span
                  v-for="name in row.entry.summary.attachmentNames"
                  :key="name"
                  class="rounded-md bg-black/5 px-2 py-0.5 text-[11px] text-[#35524b]"
                >
                  📎 {{ name }}
                </span>
              </div>

              <div class="mt-2 flex flex-wrap items-center justify-between gap-3 border-t border-black/5 pt-1.5 text-[11px] text-[#52635c]">
                <span>
                  {{ formatMailTime(row.entry.summary.receivedAt) }} · {{ row.entry.summary.accountName }}
                  <span v-if="row.entry.outgoing" class="ml-1 text-[#145a46]">✓</span>
                </span>
                <div class="flex items-center gap-2">
                  <button
                    type="button"
                    class="font-medium text-[#145a46] hover:underline"
                    @click="emit('openMessage', row.entry)"
                  >
                    {{ t('Read full', '阅读原文') }}
                  </button>
                  <span v-if="isArchivedMail(row.entry.summary)">{{ t('Archived', '已归档') }}</span>
                  <button
                    v-else
                    type="button"
                    class="hover:text-[#142e2a]"
                    @click="mail.archiveConversationMessage(conversation.id, row.entry.id)"
                  >
                    {{ t('Archive', '归档') }}
                  </button>
                  <button
                    type="button"
                    class="hover:text-[#142e2a]"
                    @click="mail.toggleStarred(conversation.id, row.entry.id, !row.entry.summary.starred)"
                  >
                    {{ row.entry.summary.starred ? '★' : '☆' }}
                  </button>
                  <button
                    type="button"
                    class="text-[#8a3a26] hover:underline"
                    @click="mail.trashConversationMessage(conversation.id, row.entry.id)"
                  >
                    {{ t('Trash', '移入垃圾箱') }}
                  </button>
                </div>
              </div>
            </div>
          </div>
        </template>
      </div>
    </div>

    <!-- Bottom chat composer -->
    <div class="border-t border-[#d4ded5] bg-white px-4 py-3">
      <div class="mb-2 flex flex-wrap items-center gap-2 text-xs">
        <label class="text-[#52635c]">{{ t('From:', '发件邮箱：') }}</label>
        <select
          v-model="replyAccountId"
          class="rounded-lg border border-[#c3d3c6] bg-[#f6f8f2] px-2 py-1 text-xs text-[#142e2a] focus:border-[#145a46] focus:outline-none"
        >
          <option v-for="acc in mail.accounts" :key="acc.id" :value="acc.id">
            {{ acc.name }} ({{ acc.email }})
          </option>
        </select>

        <input
          v-model="replySubject"
          type="text"
          :placeholder="t('Subject', '邮件主题')"
          class="min-w-[10rem] flex-1 rounded-lg border border-[#d4ded5] bg-[#f6f8f2] px-2.5 py-1 text-xs text-[#142e2a] focus:border-[#145a46] focus:bg-white focus:outline-none"
        >

        <span v-if="draftSaving" class="text-[11px] text-[#52635c]">{{ t('Syncing draft…', '同步草稿中…') }}</span>
        <span v-else-if="draftStatusText" class="text-[11px] text-[#145a46]">{{ draftStatusText }}</span>
      </div>

      <div v-if="replyFiles.length > 0" class="mb-2 flex flex-wrap gap-1.5">
        <span
          v-for="(file, idx) in replyFiles"
          :key="`${file.name}-${idx}`"
          class="inline-flex items-center gap-1.5 rounded-lg border border-[#c3d3c6] bg-[#f6f8f2] px-2 py-0.5 text-xs text-[#142e2a]"
        >
          <span>📎 {{ file.name }} ({{ formatBytes(file.size) }})</span>
          <button type="button" class="text-[#8a3a26] hover:font-bold" @click="removeFile(idx)">×</button>
        </span>
      </div>

      <div class="flex items-end gap-2">
        <textarea
          v-model="replyBody"
          rows="3"
          :placeholder="t('Write a reply… (⌘/Ctrl + Enter to send, Enter for new line)', '输入回复内容…（⌘/Ctrl + Enter 发送，Enter 换行）')"
          class="min-h-[4.25rem] flex-1 resize-y rounded-xl border border-[#b9cabd] bg-[#f6f8f2] px-3 py-2 text-sm text-[#142e2a] focus:border-[#145a46] focus:bg-white focus:outline-none"
          @keydown="onKeydown"
        />
        <div class="flex flex-col gap-1.5">
          <input ref="fileInputRef" type="file" multiple class="hidden" @change="onPickFiles">
          <button
            type="button"
            class="rounded-lg border border-[#b9cabd] bg-white px-3 py-1.5 text-xs font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
            @click="fileInputRef?.click()"
          >
            {{ t('+ Attach', '+ 附件') }}
          </button>
          <button
            type="button"
            class="rounded-lg bg-[#145a46] px-4 py-2 text-xs font-semibold text-white hover:bg-[#104b3b] disabled:opacity-60"
            :disabled="sending"
            @click="handleSend"
          >
            {{ sending ? t('Sending…', '发送中…') : t('Send', '发送') }}
          </button>
        </div>
      </div>
    </div>
  </div>
</template>
