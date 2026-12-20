<script setup lang="ts">
import { useAuthStore } from '~/stores/auth'
import { useMailStore } from '~/stores/mail'
import type { AiSummaryResult, AttachmentView, ContactHistoryItem, ContactHistoryResponse, FolderView, MailAddress, MessageDetail, TranslateResult } from '~/types/mailisle'
import {
  extractVerificationCode,
  formatAddress,
  formatBytes,
  formatMailTime,
  isArchivedMail,
  isImageAttachment,
  isPdfAttachment
} from '~/utils/format'
import { sanitizeMailHtml } from '~/utils/mailHtml'

const props = defineProps<{
  detail: MessageDetail | null
  loading?: boolean
  error?: string | null
  allowTrash?: boolean
  allowPermanentDelete?: boolean
}>()

const emit = defineEmits<{
  close: []
  reply: [detail: MessageDetail]
  replyAll: [detail: MessageDetail]
  forward: [detail: MessageDetail]
  rsvp: [detail: MessageDetail, status: 'ACCEPTED' | 'TENTATIVE' | 'DECLINED']
  toggleStar: [detail: MessageDetail]
  toggleSeen: [detail: MessageDetail]
  archive: [detail: MessageDetail]
  spam: [detail: MessageDetail]
  move: [detail: MessageDetail, targetFolder: string]
  trash: [detail: MessageDetail]
  permanentDelete: [detail: MessageDetail]
  selectDetail: [detail: MessageDetail]
}>()

const auth = useAuthStore()
const mail = useMailStore()

const showExternalImages = ref(true)
const preferPlainText = ref(false)
const cidBlobUrls = ref<Record<string, string>>({})
const downloadingPart = ref<string | null>(null)
const previewAttachment = ref<{ name: string; url: string; kind: 'image' | 'pdf' } | null>(null)
const confirmDelete = ref(false)
watch([() => props.detail?.summary.id, () => props.allowPermanentDelete], () => { confirmDelete.value = false })
const showMoveMenu = ref(false)
const showLabelMenu = ref(false)
const accountFolders = ref<FolderView[]>([])
const loadingFolders = ref(false)
const unsubscribing = ref(false)
const rsvpSending = ref(false)
const rawSourceText = ref<string | null>(null)
const loadingRaw = ref(false)
const readerFontScale = ref(1)

function adjustFontScale(delta: number) {
  const next = Math.min(1.3, Math.max(0.9, Math.round((readerFontScale.value + delta) * 100) / 100))
  readerFontScale.value = next
  try {
    localStorage.setItem('mailisle_reader_font_scale', String(next))
  } catch {}
}

onMounted(() => {
  try {
    const saved = Number(localStorage.getItem('mailisle_reader_font_scale'))
    if (Number.isFinite(saved) && saved >= 0.9 && saved <= 1.3) readerFontScale.value = saved
  } catch {}
})

// Translation state
const translateLanguages = [
  { code: 'zh-CN', label: '简体中文' },
  { code: 'zh-TW', label: '繁體中文' },
  { code: 'en', label: 'English' },
  { code: 'ja', label: '日本語' },
  { code: 'ko', label: '한국어' },
  { code: 'fr', label: 'Français' },
  { code: 'de', label: 'Deutsch' },
  { code: 'es', label: 'Español' }
] as const
const translating = ref(false)
const showTranslated = ref(true)
const translationResult = ref<TranslateResult | null>(null)
const translateError = ref<string | null>(null)
const translateTargetLang = ref<string>('zh-CN')

// AI Summary & Reply Draft state
const summarizing = ref(false)
const aiSummary = ref<AiSummaryResult | null>(null)
const aiSummaryError = ref<string | null>(null)
const draftingAiReply = ref(false)
const showAiReplyMenu = ref(false)

async function handleSummarize() {
  if (!props.detail || summarizing.value) return
  if (aiSummary.value) {
    aiSummary.value = null
    aiSummaryError.value = null
    return
  }
  summarizing.value = true
  aiSummaryError.value = null
  try {
    aiSummary.value = await auth.api.summarizeMail({
      subject: props.detail.summary.subject || '',
      from: formatAddress(props.detail.summary.from),
      text: extractPlainForTranslate(props.detail)
    })
  } catch (err) {
    aiSummaryError.value = err instanceof Error ? err.message : 'AI 摘要生成失败'
  } finally {
    summarizing.value = false
  }
}

async function handleAiReplyDraft(tone: string) {
  showAiReplyMenu.value = false
  if (!props.detail || draftingAiReply.value) return
  let instruction = ''
  if (tone === 'CUSTOM') {
    const input = window.prompt('告诉 AI 你想如何回复这封邮件：')
    if (!input || !input.trim()) return
    instruction = input.trim()
  }
  draftingAiReply.value = true
  try {
    const res = await auth.api.draftAiReply({
      subject: props.detail.summary.subject || '',
      from: props.detail.summary.from?.email || '',
      text: extractPlainForTranslate(props.detail),
      tone,
      instruction
    })
    if (res.draftText) {
      quickReplyText.value = res.draftText
      mail.showToast('已生成 AI 回复草稿，请核对后发送', 'success')
    }
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : 'AI 拟回复失败', 'error')
  } finally {
    draftingAiReply.value = false
  }
}

const showingTranslation = computed(() => Boolean(translationResult.value && showTranslated.value))

const displayedSubject = computed(() => {
  if (showingTranslation.value && translationResult.value?.translatedSubject?.trim()) {
    return translationResult.value.translatedSubject.trim()
  }
  return props.detail?.summary.subject || ''
})

const displayedPlainBody = computed(() => {
  if (showingTranslation.value && translationResult.value?.translatedText) {
    return translationResult.value.translatedText
  }
  return props.detail?.bodyText || '(无正文内容)'
})

function extractPlainForTranslate(detail: MessageDetail): string {
  const plain = (detail.bodyText || '').trim()
  if (plain) return plain
  const html = detail.bodyHtml || ''
  return html
    .replace(/<style[\s\S]*?<\/style>/gi, ' ')
    .replace(/<script[\s\S]*?<\/script>/gi, ' ')
    .replace(/<br\s*\/?>/gi, '\n')
    .replace(/<\/(p|div|li|tr|h[1-6])>/gi, '\n')
    .replace(/<[^>]+>/g, ' ')
    .replace(/[ \t]+\n/g, '\n')
    .replace(/\n{3,}/g, '\n\n')
    .trim()
}

function pickSmartTargetLang(detail: MessageDetail): string {
  const sample = `${detail.summary.subject || ''}\n${extractPlainForTranslate(detail)}`
  const cjkCount = (sample.match(/[\u4e00-\u9fff]/g) || []).length
  const latinCount = (sample.match(/[A-Za-z]/g) || []).length
  return cjkCount >= 6 && cjkCount * 3 >= latinCount ? 'en' : 'zh-CN'
}

async function handleTranslate(targetLang?: string) {
  if (!props.detail || translating.value) return
  const chosen = targetLang || pickSmartTargetLang(props.detail)
  translateTargetLang.value = chosen
  translating.value = true
  translateError.value = null
  try {
    translationResult.value = await auth.api.translateMail({
      subject: props.detail.summary.subject || '',
      text: extractPlainForTranslate(props.detail),
      html: props.detail.bodyHtml || null,
      targetLang: chosen
    })
    showTranslated.value = true
  } catch (err) {
    translateError.value = err instanceof Error ? err.message : '翻译失败，请稍后重试'
  } finally {
    translating.value = false
  }
}

function toggleTranslate() {
  if (translationResult.value) {
    showTranslated.value = !showTranslated.value
    return
  }
  if (translateError.value) {
    translateError.value = null
  }
  handleTranslate()
}

// Contact history sidebar + quick reply
const showHistorySidebar = ref(false)
const historyFilter = ref<'ALL' | 'IN' | 'OUT' | 'ATTACH'>('ALL')
const historyActiveEmail = ref('')
const historyLoading = ref(false)
const historyData = ref<ContactHistoryResponse | null>(null)
const historyRemoteExtras = ref<ContactHistoryItem[]>([])
const historySearchingRemote = ref(false)
const historyBackStack = ref<MessageDetail[]>([])
const quickReplyText = ref('')
const quickReplySending = ref(false)
const threadExpanded = ref(false)

const historyParticipants = computed<MailAddress[]>(() => {
  if (!props.detail) return []
  const own = new Set(mail.allOwnAddresses().map(e => e.toLowerCase()))
  const seen = new Set<string>()
  const list: MailAddress[] = []
  const add = (addr?: MailAddress | null) => {
    if (!addr?.email) return
    const e = addr.email.trim().toLowerCase()
    if (!e.includes('@') || seen.has(e)) return
    seen.add(e)
    list.push({ name: addr.name || '', email: e })
  }
  const fromEmail = props.detail.summary.from.email.trim().toLowerCase()
  if (!own.has(fromEmail)) {
    add(props.detail.summary.from)
    for (const r of props.detail.summary.replyTo || []) {
      if (!own.has(r.email.toLowerCase())) add(r)
    }
  }
  for (const r of props.detail.to || []) {
    if (!own.has(r.email.toLowerCase())) add(r)
  }
  for (const r of props.detail.cc || []) {
    if (!own.has(r.email.toLowerCase())) add(r)
  }
  if (list.length === 0) add(props.detail.summary.from)
  return list
})

function normalizeSubjectKey(s: string): string {
  return (s || '').trim().replace(/^((re|fwd?|fw|回复|转发)\s*[:：]\s*)+/gi, '').trim().toLowerCase()
}

const sameSubjectSiblings = computed(() => {
  if (!props.detail) return []
  const key = normalizeSubjectKey(props.detail.summary.subject)
  if (!key) return []
  return mail.mailMessages.filter(
    m => m.id !== props.detail!.summary.id && normalizeSubjectKey(m.subject) === key
  )
})

const mergedHistoryEntries = computed<ContactHistoryItem[]>(() => {
  const base = historyData.value?.entries || []
  const seen = new Set<string>()
  const all: ContactHistoryItem[] = []
  for (const item of [...base, ...historyRemoteExtras.value]) {
    if (seen.has(item.summary.id)) continue
    seen.add(item.summary.id)
    all.push(item)
  }
  return all.sort((a, b) => b.summary.receivedAt - a.summary.receivedAt)
})

const filteredHistoryEntries = computed(() =>
  mergedHistoryEntries.value.filter((item) => {
    if (historyFilter.value === 'IN') return !item.outgoing
    if (historyFilter.value === 'OUT') return item.outgoing
    if (historyFilter.value === 'ATTACH') return (item.summary.attachmentNames || []).length > 0
    return true
  })
)

async function loadHistoryFor(email: string) {
  const target = email.trim().toLowerCase()
  if (!target) return
  historyActiveEmail.value = target
  historyLoading.value = true
  historyRemoteExtras.value = []
  try {
    historyData.value = await mail.getContactHistory(target, props.detail?.summary.subject, 80)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : '加载往来历史失败', 'error')
  } finally {
    historyLoading.value = false
  }
}

function toggleHistorySidebar() {
  showHistorySidebar.value = !showHistorySidebar.value
  if (showHistorySidebar.value) {
    const email = historyParticipants.value[0]?.email || props.detail?.summary.from.email || ''
    if (email) loadHistoryFor(email)
  }
}

async function openHistoryItem(item: ContactHistoryItem) {
  if (!props.detail) return
  try {
    const prev = props.detail
    const loaded = await mail.openHistoryEntry(historyData.value?.conversationId || '', item.id, item.summary.id)
    historyBackStack.value.push(prev)
    emit('selectDetail', loaded)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : '打开历史邮件失败', 'error')
  }
}

async function openThreadSibling(summaryId: string) {
  if (!props.detail) return
  try {
    const prev = props.detail
    const loaded = await auth.api.getMessageDetail(summaryId)
    mail.detailCache[summaryId] = loaded
    historyBackStack.value.push(prev)
    threadExpanded.value = false
    emit('selectDetail', loaded)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : '打开同主题邮件失败', 'error')
  }
}

function popHistoryBack() {
  const prev = historyBackStack.value.pop()
  if (prev) emit('selectDetail', prev)
}

async function searchRemoteOlderHistory() {
  if (historySearchingRemote.value || !historyActiveEmail.value) return
  historySearchingRemote.value = true
  try {
    const accountIds = (historyData.value?.accountIds?.length ? historyData.value.accountIds : mail.accounts.map(a => a.id))
    const own = new Set(mail.allOwnAddresses().map(e => e.toLowerCase()))
    const existing = new Set(mergedHistoryEntries.value.map(e => e.summary.id))
    const found: ContactHistoryItem[] = []
    for (const accountId of accountIds) {
      try {
        const res = await auth.api.searchHistory({ accountId, contact: historyActiveEmail.value })
        for (const msg of res.messages || []) {
          if (existing.has(msg.id)) continue
          existing.add(msg.id)
          found.push({
            id: msg.id,
            summary: msg,
            outgoing: own.has((msg.from?.email || '').toLowerCase()),
            sameSubject: Boolean(props.detail && normalizeSubjectKey(msg.subject) === normalizeSubjectKey(props.detail.summary.subject))
          })
        }
      } catch {
        // continue other accounts
      }
    }
    historyRemoteExtras.value = [...historyRemoteExtras.value, ...found]
    mail.showToast(found.length ? `已从远端拉取 ${found.length} 封更早邮件` : '暂未发现更多远端历史邮件', 'info')
  } finally {
    historySearchingRemote.value = false
  }
}

async function sendQuickReply() {
  const text = quickReplyText.value.trim()
  if (!text || !props.detail || quickReplySending.value) return
  const acc = mail.accounts.find(a => a.id === props.detail!.summary.accountId) || mail.accounts[0]
  if (!acc) return
  quickReplySending.value = true
  try {
    const own = new Set(mail.allOwnAddresses().map(e => e.toLowerCase()))
    const isOut = own.has((props.detail.summary.from.email || '').toLowerCase())
    const toEmail = isOut
      ? (props.detail.to[0]?.email || props.detail.summary.from.email)
      : (props.detail.summary.replyTo?.[0]?.email || props.detail.summary.from.email)
    const rawSubj = (props.detail.summary.subject || '').trim()
    const subject = /^(re|回复)\s*[:：]/i.test(rawSubj) ? rawSubj : `Re: ${rawSubj || '(无主题)'}`
    const sig = mail.getSignatureForSender(acc.id, acc.email)
    const quote = `\n\n—— 原始邮件 ——\n> ${(props.detail.bodyText || '').replace(/\n/g, '\n> ')}`
    const bodyText = sig ? `${text}\n\n-- \n${sig}${quote}` : `${text}${quote}`
    await mail.sendMailSafe({
      accountId: acc.id,
      from: acc.email,
      to: [toEmail],
      cc: [],
      bcc: [],
      subject,
      bodyText,
      inReplyTo: props.detail.messageId || props.detail.summary.messageId || null,
      references: (props.detail.messageId || props.detail.summary.messageId) ? [props.detail.messageId || props.detail.summary.messageId!] : []
    })
    quickReplyText.value = ''
    if (showHistorySidebar.value && historyActiveEmail.value) {
      loadHistoryFor(historyActiveEmail.value)
    }
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : '快速回复失败', 'error')
  } finally {
    quickReplySending.value = false
  }
}

const currentLabelIds = computed(() => {
  const id = props.detail?.summary.id
  if (!id) return []
  return mail.labelAssignments[id] || []
})

const assignedLabels = computed(() => {
  const set = new Set(currentLabelIds.value)
  return mail.labels.filter(l => set.has(l.id))
})

async function toggleLabelOnMessage(labelId: string) {
  if (!props.detail) return
  const id = props.detail.summary.id
  const current = new Set(currentLabelIds.value)
  if (current.has(labelId)) current.delete(labelId)
  else current.add(labelId)
  try {
    await mail.setMessageLabels(id, Array.from(current))
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : '更新标签失败', 'error')
  }
}

async function handleDirectRsvp(status: 'ACCEPTED' | 'TENTATIVE' | 'DECLINED') {
  if (!props.detail || rsvpSending.value) return
  rsvpSending.value = true
  try {
    await mail.sendCalendarRsvp(props.detail.summary.id, status)
  } catch (err) {
    // Fall back to editable RSVP compose if provider rejects direct submission
    mail.showToast(err instanceof Error ? err.message : '自动回执失败，已改为编辑回复', 'info')
    emit('rsvp', props.detail, status)
  } finally {
    rsvpSending.value = false
  }
}

async function handleDownloadRawEml() {
  if (!props.detail || loadingRaw.value) return
  loadingRaw.value = true
  try {
    const blob = await auth.api.downloadRawMessageBlob(props.detail.summary.id, false)
    const url = URL.createObjectURL(blob)
    const a = document.createElement('a')
    a.href = url
    a.download = `${(props.detail.summary.subject || 'message').slice(0, 40)}.eml`
    document.body.appendChild(a)
    a.click()
    a.remove()
    setTimeout(() => URL.revokeObjectURL(url), 10_000)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : '导出 .eml 失败', 'error')
  } finally {
    loadingRaw.value = false
  }
}

async function handleViewRawSource() {
  if (!props.detail || loadingRaw.value) return
  loadingRaw.value = true
  try {
    const blob = await auth.api.downloadRawMessageBlob(props.detail.summary.id, true)
    const text = await blob.text()
    rawSourceText.value = text.slice(0, 60_000)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : '读取原始邮件头失败', 'error')
  } finally {
    loadingRaw.value = false
  }
}

function handlePrint() {
  window.print()
}

async function handleUnsubscribe() {
  if (!props.detail || unsubscribing.value) return
  unsubscribing.value = true
  try {
    const res = await mail.unsubscribeMessage(props.detail.summary.id)
    if (!res.performed && res.method === 'URL' && res.target && /^https?:\/\//i.test(res.target)) {
      window.open(res.target, '_blank', 'noopener,noreferrer')
    }
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : '退订请求失败', 'error')
  } finally {
    unsubscribing.value = false
  }
}

const authBadge = computed(() => {
  const status = props.detail?.authStatus
  if (!status) return null
  const values = [status.spf, status.dkim, status.dmarc].filter(Boolean) as string[]
  if (values.length === 0) return null
  if (values.some(v => v === 'fail')) {
    return {
      ok: false,
      label: `安全提示：发件认证异常（SPF:${status.spf || '-'} DKIM:${status.dkim || '-'} DMARC:${status.dmarc || '-'}）`
    }
  }
  if (values.some(v => v === 'pass')) {
    return {
      ok: true,
      label: `已验证发件域（${[status.spf && `SPF:${status.spf}`, status.dkim && `DKIM:${status.dkim}`, status.dmarc && `DMARC:${status.dmarc}`].filter(Boolean).join(' · ')}）`
    }
  }
  return null
})

async function toggleMoveMenu() {
  showMoveMenu.value = !showMoveMenu.value
  if (showMoveMenu.value && props.detail?.summary.accountId) {
    loadingFolders.value = true
    try {
      accountFolders.value = await mail.loadFolders(props.detail.summary.accountId)
    } catch {
      accountFolders.value = []
    } finally {
      loadingFolders.value = false
    }
  }
}

function selectMoveFolder(folderPath: string) {
  if (!props.detail) return
  showMoveMenu.value = false
  emit('move', props.detail, folderPath)
}

function revokeBlobUrls() {
  for (const url of Object.values(cidBlobUrls.value)) {
    URL.revokeObjectURL(url)
  }
  cidBlobUrls.value = {}
  if (previewAttachment.value) {
    URL.revokeObjectURL(previewAttachment.value.url)
    previewAttachment.value = null
  }
}

async function loadCidImages(detail: MessageDetail) {
  revokeBlobUrls()
  showExternalImages.value = true
  preferPlainText.value = !detail.bodyHtml
  confirmDelete.value = false

  const inlineImages = (detail.attachments || []).filter(
    att => att.contentId && isImageAttachment(att.contentType, att.name)
  )
  if (inlineImages.length === 0) return

  const nextMap: Record<string, string> = {}
  await Promise.all(
    inlineImages.map(async (att) => {
      try {
        const msgId = att.downloadMessageId || detail.summary.id
        const blob = await auth.api.downloadAttachmentBlob(msgId, att.part)
        const url = URL.createObjectURL(blob)
        nextMap[att.contentId!] = url
      } catch {
        // leave missing indicator if inline image fails
      }
    })
  )
  cidBlobUrls.value = nextMap
}

watch(
  () => props.detail,
  (next, prev) => {
    if (next?.summary.id !== prev?.summary.id) {
      translationResult.value = null
      translateError.value = null
      translating.value = false
      showTranslated.value = true
      aiSummary.value = null
      aiSummaryError.value = null
      summarizing.value = false
      showAiReplyMenu.value = false
    }
    if (next) loadCidImages(next)
    else revokeBlobUrls()
  },
  { immediate: true }
)

onBeforeUnmount(() => {
  revokeBlobUrls()
})

const sanitized = computed(() => {
  const activeHtml = showingTranslation.value
    ? (translationResult.value?.translatedHtml || '')
    : (props.detail?.bodyHtml || '')
  if (!activeHtml) {
    return { html: '', blockedExternalImages: 0 }
  }
  return sanitizeMailHtml(activeHtml, {
    allowExternalImages: showExternalImages.value,
    cidMap: cidBlobUrls.value
  })
})

const downloadableAttachments = computed(() => {
  const list = props.detail?.attachments || []
  return list.filter(a => !(a.inline && a.contentId))
})

const detectedOtp = computed(() => {
  if (!props.detail) return null
  return extractVerificationCode(props.detail.summary.subject, props.detail.bodyText)
})

async function copyOtp(code: string) {
  try {
    await navigator.clipboard.writeText(code)
    mail.showToast(`已复制验证码：${code}`, 'success')
  } catch {
    mail.showToast(`验证码：${code}`, 'info')
  }
}

async function handleDownload(att: AttachmentView) {
  if (!props.detail) return
  downloadingPart.value = att.part
  try {
    const msgId = att.downloadMessageId || props.detail.summary.id
    const blob = await auth.api.downloadAttachmentBlob(msgId, att.part)
    const url = URL.createObjectURL(blob)
    const a = document.createElement('a')
    a.href = url
    a.download = att.name || 'attachment'
    document.body.appendChild(a)
    a.click()
    a.remove()
    setTimeout(() => URL.revokeObjectURL(url), 10_000)
  } finally {
    downloadingPart.value = null
  }
}

async function handlePreview(att: AttachmentView) {
  if (!props.detail) return
  downloadingPart.value = att.part
  try {
    if (previewAttachment.value) {
      URL.revokeObjectURL(previewAttachment.value.url)
      previewAttachment.value = null
    }
    const msgId = att.downloadMessageId || props.detail.summary.id
    const blob = await auth.api.downloadAttachmentBlob(msgId, att.part)
    const typedBlob = isPdfAttachment(att.contentType, att.name)
      ? new Blob([blob], { type: 'application/pdf' })
      : blob
    const url = URL.createObjectURL(typedBlob)
    previewAttachment.value = {
      name: att.name,
      url,
      kind: isPdfAttachment(att.contentType, att.name) ? 'pdf' : 'image'
    }
  } finally {
    downloadingPart.value = null
  }
}
</script>

<template>
  <div
    class="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-3 sm:p-6"
    @click.self="emit('close')"
  >
    <div
      class="flex max-h-[90vh] w-full overflow-hidden rounded-2xl border border-[#d4ded5] bg-white shadow-2xl transition-all"
      :class="showHistorySidebar ? 'max-w-6xl' : 'max-w-4xl'"
    >
      <div class="flex min-w-0 flex-1 flex-col overflow-hidden">
      <!-- History Back Banner -->
      <div
        v-if="historyBackStack.length > 0"
        class="flex items-center justify-between border-b border-[#bcd8c5] bg-[#eef8f1] px-5 py-2 text-xs text-[#145a46]"
      >
        <button
          type="button"
          class="font-semibold hover:underline"
          @click="popHistoryBack"
        >
          ← 返回上一封：{{ historyBackStack[historyBackStack.length - 1]?.summary.subject || '(无主题)' }}
        </button>
      </div>
      <!-- Header -->
      <div class="flex items-start justify-between gap-4 border-b border-[#d4ded5] bg-[#f6f8f2] px-5 py-4">
        <div class="min-w-0 flex-1">
          <h2 class="truncate text-lg font-bold text-[#142e2a]">
            {{ displayedSubject || (loading ? '正在加载邮件正文…' : '邮件正文') }}
          </h2>
          <div v-if="detail" class="mt-1.5 space-y-0.5 text-xs text-[#52635c]">
            <div><strong>发件人：</strong>{{ formatAddress(detail.summary.from) }}</div>
            <div v-if="detail.to?.length">
              <strong>收件人：</strong>{{ detail.to.map(formatAddress).join('、') }}
            </div>
            <div v-if="detail.cc?.length">
              <strong>抄送：</strong>{{ detail.cc.map(formatAddress).join('、') }}
            </div>
            <div class="flex flex-wrap items-center gap-1.5 pt-1" v-if="assignedLabels.length > 0">
              <span
                v-for="l in assignedLabels"
                :key="l.id"
                class="inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[10px] font-semibold text-white"
                :style="{ backgroundColor: l.color }"
              >
                {{ l.name }}
              </span>
            </div>
            <div class="flex flex-wrap items-center gap-3 pt-0.5">
              <span><strong>时间：</strong>{{ formatMailTime(detail.summary.receivedAt) }}</span>
              <span><strong>邮箱：</strong>{{ detail.summary.accountName }}（{{ detail.summary.accountEmail }}）</span>
              <span><strong>文件夹：</strong>{{ detail.summary.folder }}</span>
              <span
                v-if="authBadge"
                class="rounded-full px-2 py-0.5 text-[10px] font-semibold"
                :class="authBadge.ok ? 'bg-[#e8f3ea] text-[#145a46]' : 'bg-[#fdf5f2] text-[#8a3a26]'"
              >
                {{ authBadge.ok ? '✓ ' : '⚠ ' }}{{ authBadge.label }}
              </span>
            </div>
          </div>
        </div>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="emit('close')"
        >
          关闭
        </button>
      </div>

      <!-- Toolbar -->
      <div v-if="detail" class="flex flex-wrap items-center gap-2 border-b border-[#d4ded5] bg-white px-5 py-2.5 text-xs">
        <button
          type="button"
          class="rounded-lg bg-[#145a46] px-3 py-1.5 font-semibold text-white hover:bg-[#104b3b]"
          @click="emit('reply', detail)"
        >
          回复
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#145a46] bg-[#eef8f1] px-3 py-1.5 font-semibold text-[#145a46] hover:bg-[#d9eadf]"
          @click="toggleHistorySidebar"
        >
          {{ showHistorySidebar ? '收起往来历史' : '往来历史' }}
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#145a46] bg-white px-3 py-1.5 font-semibold text-[#145a46] hover:bg-[#e8f3ea]"
          @click="emit('replyAll', detail)"
        >
          回复全部
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-3 py-1.5 font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="emit('forward', detail)"
        >
          转发
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1.5 font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="emit('toggleSeen', detail)"
        >
          {{ detail.summary.unread ? '标为已读' : '标为未读' }}
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1.5 font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="emit('toggleStar', detail)"
        >
          {{ detail.summary.starred ? '★ 已收藏' : '☆ 收藏' }}
        </button>
        <button
          type="button"
          class="rounded-lg border px-2.5 py-1.5 font-semibold"
          :class="aiSummary ? 'border-[#145a46] bg-[#eef8f1] text-[#145a46]' : 'border-[#c3d3c6] bg-white text-[#142e2a] hover:bg-[#e9f1e9]'"
          :disabled="summarizing"
          @click="handleSummarize"
        >
          {{ summarizing ? '摘要中…' : aiSummary ? '收起摘要' : '✨ AI 摘要' }}
        </button>
        <button
          type="button"
          class="rounded-lg border px-2.5 py-1.5 font-semibold"
          :class="showingTranslation ? 'border-[#145a46] bg-[#eef8f1] text-[#145a46]' : 'border-[#c3d3c6] bg-white text-[#142e2a] hover:bg-[#e9f1e9]'"
          :disabled="translating"
          @click="toggleTranslate"
        >
          {{ translating ? '翻译中…' : showingTranslation ? '查看原文' : '翻译' }}
        </button>
        <button
          v-if="detail.bodyHtml"
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1.5 font-medium text-[#52635c] hover:bg-[#e9f1e9]"
          @click="preferPlainText = !preferPlainText"
        >
          {{ preferPlainText ? 'HTML' : '纯文本' }}
        </button>
        <div class="inline-flex items-center rounded-lg border border-[#c3d3c6] bg-white">
          <button
            type="button"
            class="px-2 py-1.5 text-xs font-semibold text-[#52635c] hover:bg-[#e9f1e9] disabled:opacity-40"
            title="缩小阅读字号"
            :disabled="readerFontScale <= 0.9"
            @click="adjustFontScale(-0.1)"
          >
            A-
          </button>
          <span class="border-x border-[#e6ede7] px-1.5 text-[11px] text-[#52635c]">{{ Math.round(readerFontScale * 100) }}%</span>
          <button
            type="button"
            class="px-2 py-1.5 text-xs font-semibold text-[#52635c] hover:bg-[#e9f1e9] disabled:opacity-40"
            title="放大阅读字号"
            :disabled="readerFontScale >= 1.3"
            @click="adjustFontScale(0.1)"
          >
            A+
          </button>
        </div>
        <div v-if="mail.labels.length > 0" class="relative">
          <button
            type="button"
            class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1.5 font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
            @click="showLabelMenu = !showLabelMenu"
          >
            标签 ▾
          </button>
          <div
            v-if="showLabelMenu"
            class="absolute left-0 z-20 mt-1 w-44 rounded-xl border border-[#d4ded5] bg-white py-1 shadow-lg"
          >
            <button
              v-for="label in mail.labels"
              :key="label.id"
              type="button"
              class="flex w-full items-center justify-between px-3 py-1.5 text-left text-xs hover:bg-[#e8f3ea]"
              @click="toggleLabelOnMessage(label.id)"
            >
              <span class="inline-flex items-center gap-1.5">
                <span class="h-2.5 w-2.5 rounded-full" :style="{ backgroundColor: label.color }" />
                <span>{{ label.name }}</span>
              </span>
              <span v-if="currentLabelIds.includes(label.id)" class="font-bold text-[#145a46]">✓</span>
            </button>
          </div>
        </div>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1.5 font-medium text-[#52635c] hover:bg-[#e9f1e9]"
          :disabled="loadingRaw"
          @click="handleDownloadRawEml"
        >
          导出 .eml
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1.5 font-medium text-[#52635c] hover:bg-[#e9f1e9]"
          :disabled="loadingRaw"
          @click="handleViewRawSource"
        >
          原始源码
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1.5 font-medium text-[#52635c] hover:bg-[#e9f1e9]"
          @click="handlePrint"
        >
          打印
        </button>
        <div class="ml-auto flex flex-wrap items-center gap-1.5">
          <button
            v-if="!detail.summary.inTrash && !isArchivedMail(detail.summary)"
            type="button"
            class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
            @click="emit('archive', detail)"
          >
            归档
          </button>
          <button
            v-if="!detail.summary.inTrash"
            type="button"
            class="rounded-lg border border-[#e3c4b8] bg-white px-2.5 py-1.5 font-medium text-[#8a3a26] hover:bg-[#fdf5f2]"
            @click="emit('spam', detail)"
          >
            垃圾邮件
          </button>
          <div class="relative">
            <button
              type="button"
              class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
              @click="toggleMoveMenu"
            >
              移动到 ▾
            </button>
            <div
              v-if="showMoveMenu"
              class="absolute right-0 z-20 mt-1 max-h-60 w-48 overflow-y-auto rounded-xl border border-[#d4ded5] bg-white py-1 shadow-lg"
            >
              <div v-if="loadingFolders" class="px-3 py-2 text-[#52635c]">加载文件夹…</div>
              <div v-else-if="accountFolders.length === 0" class="px-3 py-2 text-[#52635c]">暂无可选文件夹</div>
              <button
                v-for="folder in accountFolders"
                :key="folder.path"
                type="button"
                class="flex w-full items-center justify-between px-3 py-1.5 text-left text-xs text-[#142e2a] hover:bg-[#e8f3ea]"
                :disabled="folder.path === detail.summary.folder"
                @click="selectMoveFolder(folder.path)"
              >
                <span class="truncate">{{ folder.name }}</span>
                <span v-if="folder.path === detail.summary.folder" class="text-[10px] text-[#52635c]">当前</span>
              </button>
            </div>
          </div>
          <button
            v-if="allowTrash && !detail.summary.inTrash"
            type="button"
            class="rounded-lg border border-[#e3c4b8] bg-white px-2.5 py-1.5 font-medium text-[#8a3a26] hover:bg-[#fdf5f2]"
            @click="emit('trash', detail)"
          >
            移入垃圾箱
          </button>
          <template v-if="allowPermanentDelete && detail.summary.inTrash">
            <button
              v-if="!confirmDelete"
              type="button"
              class="rounded-lg border border-[#d6907e] bg-[#fdf5f2] px-3 py-1.5 font-semibold text-[#8a3a26] hover:bg-[#f9e5de]"
              @click="confirmDelete = true"
            >
              永久删除
            </button>
            <div v-else class="flex items-center gap-1.5">
              <span class="max-w-xs break-words text-[#8a3a26]">
                将从 {{ detail.summary.accountEmail }} 永久删除「{{ detail.summary.subject }}」，无法恢复。确认删除？
              </span>
              <button
                type="button"
                class="rounded-lg bg-[#a83824] px-2.5 py-1 font-semibold text-white hover:bg-[#8c2c1b]"
                @click="emit('permanentDelete', detail)"
              >
                确认永久删除
              </button>
              <button
                type="button"
                class="rounded-lg border border-[#c3d3c6] px-2 py-1 text-[#52635c]"
                @click="confirmDelete = false"
              >
                取消
              </button>
            </div>
          </template>
        </div>
      </div>

      <!-- One-click OTP copy bar -->
      <div
        v-if="detail && detectedOtp"
        class="flex items-center justify-between gap-3 border-b border-[#b9d8c4] bg-[#eef8f1] px-5 py-2 text-xs text-[#145a46]"
      >
        <span>检测到验证码：<strong class="font-mono text-sm tracking-wider">{{ detectedOtp }}</strong></span>
        <button
          type="button"
          class="rounded-lg bg-[#145a46] px-3 py-1 font-semibold text-white hover:bg-[#104b3b]"
          @click="copyOtp(detectedOtp)"
        >
          复制验证码
        </button>
      </div>

      <!-- One-Click Unsubscribe banner (RFC 8058) -->
      <div
        v-if="detail?.unsubscribe"
        class="flex items-center justify-between gap-3 border-b border-[#d4ded5] bg-[#f6f8f2] px-5 py-2 text-xs text-[#52635c]"
      >
        <span>这是一封订阅/通知邮件，发件方提供了标准退订通道。</span>
        <button
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-3 py-1 font-semibold text-[#142e2a] hover:bg-[#e9f1e9] disabled:opacity-60"
          :disabled="unsubscribing"
          @click="handleUnsubscribe"
        >
          {{ unsubscribing ? '提交中…' : detail.unsubscribe.oneClick ? '一键退订' : '退订此发件人' }}
        </button>
      </div>

      <!-- Calendar Invite (.ics) Card -->
      <div
        v-if="detail?.calendarInvite"
        class="border-b border-[#bcd8c5] bg-[#eef8f1] px-5 py-3 text-xs text-[#142e2a]"
      >
        <div class="flex flex-wrap items-start justify-between gap-3">
          <div class="space-y-0.5">
            <div class="text-sm font-bold text-[#145a46]">📅 会议邀请：{{ detail.calendarInvite.summary }}</div>
            <div v-if="detail.calendarInvite.start">
              <strong>时间：</strong>{{ detail.calendarInvite.start }}
              <span v-if="detail.calendarInvite.end"> — {{ detail.calendarInvite.end }}</span>
            </div>
            <div v-if="detail.calendarInvite.location"><strong>地点：</strong>{{ detail.calendarInvite.location }}</div>
            <div v-if="detail.calendarInvite.organizer"><strong>组织者：</strong>{{ detail.calendarInvite.organizer }}</div>
          </div>
          <div class="flex items-center gap-1.5">
            <button
              type="button"
              class="rounded-lg bg-[#145a46] px-2.5 py-1 font-semibold text-white hover:bg-[#104b3b] disabled:opacity-60"
              :disabled="rsvpSending"
              @click="handleDirectRsvp('ACCEPTED')"
            >
              {{ rsvpSending ? '回执中…' : '接受' }}
            </button>
            <button
              type="button"
              class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 font-medium text-[#142e2a] hover:bg-[#e9f1e9] disabled:opacity-60"
              :disabled="rsvpSending"
              @click="handleDirectRsvp('TENTATIVE')"
            >
              待定
            </button>
            <button
              type="button"
              class="rounded-lg border border-[#e3c4b8] bg-white px-2.5 py-1 font-medium text-[#8a3a26] hover:bg-[#fdf5f2] disabled:opacity-60"
              :disabled="rsvpSending"
              @click="handleDirectRsvp('DECLINED')"
            >
              拒绝
            </button>
          </div>
        </div>
      </div>

      <!-- External image notice -->
      <div
        v-if="detail && !preferPlainText && sanitized.blockedExternalImages > 0 && !showExternalImages"
        class="flex items-center justify-between gap-3 border-b border-[#e5dec9] bg-[#fbf8ee] px-5 py-2 text-xs text-[#6e5624]"
      >
        <span>为保护隐私，已默认拦截 {{ sanitized.blockedExternalImages }} 张外部远程图片。</span>
        <button
          type="button"
          class="rounded-md border border-[#d7c89c] bg-white px-2.5 py-1 font-semibold text-[#5b451a] hover:bg-[#f5efd9]"
          @click="showExternalImages = true"
        >
          显示外部图片
        </button>
      </div>

      <!-- Body -->
      <div class="min-h-0 flex-1 overflow-y-auto px-5 py-4">
        <!-- AI Summary Card -->
        <div
          v-if="detail && (summarizing || aiSummary || aiSummaryError)"
          class="mb-4 rounded-xl border border-[#bcd8c5] bg-[#eef8f1] p-3.5 text-xs text-[#142e2a]"
        >
          <div class="flex items-center justify-between gap-2">
            <span class="font-bold text-[#145a46]">✨ AI 邮件摘要</span>
            <button
              type="button"
              class="rounded-md border border-[#c3d3c6] bg-white px-2 py-0.5 text-[11px] text-[#52635c] hover:bg-[#e9f1e9]"
              @click="aiSummary = null; aiSummaryError = null; summarizing = false"
            >
              收起
            </button>
          </div>
          <div v-if="summarizing" class="mt-2 text-[#52635c]">正在提炼邮件要点与待办…</div>
          <div v-else-if="aiSummaryError" class="mt-2 text-[#8a3a26]">{{ aiSummaryError }}</div>
          <div v-else-if="aiSummary" class="mt-2 space-y-2">
            <p class="text-sm font-semibold leading-relaxed text-[#142e2a]">{{ aiSummary.summary }}</p>
            <ul v-if="aiSummary.keyPoints.length" class="list-disc space-y-1 pl-4 text-[#1f3b36]">
              <li v-for="(pt, idx) in aiSummary.keyPoints" :key="idx">{{ pt }}</li>
            </ul>
            <div v-if="aiSummary.actionItems.length" class="flex flex-wrap gap-1.5 pt-1">
              <span
                v-for="(act, idx) in aiSummary.actionItems"
                :key="idx"
                class="rounded-md border border-[#b9cabd] bg-white px-2 py-0.5 font-semibold text-[#145a46]"
              >
                ✓ {{ act }}
              </span>
            </div>
          </div>
        </div>

        <!-- Compact in-place translation bar -->
        <div
          v-if="detail && (translating || translationResult || translateError)"
          class="mb-4 flex flex-wrap items-center justify-between gap-2 rounded-xl border border-[#bcd8c5] bg-[#eef8f1] px-3.5 py-2 text-xs text-[#142e2a]"
        >
          <div class="flex flex-wrap items-center gap-2">
            <template v-if="translating">
              <span class="font-semibold text-[#145a46]">正在翻译当前邮件…</span>
            </template>
            <template v-else-if="translateError">
              <span class="text-[#8a3a26]">{{ translateError }}</span>
              <button
                type="button"
                class="rounded-md border border-[#d6907e] bg-white px-2 py-0.5 font-semibold text-[#8a3a26] hover:bg-[#fdf5f2]"
                @click="handleTranslate(translateTargetLang)"
              >
                重试
              </button>
            </template>
            <template v-else-if="translationResult">
              <span class="font-semibold text-[#145a46]">{{ showingTranslation ? '已译为' : '当前为原文' }}</span>
              <select
                :value="translateTargetLang"
                :disabled="translating"
                class="rounded-md border border-[#b9cabd] bg-white px-2 py-0.5 text-xs text-[#142e2a]"
                @change="handleTranslate(($event.target as HTMLSelectElement).value)"
              >
                <option v-for="lang in translateLanguages" :key="lang.code" :value="lang.code">
                  {{ lang.label }}
                </option>
              </select>
              <button
                type="button"
                class="rounded-md border border-[#b9cabd] bg-white px-2 py-0.5 font-medium text-[#145a46] hover:bg-[#e9f1e9]"
                @click="showTranslated = !showTranslated"
              >
                {{ showingTranslation ? '查看原文' : '查看译文' }}
              </button>
              <span v-if="translationResult.truncated" class="text-[11px] text-[#52635c]">
                · 已译前 16,000 字
              </span>
            </template>
          </div>
          <button
            type="button"
            class="rounded-md border border-[#c3d3c6] bg-white px-2 py-0.5 text-xs text-[#52635c] hover:bg-[#e9f1e9]"
            @click="translationResult = null; translateError = null; translating = false; showTranslated = true"
          >
            关闭
          </button>
        </div>

        <div v-if="loading" class="py-12 text-center text-sm text-[#52635c]">
          正在从后端读取邮件正文…
        </div>
        <div v-else-if="error" class="rounded-xl border border-[#e3c4b8] bg-[#fdf5f2] p-4 text-sm text-[#8a3a26]">
          {{ error }}
        </div>
        <template v-else-if="detail">
          <!-- Same-Subject Thread Accordion -->
          <div
            v-if="sameSubjectSiblings.length > 0"
            class="mb-4 overflow-hidden rounded-xl border border-[#d4ded5] bg-[#f6f8f2] text-xs"
          >
            <button
              type="button"
              class="flex w-full items-center justify-between px-3.5 py-2.5 font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
              @click="threadExpanded = !threadExpanded"
            >
              <span>同主题往来 · 另有 {{ sameSubjectSiblings.length }} 封邮件</span>
              <span class="text-[#52635c]">{{ threadExpanded ? '收起 ▲' : '展开 ▼' }}</span>
            </button>
            <div v-if="threadExpanded" class="divide-y divide-[#e6ede7] border-t border-[#d4ded5] bg-white">
              <button
                v-for="sib in sameSubjectSiblings"
                :key="sib.id"
                type="button"
                class="flex w-full items-center justify-between gap-3 px-3.5 py-2 text-left hover:bg-[#f6f8f2]"
                @click="openThreadSibling(sib.id)"
              >
                <div class="min-w-0 flex-1">
                  <div class="truncate font-semibold text-[#142e2a]">
                    {{ sib.from?.name || sib.from?.email }}
                  </div>
                  <div class="truncate text-[#52635c]">{{ sib.subject }}</div>
                </div>
                <span class="shrink-0 text-[11px] text-[#52635c]">{{ formatMailTime(sib.receivedAt) }}</span>
              </button>
            </div>
          </div>
          <div
            v-if="!preferPlainText && sanitized.html"
            class="mail-html-body overflow-x-auto leading-relaxed text-[#142e2a]"
            :style="{ fontSize: `${Math.round(14 * readerFontScale)}px` }"
            v-html="sanitized.html"
          />
          <pre
            v-else
            class="whitespace-pre-wrap break-words font-sans leading-relaxed text-[#142e2a]"
            :style="{ fontSize: `${Math.round(14 * readerFontScale)}px` }"
          >{{ displayedPlainBody }}</pre>

          <!-- Attachments -->
          <div v-if="downloadableAttachments.length > 0" class="mt-6 border-t border-[#d4ded5] pt-4">
            <div class="mb-2 text-xs font-bold text-[#142e2a]">
              附件（{{ downloadableAttachments.length }}）
            </div>
            <div class="flex flex-wrap gap-2">
              <div
                v-for="att in downloadableAttachments"
                :key="att.part"
                class="flex items-center gap-2 rounded-xl border border-[#d4ded5] bg-[#f6f8f2] px-3 py-2 text-xs"
              >
                <div class="max-w-[14rem] truncate font-medium text-[#142e2a]" :title="att.name">
                  {{ att.name }}
                </div>
                <span class="text-[#52635c]">{{ formatBytes(att.size) }}</span>
                <button
                  v-if="isImageAttachment(att.contentType, att.name) || isPdfAttachment(att.contentType, att.name)"
                  type="button"
                  class="rounded border border-[#b9cabd] bg-white px-2 py-0.5 font-medium text-[#145a46] hover:bg-[#e9f1e9]"
                  :disabled="downloadingPart === att.part"
                  @click="handlePreview(att)"
                >
                  预览
                </button>
                <button
                  type="button"
                  class="rounded bg-[#145a46] px-2 py-0.5 font-medium text-white hover:bg-[#104b3b]"
                  :disabled="downloadingPart === att.part"
                  @click="handleDownload(att)"
                >
                  {{ downloadingPart === att.part ? '…' : '下载' }}
                </button>
              </div>
            </div>
          </div>

          <!-- Inline attachment preview -->
          <div v-if="previewAttachment" class="mt-4 rounded-xl border border-[#d4ded5] bg-[#f6f8f2] p-3">
            <div class="mb-2 flex items-center justify-between text-xs font-semibold text-[#142e2a]">
              <span>预览：{{ previewAttachment.name }}</span>
              <button
                type="button"
                class="text-[#52635c] hover:text-[#142e2a]"
                @click="previewAttachment && URL.revokeObjectURL(previewAttachment.url); previewAttachment = null"
              >
                关闭预览
              </button>
            </div>
            <img
              v-if="previewAttachment.kind === 'image'"
              :src="previewAttachment.url"
              :alt="previewAttachment.name"
              class="max-h-[60vh] max-w-full rounded-lg border border-[#d4ded5]"
            >
            <iframe
              v-else
              :src="previewAttachment.url"
              class="h-[60vh] w-full rounded-lg border border-[#d4ded5] bg-white"
              title="PDF 附件预览"
            />
          </div>
        </template>
      </div>
      <!-- Raw MIME Source overlay -->
      <div
        v-if="rawSourceText !== null"
        class="border-t border-[#d4ded5] bg-[#101916] p-4 text-xs text-[#d6e6de]"
      >
        <div class="mb-2 flex items-center justify-between">
          <span class="font-semibold">原始邮件头与 MIME 源码（前 60 KB）</span>
          <button
            type="button"
            class="rounded border border-white/25 px-2 py-0.5 text-[11px] hover:bg-white/10"
            @click="rawSourceText = null"
          >
            收起源码
          </button>
        </div>
        <pre class="max-h-60 overflow-auto whitespace-pre-wrap break-all font-mono text-[11px] leading-relaxed">{{ rawSourceText }}</pre>
      </div>
      <!-- Bottom Quick-Reply Bar -->
      <div
        v-if="detail"
        class="no-print flex items-end gap-2 border-t border-[#d4ded5] bg-[#f6f8f2] px-4 py-2.5"
      >
        <textarea
          v-model="quickReplyText"
          rows="1"
          :placeholder="`快速回复给 ${detail.summary.from?.name || detail.summary.from?.email}… (⌘/Ctrl+Enter 发送)`"
          class="max-h-28 flex-1 resize-none rounded-xl border border-[#c3d3c6] bg-white px-3 py-2 text-xs text-[#142e2a] outline-none focus:border-[#145a46]"
          @keydown.meta.enter.prevent="sendQuickReply"
          @keydown.ctrl.enter.prevent="sendQuickReply"
        />
        <div class="relative">
          <button
            type="button"
            class="rounded-lg border border-[#145a46] bg-[#eef8f1] px-2.5 py-2 text-xs font-semibold text-[#145a46] hover:bg-[#d9eadf] disabled:opacity-50"
            :disabled="draftingAiReply"
            title="AI 根据邮件内容智能生成回复草稿"
            @click="showAiReplyMenu = !showAiReplyMenu"
          >
            {{ draftingAiReply ? '拟稿中…' : '✨ AI 拟回复' }}
          </button>
          <div
            v-if="showAiReplyMenu"
            class="absolute bottom-full right-0 z-30 mb-1.5 w-40 rounded-xl border border-[#d4ded5] bg-white py-1 text-xs text-[#142e2a] shadow-xl"
          >
            <button type="button" class="block w-full px-3 py-1.5 text-left hover:bg-[#e8f3ea]" @click="handleAiReplyDraft('POLITE_CONFIRM')">👍 礼貌确认</button>
            <button type="button" class="block w-full px-3 py-1.5 text-left hover:bg-[#e8f3ea]" @click="handleAiReplyDraft('ASK_DETAILS')">❓ 询问细节</button>
            <button type="button" class="block w-full px-3 py-1.5 text-left hover:bg-[#e8f3ea]" @click="handleAiReplyDraft('DECLINE')">🙏 委婉谢绝</button>
            <button type="button" class="block w-full px-3 py-1.5 text-left hover:bg-[#e8f3ea]" @click="handleAiReplyDraft('BRIEF')">⚡ 一句话回复</button>
            <button type="button" class="block w-full px-3 py-1.5 text-left hover:bg-[#e8f3ea]" @click="handleAiReplyDraft('CUSTOM')">✏️ 自定义要求…</button>
          </div>
        </div>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-2 text-xs font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
          title="展开完整写信器"
          @click="emit('reply', detail)"
        >
          完整写信
        </button>
        <button
          type="button"
          :disabled="quickReplySending || !quickReplyText.trim()"
          class="rounded-lg bg-[#145a46] px-3.5 py-2 text-xs font-semibold text-white hover:bg-[#104b3b] disabled:opacity-50"
          @click="sendQuickReply"
        >
          {{ quickReplySending ? '发送中…' : '回复' }}
        </button>
      </div>
      </div>

      <!-- Right-hand Contact History Sidebar -->
      <aside
        v-if="showHistorySidebar && detail"
        class="no-print flex w-80 shrink-0 flex-col border-l border-[#d4ded5] bg-[#f6f8f2]"
      >
        <div class="flex items-center justify-between border-b border-[#d4ded5] px-4 py-3">
          <div class="min-w-0">
            <div class="text-xs font-bold text-[#142e2a]">
              往来历史 ({{ mergedHistoryEntries.length }})
            </div>
            <div class="truncate text-[11px] text-[#52635c]">
              {{ historyActiveEmail }}
            </div>
          </div>
          <button
            type="button"
            class="text-xs text-[#52635c] hover:text-[#142e2a]"
            @click="showHistorySidebar = false"
          >
            ✕
          </button>
        </div>

        <div v-if="historyParticipants.length > 1" class="flex flex-wrap gap-1 border-b border-[#e6ede7] px-3 py-2">
          <button
            v-for="p in historyParticipants"
            :key="p.email"
            type="button"
            class="rounded-full px-2 py-0.5 text-[11px] font-medium"
            :class="historyActiveEmail === p.email ? 'bg-[#145a46] text-white' : 'bg-white text-[#52635c] border border-[#d4ded5]'"
            @click="loadHistoryFor(p.email)"
          >
            {{ p.name || p.email }}
          </button>
        </div>

        <div class="flex gap-1 border-b border-[#e6ede7] px-3 py-2 text-[11px]">
          <button
            v-for="tab in [{ k: 'ALL', l: '全部' }, { k: 'IN', l: '收到' }, { k: 'OUT', l: '发出' }, { k: 'ATTACH', l: '含附件' }]"
            :key="tab.k"
            type="button"
            class="rounded-md px-2 py-1 font-medium"
            :class="historyFilter === tab.k ? 'bg-[#e8f3ea] text-[#145a46]' : 'text-[#52635c] hover:bg-white'"
            @click="historyFilter = tab.k as any"
          >
            {{ tab.l }}
          </button>
        </div>

        <div class="min-h-0 flex-1 overflow-y-auto divide-y divide-[#e6ede7] bg-white">
          <div v-if="historyLoading" class="p-6 text-center text-xs text-[#52635c]">
            正在加载往来历史…
          </div>
          <div v-else-if="filteredHistoryEntries.length === 0" class="p-6 text-center text-xs text-[#52635c]">
            暂无匹配的往来邮件，可点击下方检索远端历史。
          </div>
          <button
            v-for="item in filteredHistoryEntries"
            :key="item.id"
            type="button"
            class="block w-full px-3.5 py-2.5 text-left transition hover:bg-[#f6f8f2]"
            :class="item.summary.id === detail.summary.id ? 'bg-[#e8f3ea]' : ''"
            @click="item.summary.id !== detail.summary.id && openHistoryItem(item)"
          >
            <div class="flex items-center justify-between gap-1 text-[10px]">
              <div class="flex items-center gap-1">
                <span
                  class="rounded px-1.5 py-0.5 font-semibold"
                  :class="item.outgoing ? 'bg-[#e8f3ea] text-[#145a46]' : 'bg-[#edf2ee] text-[#52635c]'"
                >
                  {{ item.outgoing ? '发出' : '收到' }}
                </span>
                <span v-if="item.summary.id === detail.summary.id" class="font-bold text-[#145a46]">当前</span>
                <span v-else-if="item.sameSubject" class="text-[#145a46]">同主题</span>
              </div>
              <span class="text-[#52635c]">{{ formatMailTime(item.summary.receivedAt) }}</span>
            </div>
            <div class="mt-1 line-clamp-2 text-xs font-semibold text-[#142e2a]">
              {{ item.summary.subject || '(无主题)' }}
            </div>
            <div class="mt-0.5 truncate text-[10px] text-[#52635c]">
              {{ item.summary.accountName }}
            </div>
          </button>
        </div>

        <div class="border-t border-[#d4ded5] p-3">
          <button
            type="button"
            :disabled="historySearchingRemote"
            class="w-full rounded-lg border border-[#c3d3c6] bg-white px-3 py-1.5 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9] disabled:opacity-50"
            @click="searchRemoteOlderHistory"
          >
            {{ historySearchingRemote ? '正在检索远端历史…' : '搜索远端更早历史' }}
          </button>
        </div>
      </aside>
    </div>
  </div>
</template>

<style scoped>
.mail-html-body :deep(img) {
  max-width: 100%;
  height: auto;
}
.mail-html-body :deep(table) {
  max-width: 100%;
  border-collapse: collapse;
}
.mail-html-body :deep(a) {
  color: #145a46;
  text-decoration: underline;
}
</style>
