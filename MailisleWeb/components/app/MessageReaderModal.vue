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
  isPdfAttachment,
  splitQuotedText
} from '~/utils/format'
import { sanitizeMailHtml } from '~/utils/mailHtml'

const props = defineProps<{
  detail: MessageDetail | null
  loading?: boolean
  error?: string | null
  allowTrash?: boolean
  allowPermanentDelete?: boolean
  inline?: boolean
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
const { t, isZh } = useI18n()

const showExternalImages = ref(true)
const ui = useUiPrefs()
const preferPlainText = ref(false)
const forceLightCanvas = ref(false)
const cidBlobUrls = ref<Record<string, string>>({})
const downloadingPart = ref<string | null>(null)
const downloadingZip = ref(false)
const previewAttachment = ref<{
  name: string
  url?: string
  kind: 'image' | 'pdf' | 'document'
  format?: string
  text?: string
  truncated?: boolean
  note?: string | null
} | null>(null)
const activeSheetIndex = ref(0)

const DOCUMENT_PREVIEW_EXTS = new Set([
  'docx', 'xlsx', 'csv', 'tsv', 'txt', 'md', 'markdown',
  'json', 'xml', 'ics', 'ical', 'log', 'yaml', 'yml', 'ini', 'sql'
])

function isDocumentPreviewable(contentType: string, name: string): boolean {
  const mime = (contentType || '').split(';')[0].trim().toLowerCase()
  const ext = (name || '').split('.').pop()?.toLowerCase() || ''
  if (mime === 'application/vnd.openxmlformats-officedocument.wordprocessingml.document') return true
  if (mime === 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet') return true
  if (mime.startsWith('text/') || mime === 'application/json' || mime === 'application/xml' || mime === 'application/ics') return true
  return DOCUMENT_PREVIEW_EXTS.has(ext)
}

function isPreviewableAttachment(att: AttachmentView): boolean {
  return isImageAttachment(att.contentType, att.name)
    || isPdfAttachment(att.contentType, att.name)
    || isDocumentPreviewable(att.contentType, att.name)
}

function parseDelimitedLine(line: string, delimiter: string): string[] {
  if (delimiter === '\t') return line.split('\t')
  const cells: string[] = []
  let current = ''
  let inQuotes = false
  for (let i = 0; i < line.length; i++) {
    const ch = line[i]
    if (ch === '"') {
      if (inQuotes && line[i + 1] === '"') {
        current += '"'
        i++
      } else {
        inQuotes = !inQuotes
      }
    } else if (ch === delimiter && !inQuotes) {
      cells.push(current)
      current = ''
    } else {
      current += ch
    }
  }
  cells.push(current)
  return cells
}

const previewSheets = computed<Array<{ title: string; rows: string[][] }>>(() => {
  const prev = previewAttachment.value
  if (!prev || prev.kind !== 'document' || !prev.text) return []
  const fmt = (prev.format || '').toLowerCase()
  if (fmt === 'xlsx') {
    const sheets: Array<{ title: string; rows: string[][] }> = []
    let title = t('Sheet 1', '工作表 1')
    let rows: string[][] = []
    for (const line of prev.text.split('\n')) {
      if (line.startsWith('## ')) {
        if (rows.length > 0) {
          sheets.push({ title, rows })
          rows = []
        }
        title = line.slice(3).trim() || title
      } else if (line.trim()) {
        rows.push(line.split('\t'))
      }
    }
    if (rows.length > 0) sheets.push({ title, rows })
    return sheets
  }
  if (fmt === 'csv' || fmt === 'tsv') {
    const delim = fmt === 'tsv' ? '\t' : ','
    const rows = prev.text
      .split(/\r?\n/)
      .filter(l => l.trim().length > 0)
      .slice(0, 300)
      .map(l => parseDelimitedLine(l, delim))
    return rows.length > 0 ? [{ title: prev.name, rows }] : []
  }
  return []
})

function closeAttachmentPreview() {
  if (previewAttachment.value?.url) {
    URL.revokeObjectURL(previewAttachment.value.url)
  }
  previewAttachment.value = null
  activeSheetIndex.value = 0
}

async function copyPreviewText() {
  const text = previewAttachment.value?.text
  if (!text) return
  try {
    await navigator.clipboard.writeText(text)
    mail.showToast(t('Copied extracted document text', '已复制文档提取文本'), 'success')
  } catch {
    mail.showToast(t('Copy failed; please select text manually', '复制失败，请手动选中复制'), 'info')
  }
}
const confirmDelete = ref(false)
watch([() => props.detail?.summary.id, () => props.allowPermanentDelete], () => { confirmDelete.value = false })
const showMoveMenu = ref(false)
const showLabelMenu = ref(false)
const showMoreMenu = ref(false)
const showSenderRuleForm = ref(false)
const senderRuleName = ref('')
const senderRuleMatchFrom = ref('')
const senderRuleMarkRead = ref(false)
const senderRuleArchive = ref(true)
const senderRuleTrash = ref(false)
const senderRuleLabelId = ref('')
const senderRuleRunNow = ref(true)
const senderRuleSaving = ref(false)

function openSenderRuleForm() {
  if (!props.detail?.summary.from?.email) return
  const from = props.detail.summary.from
  senderRuleMatchFrom.value = from.email.trim()
  senderRuleName.value = t(`From ${from.name || from.email}`, `来自 ${from.name || from.email}`)
  senderRuleMarkRead.value = false
  senderRuleArchive.value = true
  senderRuleTrash.value = false
  senderRuleLabelId.value = ''
  senderRuleRunNow.value = true
  showSenderRuleForm.value = true
}

async function submitSenderRule() {
  const matchFrom = senderRuleMatchFrom.value.trim()
  if (!matchFrom || senderRuleSaving.value) return
  if (!senderRuleMarkRead.value && !senderRuleArchive.value && !senderRuleTrash.value && !senderRuleLabelId.value) {
    mail.showToast(t('Select at least one rule action', '请至少选择一项规则动作'), 'info')
    return
  }
  senderRuleSaving.value = true
  try {
    await mail.createRule({
      name: senderRuleName.value.trim() || matchFrom,
      enabled: true,
      matchFrom,
      matchSubject: '',
      matchBody: '',
      matchHasAttachment: false,
      actionMarkRead: senderRuleMarkRead.value,
      actionArchive: senderRuleArchive.value,
      actionSpam: false,
      actionTrash: senderRuleTrash.value,
      actionLabelId: senderRuleLabelId.value || null
    })
    showSenderRuleForm.value = false
    if (senderRuleRunNow.value) {
      await mail.runRulesNow()
    }
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to create rule', '创建规则失败'), 'error')
  } finally {
    senderRuleSaving.value = false
  }
}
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

function closeReaderMenus() {
  showMoreMenu.value = false
  showMoveMenu.value = false
  showLabelMenu.value = false
  showAiReplyMenu.value = false
}

function onReaderKeydown(e: KeyboardEvent) {
  if (e.key !== 'Escape') return
  if (previewAttachment.value) {
    e.preventDefault()
    e.stopImmediatePropagation()
    closeAttachmentPreview()
  } else if (showSenderRuleForm.value) {
    e.preventDefault()
    e.stopImmediatePropagation()
    showSenderRuleForm.value = false
  } else if (rawSourceText.value !== null) {
    e.preventDefault()
    e.stopImmediatePropagation()
    rawSourceText.value = null
  } else if (showMoreMenu.value || showMoveMenu.value || showLabelMenu.value || showAiReplyMenu.value) {
    e.preventDefault()
    e.stopImmediatePropagation()
    closeReaderMenus()
  }
}

onMounted(() => {
  try {
    const saved = Number(localStorage.getItem('mailisle_reader_font_scale'))
    if (Number.isFinite(saved) && saved >= 0.9 && saved <= 1.3) readerFontScale.value = saved
  } catch {}
  window.addEventListener('keydown', onReaderKeydown, true)
  window.addEventListener('click', closeReaderMenus)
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
const translateTargetLang = ref<string>(isZh.value ? 'zh-CN' : 'en')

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
      text: extractPlainForTranslate(props.detail),
      language: isZh.value ? 'zh-CN' : 'en-US'
    })
  } catch (err) {
    aiSummaryError.value = err instanceof Error ? err.message : t('Failed to generate AI summary', 'AI 摘要生成失败')
  } finally {
    summarizing.value = false
  }
}

async function handleAiReplyDraft(tone: string) {
  showAiReplyMenu.value = false
  if (!props.detail || draftingAiReply.value) return
  let instruction = ''
  if (tone === 'CUSTOM') {
    const input = window.prompt(t('Tell AI how you want to reply to this email:', '告诉 AI 你想如何回复这封邮件：'))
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
      instruction,
      language: isZh.value ? 'zh-CN' : 'en-US'
    })
    if (res.draftText) {
      quickReplyText.value = res.draftText
      mail.showToast(t('AI reply draft generated. Please review before sending.', '已生成 AI 回复草稿，请核对后发送'), 'success')
    }
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to generate AI reply', 'AI 拟回复失败'), 'error')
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

const showQuotedPlain = ref(false)

const displayedPlainBody = computed(() => {
  if (showingTranslation.value && translationResult.value?.translatedText) {
    return translationResult.value.translatedText
  }
  return props.detail?.bodyText || t('(No body content)', '(无正文内容)')
})

const plainBodyParts = computed(() => splitQuotedText(displayedPlainBody.value))

watch(() => props.detail?.summary.id, () => {
  showQuotedPlain.value = false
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
    translateError.value = err instanceof Error ? err.message : t('Translation failed, please try again later', '翻译失败，请稍后重试')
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
  return (s || '').trim().replace(/^((re|fwd?|fw|\u56de\u590d|\u8f6c\u53d1)\s*[:：]\s*)+/gi, '').trim().toLowerCase()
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
    mail.showToast(err instanceof Error ? err.message : t('Failed to load contact history', '加载往来历史失败'), 'error')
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
    mail.showToast(err instanceof Error ? err.message : t('Failed to open history message', '打开历史邮件失败'), 'error')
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
    mail.showToast(err instanceof Error ? err.message : t('Failed to open thread message', '打开同主题邮件失败'), 'error')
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
    mail.showToast(
      found.length
        ? t(`Fetched ${found.length} older message(s) from server`, `已从远端拉取 ${found.length} 封更早邮件`)
        : t('No older messages found on server', '暂未发现更多远端历史邮件'),
      'info'
    )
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
    const subject = /^(re|\u56de\u590d)\s*[:：]/i.test(rawSubj) ? rawSubj : `Re: ${rawSubj || t('(No subject)', '(无主题)')}`
    const sig = mail.getSignatureForSender(acc.id, acc.email)
    const quoteHeader = t('\n\n--- Original Message ---\n> ', '\n\n—— 原始邮件 ——\n> ')
    const quote = `${quoteHeader}${(props.detail.bodyText || '').replace(/\n/g, '\n> ')}`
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
    mail.showToast(err instanceof Error ? err.message : t('Quick reply failed', '快速回复失败'), 'error')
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
    mail.showToast(err instanceof Error ? err.message : t('Failed to update labels', '更新标签失败'), 'error')
  }
}

async function handleDirectRsvp(status: 'ACCEPTED' | 'TENTATIVE' | 'DECLINED') {
  if (!props.detail || rsvpSending.value) return
  rsvpSending.value = true
  try {
    await mail.sendCalendarRsvp(props.detail.summary.id, status)
  } catch (err) {
    // Fall back to editable RSVP compose if provider rejects direct submission
    mail.showToast(err instanceof Error ? err.message : t('Auto-RSVP failed, switched to editable reply', '自动回执失败，已改为编辑回复'), 'info')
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
    mail.showToast(err instanceof Error ? err.message : t('Failed to export .eml', '导出 .eml 失败'), 'error')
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
    mail.showToast(err instanceof Error ? err.message : t('Failed to load raw message headers', '读取原始邮件头失败'), 'error')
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
    mail.showToast(err instanceof Error ? err.message : t('Unsubscribe request failed', '退订请求失败'), 'error')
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
      label: t(
        `Security notice: sender auth failed (SPF:${status.spf || '-'} DKIM:${status.dkim || '-'} DMARC:${status.dmarc || '-'})`,
        `安全提示：发件认证异常（SPF:${status.spf || '-'} DKIM:${status.dkim || '-'} DMARC:${status.dmarc || '-'}）`
      )
    }
  }
  if (values.some(v => v === 'pass')) {
    const details = [status.spf && `SPF:${status.spf}`, status.dkim && `DKIM:${status.dkim}`, status.dmarc && `DMARC:${status.dmarc}`].filter(Boolean).join(' · ')
    return {
      ok: true,
      label: t(`Verified sender domain (${details})`, `已验证发件域（${details}）`)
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
    if (previewAttachment.value.url) {
      URL.revokeObjectURL(previewAttachment.value.url)
    }
    previewAttachment.value = null
    activeSheetIndex.value = 0
  }
}

async function loadCidImages(detail: MessageDetail) {
  revokeBlobUrls()
  showExternalImages.value = true
  preferPlainText.value = !detail.bodyHtml
  forceLightCanvas.value = false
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
  window.removeEventListener('keydown', onReaderKeydown, true)
  window.removeEventListener('click', closeReaderMenus)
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
    mail.showToast(t(`Copied verification code: ${code}`, `已复制验证码：${code}`), 'success')
  } catch {
    mail.showToast(t(`Verification code: ${code}`, `验证码：${code}`), 'info')
  }
}

async function handleDownloadAllZip() {
  if (!props.detail || downloadingZip.value || downloadableAttachments.value.length < 2) return
  downloadingZip.value = true
  try {
    const blob = await auth.api.downloadAttachmentsZipBlob(props.detail.summary.id)
    const url = URL.createObjectURL(blob)
    const a = document.createElement('a')
    a.href = url
    const slug = (props.detail.summary.subject || 'mail')
      .replace(/[\\/:*?"<>|\r\n\t]+/g, ' ')
      .trim()
      .slice(0, 40) || 'mail'
    a.download = `${slug}-attachments.zip`
    document.body.appendChild(a)
    a.click()
    a.remove()
    setTimeout(() => URL.revokeObjectURL(url), 10_000)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to download attachments ZIP', '打包下载附件失败'), 'error')
  } finally {
    downloadingZip.value = false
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
    closeAttachmentPreview()
    const msgId = att.downloadMessageId || props.detail.summary.id
    if (isImageAttachment(att.contentType, att.name) || isPdfAttachment(att.contentType, att.name)) {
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
      return
    }
    const res = await auth.api.previewAttachment(msgId, att.part)
    previewAttachment.value = {
      name: res.name || att.name,
      kind: 'document',
      format: res.format,
      text: res.text,
      truncated: res.truncated,
      note: res.note
    }
    activeSheetIndex.value = 0
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to preview attachment', '附件预览失败'), 'error')
  } finally {
    downloadingPart.value = null
  }
}
</script>

<template>
  <div
    :class="
      inline
        ? 'flex h-full min-h-0 min-w-0 flex-1 overflow-hidden bg-white'
        : 'fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-3 sm:p-6'
    "
    @click.self="!inline && emit('close')"
  >
    <div
      class="flex w-full overflow-hidden bg-white transition-all"
      :class="
        inline
          ? 'h-full min-h-0'
          : ['max-h-[90vh] rounded-2xl border border-[#d4ded5] shadow-2xl', showHistorySidebar ? 'max-w-6xl' : 'max-w-4xl']
      "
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
          {{ t('← Back to previous: ', '← 返回上一封：') }}{{ historyBackStack[historyBackStack.length - 1]?.summary.subject || t('(No subject)', '(无主题)') }}
        </button>
      </div>
      <!-- Header -->
      <div class="flex items-start justify-between gap-3 border-b border-[#d4ded5] bg-[#f6f8f2] px-5 py-3">
        <div class="min-w-0 flex-1">
          <h2 class="truncate text-base font-bold text-[#142e2a] sm:text-lg">
            {{ displayedSubject || (loading ? t('Loading message…', '正在加载邮件正文…') : t('Message', '邮件正文')) }}
          </h2>
          <div v-if="detail" class="mt-1 space-y-0.5 text-xs text-[#52635c]">
            <div class="flex flex-wrap items-center gap-2">
              <span><strong>{{ t('From: ', '发件人：') }}</strong>{{ formatAddress(detail.summary.from) }}</span>
              <button
                v-if="detail.summary.from?.email"
                type="button"
                class="rounded-md border border-[#c3d3c6] bg-white px-1.5 py-0.5 text-[10px] font-medium text-[#145a46] hover:bg-[#e8f3ea]"
                :title="t('Create an automation rule for this sender', '为该发件人一键创建自动整理规则')"
                @click="openSenderRuleForm"
              >
                {{ t('⚙ Rule', '⚙ 建规则') }}
              </button>
            </div>
            <div v-if="detail.to?.length">
              <strong>{{ t('To: ', '收件人：') }}</strong>{{ detail.to.map(formatAddress).join(isZh ? '、' : ', ') }}
            </div>
            <div v-if="detail.cc?.length">
              <strong>{{ t('Cc: ', '抄送：') }}</strong>{{ detail.cc.map(formatAddress).join(isZh ? '、' : ', ') }}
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
              <span><strong>{{ t('Date: ', '时间：') }}</strong>{{ formatMailTime(detail.summary.receivedAt) }}</span>
              <span><strong>{{ t('Account: ', '邮箱：') }}</strong>{{ detail.summary.accountName }} ({{ detail.summary.accountEmail }})</span>
              <span><strong>{{ t('Folder: ', '文件夹：') }}</strong>{{ detail.summary.folder }}</span>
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
          class="shrink-0 rounded-lg border border-[#c3d3c6] bg-white px-2 py-1 text-xs font-semibold text-[#52635c] hover:bg-[#e9f1e9] hover:text-[#142e2a]"
          :title="inline ? t('Close reader pane', '关闭阅读面板') : t('Close (Esc)', '关闭 (Esc)')"
          @click="emit('close')"
        >
          {{ inline ? '✕' : t('Close', '关闭') }}
        </button>
      </div>

      <!-- Streamlined Primary Toolbar -->
      <div v-if="detail" class="flex flex-wrap items-center gap-1.5 border-b border-[#d4ded5] bg-white px-5 py-2 text-xs">
        <button
          type="button"
          class="rounded-lg bg-[#145a46] px-3 py-1.5 font-semibold text-white hover:bg-[#104b3b]"
          @click="emit('reply', detail)"
        >
          {{ t('Reply', '回复') }}
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="emit('replyAll', detail)"
        >
          {{ t('Reply All', '回复全部') }}
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="emit('forward', detail)"
        >
          {{ t('Forward', '转发') }}
        </button>

        <span class="mx-0.5 hidden h-4 w-px bg-[#d4ded5] sm:inline-block" />

        <button
          v-if="!detail.summary.inTrash && !isArchivedMail(detail.summary)"
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
          :title="t('Archive (E)', '归档 (E)')"
          @click="emit('archive', detail)"
        >
          {{ t('Archive', '归档') }}
        </button>
        <button
          v-if="allowTrash && !detail.summary.inTrash"
          type="button"
          class="rounded-lg border border-[#e3c4b8] bg-white px-2.5 py-1.5 font-medium text-[#8a3a26] hover:bg-[#fdf5f2]"
          @click="emit('trash', detail)"
        >
          {{ t('Trash', '删除') }}
        </button>
        <template v-if="allowPermanentDelete && detail.summary.inTrash">
          <button
            v-if="!confirmDelete"
            type="button"
            class="rounded-lg border border-[#d6907e] bg-[#fdf5f2] px-2.5 py-1.5 font-semibold text-[#8a3a26] hover:bg-[#f9e5de]"
            @click="confirmDelete = true"
          >
            {{ t('Delete Forever', '永久删除') }}
          </button>
          <div v-else class="flex flex-wrap items-center gap-1.5">
            <span class="max-w-xs break-words text-[#8a3a26]">
              {{ t(
                `Permanently delete "${detail.summary.subject}"?`,
                `永久删除「${detail.summary.subject}」？无法恢复。`
              ) }}
            </span>
            <button
              type="button"
              class="rounded-lg bg-[#a83824] px-2.5 py-1 font-semibold text-white hover:bg-[#8c2c1b]"
              @click="emit('permanentDelete', detail)"
            >
              {{ t('Confirm', '确认删除') }}
            </button>
            <button
              type="button"
              class="rounded-lg border border-[#c3d3c6] px-2 py-1 text-[#52635c]"
              @click="confirmDelete = false"
            >
              {{ t('Cancel', '取消') }}
            </button>
          </div>
        </template>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2 py-1.5 font-medium hover:bg-[#e9f1e9]"
          :class="detail.summary.starred ? 'text-[#b57c16]' : 'text-[#52635c]'"
          :title="detail.summary.starred ? t('Remove star', '取消收藏') : t('Add star', '收藏邮件')"
          @click="emit('toggleStar', detail)"
        >
          {{ detail.summary.starred ? '★' : '☆' }}
        </button>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1.5 font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="emit('toggleSeen', detail)"
        >
          {{ detail.summary.unread ? t('Read', '标已读') : t('Unread', '标未读') }}
        </button>
        <div class="relative">
          <button
            type="button"
            class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
            @click.stop="showMoreMenu = false; showLabelMenu = false; toggleMoveMenu()"
          >
            {{ t('Move ▾', '移动 ▾') }}
          </button>
          <div
            v-if="showMoveMenu"
            class="absolute left-0 z-20 mt-1 max-h-60 w-48 overflow-y-auto rounded-xl border border-[#d4ded5] bg-white py-1 shadow-lg"
            @click.stop
          >
            <div v-if="loadingFolders" class="px-3 py-2 text-[#52635c]">{{ t('Loading folders…', '加载文件夹…') }}</div>
            <div v-else-if="accountFolders.length === 0" class="px-3 py-2 text-[#52635c]">{{ t('No folders available', '暂无可选文件夹') }}</div>
            <button
              v-for="folder in accountFolders"
              :key="folder.path"
              type="button"
              class="flex w-full items-center justify-between px-3 py-1.5 text-left text-xs text-[#142e2a] hover:bg-[#e8f3ea]"
              :disabled="folder.path === detail.summary.folder"
              @click="selectMoveFolder(folder.path)"
            >
              <span class="truncate">{{ folder.name }}</span>
              <span v-if="folder.path === detail.summary.folder" class="text-[10px] text-[#52635c]">{{ t('Current', '当前') }}</span>
            </button>
          </div>
        </div>

        <div class="ml-auto flex flex-wrap items-center gap-1.5">
          <button
            type="button"
            class="rounded-lg border px-2.5 py-1.5 font-semibold"
            :class="aiSummary ? 'border-[#145a46] bg-[#eef8f1] text-[#145a46]' : 'border-[#c3d3c6] bg-white text-[#142e2a] hover:bg-[#e9f1e9]'"
            :disabled="summarizing"
            @click="handleSummarize"
          >
            {{ summarizing ? t('…', '摘要中…') : aiSummary ? t('Hide AI', '收起摘要') : t('✨ Summary', '✨ 摘要') }}
          </button>
          <button
            type="button"
            class="rounded-lg border px-2.5 py-1.5 font-semibold"
            :class="showingTranslation ? 'border-[#145a46] bg-[#eef8f1] text-[#145a46]' : 'border-[#c3d3c6] bg-white text-[#142e2a] hover:bg-[#e9f1e9]'"
            :disabled="translating"
            @click="toggleTranslate"
          >
            {{ translating ? t('…', '翻译中…') : showingTranslation ? t('Original', '原文') : t('Translate', '翻译') }}
          </button>
          <button
            type="button"
            class="rounded-lg border px-2.5 py-1.5 font-semibold"
            :class="showHistorySidebar ? 'border-[#145a46] bg-[#eef8f1] text-[#145a46]' : 'border-[#c3d3c6] bg-white text-[#142e2a] hover:bg-[#e9f1e9]'"
            @click="toggleHistorySidebar"
          >
            {{ t('History', '往来') }}
          </button>

          <!-- Overflow Menu for Display, Labels, Spam, Rules & Export -->
          <div class="relative">
            <button
              type="button"
              class="rounded-lg border px-2.5 py-1.5 font-semibold transition"
              :class="showMoreMenu ? 'border-[#145a46] bg-[#e8f3ea] text-[#145a46]' : 'border-[#c3d3c6] bg-white text-[#52635c] hover:bg-[#e9f1e9]'"
              :title="t('More reading & message actions', '更多阅读与邮件操作')"
              @click.stop="showMoreMenu = !showMoreMenu; showMoveMenu = false; showLabelMenu = false"
            >
              ···
            </button>
            <div
              v-if="showMoreMenu"
              class="absolute right-0 z-30 mt-1.5 w-60 rounded-xl border border-[#c3d3c6] bg-white py-1.5 text-xs text-[#142e2a] shadow-xl"
              @click.stop
            >
              <!-- Reading Display Controls -->
              <div class="flex items-center justify-between px-3 py-1.5">
                <span class="text-[11px] font-medium text-[#52635c]">{{ t('Text Size', '阅读字号') }}</span>
                <div class="inline-flex items-center rounded-lg border border-[#c3d3c6] bg-[#f6f8f2]">
                  <button
                    type="button"
                    class="px-2 py-0.5 text-xs font-semibold text-[#52635c] hover:bg-[#e9f1e9] disabled:opacity-40"
                    :disabled="readerFontScale <= 0.9"
                    @click="adjustFontScale(-0.1)"
                  >
                    A-
                  </button>
                  <span class="border-x border-[#e6ede7] px-1.5 text-[11px] text-[#52635c]">{{ Math.round(readerFontScale * 100) }}%</span>
                  <button
                    type="button"
                    class="px-2 py-0.5 text-xs font-semibold text-[#52635c] hover:bg-[#e9f1e9] disabled:opacity-40"
                    :disabled="readerFontScale >= 1.3"
                    @click="adjustFontScale(0.1)"
                  >
                    A+
                  </button>
                </div>
              </div>
              <button
                v-if="detail.bodyHtml"
                type="button"
                class="flex w-full items-center justify-between px-3 py-1.5 text-left hover:bg-[#e8f3ea]"
                @click="preferPlainText = !preferPlainText; showMoreMenu = false"
              >
                <span>{{ preferPlainText ? t('View Rich HTML', '切换 HTML 排版') : t('View Plain Text', '切换纯文本视图') }}</span>
              </button>
              <button
                v-if="ui.isDark.value && detail.bodyHtml && !preferPlainText"
                type="button"
                class="flex w-full items-center justify-between px-3 py-1.5 text-left hover:bg-[#e8f3ea]"
                @click="forceLightCanvas = !forceLightCanvas; showMoreMenu = false"
              >
                <span>{{ forceLightCanvas ? t('Return to Dark Canvas', '恢复深色背景') : t('Light Reading Canvas', '浅底阅读原文') }}</span>
              </button>

              <!-- Labels -->
              <template v-if="mail.labels.length > 0">
                <div class="my-1 border-t border-[#e6ede7]" />
                <div class="px-3 py-1 text-[10px] font-semibold uppercase tracking-wide text-[#52635c]">
                  {{ t('Labels', '标签') }}
                </div>
                <button
                  v-for="label in mail.labels"
                  :key="label.id"
                  type="button"
                  class="flex w-full items-center justify-between px-3 py-1.5 text-left hover:bg-[#e8f3ea]"
                  @click="toggleLabelOnMessage(label.id)"
                >
                  <span class="inline-flex items-center gap-1.5">
                    <span class="h-2.5 w-2.5 rounded-full" :style="{ backgroundColor: label.color }" />
                    <span>{{ label.name }}</span>
                  </span>
                  <span v-if="currentLabelIds.includes(label.id)" class="font-bold text-[#145a46]">✓</span>
                </button>
              </template>

              <!-- Organize & Source -->
              <div class="my-1 border-t border-[#e6ede7]" />
              <button
                v-if="detail.summary.from?.email"
                type="button"
                class="flex w-full items-center justify-between px-3 py-1.5 text-left hover:bg-[#e8f3ea]"
                @click="showMoreMenu = false; openSenderRuleForm()"
              >
                <span>{{ t('Create Rule from Sender…', '为此发件人创建规则…') }}</span>
              </button>
              <button
                v-if="!detail.summary.inTrash"
                type="button"
                class="flex w-full items-center justify-between px-3 py-1.5 text-left text-[#8a3a26] hover:bg-[#fdf5f2]"
                @click="showMoreMenu = false; emit('spam', detail)"
              >
                <span>{{ t('Report Spam', '标记为垃圾邮件') }}</span>
              </button>
              <div class="my-1 border-t border-[#e6ede7]" />
              <button
                type="button"
                class="flex w-full items-center justify-between px-3 py-1.5 text-left hover:bg-[#e8f3ea]"
                :disabled="loadingRaw"
                @click="showMoreMenu = false; handleDownloadRawEml()"
              >
                <span>{{ t('Export .eml', '导出 .eml 原始文件') }}</span>
              </button>
              <button
                type="button"
                class="flex w-full items-center justify-between px-3 py-1.5 text-left hover:bg-[#e8f3ea]"
                :disabled="loadingRaw"
                @click="showMoreMenu = false; handleViewRawSource()"
              >
                <span>{{ t('View Raw Source', '查看原始邮件源码') }}</span>
              </button>
              <button
                type="button"
                class="flex w-full items-center justify-between px-3 py-1.5 text-left hover:bg-[#e8f3ea]"
                @click="showMoreMenu = false; handlePrint()"
              >
                <span>{{ t('Print Message', '打印邮件') }}</span>
              </button>
            </div>
          </div>
        </div>
      </div>

      <!-- One-click Sender Automation Rule Form -->
      <div
        v-if="showSenderRuleForm && detail"
        class="border-b border-[#bcd8c5] bg-[#eef8f1] px-5 py-3 text-xs text-[#142e2a]"
      >
        <div class="mb-2 flex items-center justify-between">
          <span class="font-bold text-[#145a46]">{{ t('⚙ Create Automation Rule from Sender', '⚙ 为此发件人创建自动规则') }}</span>
          <button type="button" class="text-[#52635c] hover:text-[#142e2a]" @click="showSenderRuleForm = false">✕</button>
        </div>
        <div class="grid gap-2 sm:grid-cols-2">
          <input
            v-model="senderRuleName"
            type="text"
            :placeholder="t('Rule name', '规则名称')"
            class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-xs"
          >
          <input
            v-model="senderRuleMatchFrom"
            type="text"
            :placeholder="t('Sender email or @domain', '发件人邮箱或 @域名')"
            class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-xs"
          >
        </div>
        <div class="mt-2 flex flex-wrap items-center gap-3">
          <label class="inline-flex items-center gap-1">
            <input v-model="senderRuleMarkRead" type="checkbox">
            {{ t('Mark read', '标为已读') }}
          </label>
          <label class="inline-flex items-center gap-1">
            <input
              v-model="senderRuleArchive"
              type="checkbox"
              @change="senderRuleArchive && (senderRuleTrash = false)"
            >
            {{ t('Auto-archive', '自动归档') }}
          </label>
          <label class="inline-flex items-center gap-1">
            <input
              v-model="senderRuleTrash"
              type="checkbox"
              @change="senderRuleTrash && (senderRuleArchive = false)"
            >
            {{ t('Move to Trash', '移入垃圾箱') }}
          </label>
          <select
            v-if="mail.labels.length > 0"
            v-model="senderRuleLabelId"
            class="rounded-md border border-[#b9cabd] bg-white px-2 py-1 text-xs"
          >
            <option value="">{{ t('No label', '不打标签') }}</option>
            <option v-for="l in mail.labels" :key="l.id" :value="l.id">🏷 {{ l.name }}</option>
          </select>
          <label class="inline-flex items-center gap-1 text-[#52635c]">
            <input v-model="senderRuleRunNow" type="checkbox">
            {{ t('Apply to inbox now', '立即对收件箱生效') }}
          </label>
          <button
            type="button"
            class="ml-auto rounded-lg bg-[#145a46] px-3 py-1 font-semibold text-white hover:bg-[#104b3b] disabled:opacity-50"
            :disabled="senderRuleSaving"
            @click="submitSenderRule"
          >
            {{ senderRuleSaving ? t('Saving…', '保存中…') : t('Create Rule', '创建规则') }}
          </button>
        </div>
      </div>

      <!-- One-click OTP copy bar -->
      <div
        v-if="detail && detectedOtp"
        class="flex items-center justify-between gap-3 border-b border-[#b9d8c4] bg-[#eef8f1] px-5 py-2 text-xs text-[#145a46]"
      >
        <span>{{ t('Verification code detected: ', '检测到验证码：') }}<strong class="font-mono text-sm tracking-wider">{{ detectedOtp }}</strong></span>
        <button
          type="button"
          class="rounded-lg bg-[#145a46] px-3 py-1 font-semibold text-white hover:bg-[#104b3b]"
          @click="copyOtp(detectedOtp)"
        >
          {{ t('Copy Code', '复制验证码') }}
        </button>
      </div>

      <!-- One-Click Unsubscribe banner (RFC 8058) -->
      <div
        v-if="detail?.unsubscribe"
        class="flex items-center justify-between gap-3 border-b border-[#d4ded5] bg-[#f6f8f2] px-5 py-2 text-xs text-[#52635c]"
      >
        <span>{{ t('This is a subscription or notification email with a standard unsubscribe link.', '这是一封订阅/通知邮件，发件方提供了标准退订通道。') }}</span>
        <button
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-3 py-1 font-semibold text-[#142e2a] hover:bg-[#e9f1e9] disabled:opacity-60"
          :disabled="unsubscribing"
          @click="handleUnsubscribe"
        >
          {{ unsubscribing ? t('Submitting…', '提交中…') : detail.unsubscribe.oneClick ? t('One-Click Unsubscribe', '一键退订') : t('Unsubscribe', '退订此发件人') }}
        </button>
      </div>

      <!-- Calendar Invite (.ics) Card -->
      <div
        v-if="detail?.calendarInvite"
        class="border-b border-[#bcd8c5] bg-[#eef8f1] px-5 py-3 text-xs text-[#142e2a]"
      >
        <div class="flex flex-wrap items-start justify-between gap-3">
          <div class="space-y-0.5">
            <div class="text-sm font-bold text-[#145a46]">{{ t('📅 Calendar Invite: ', '📅 会议邀请：') }}{{ detail.calendarInvite.summary }}</div>
            <div v-if="detail.calendarInvite.start">
              <strong>{{ t('Time: ', '时间：') }}</strong>{{ detail.calendarInvite.start }}
              <span v-if="detail.calendarInvite.end"> — {{ detail.calendarInvite.end }}</span>
            </div>
            <div v-if="detail.calendarInvite.location"><strong>{{ t('Location: ', '地点：') }}</strong>{{ detail.calendarInvite.location }}</div>
            <div v-if="detail.calendarInvite.organizer"><strong>{{ t('Organizer: ', '组织者：') }}</strong>{{ detail.calendarInvite.organizer }}</div>
          </div>
          <div class="flex items-center gap-1.5">
            <button
              type="button"
              class="rounded-lg bg-[#145a46] px-2.5 py-1 font-semibold text-white hover:bg-[#104b3b] disabled:opacity-60"
              :disabled="rsvpSending"
              @click="handleDirectRsvp('ACCEPTED')"
            >
              {{ rsvpSending ? t('Sending…', '回执中…') : t('Accept', '接受') }}
            </button>
            <button
              type="button"
              class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 font-medium text-[#142e2a] hover:bg-[#e9f1e9] disabled:opacity-60"
              :disabled="rsvpSending"
              @click="handleDirectRsvp('TENTATIVE')"
            >
              {{ t('Maybe', '待定') }}
            </button>
            <button
              type="button"
              class="rounded-lg border border-[#e3c4b8] bg-white px-2.5 py-1 font-medium text-[#8a3a26] hover:bg-[#fdf5f2] disabled:opacity-60"
              :disabled="rsvpSending"
              @click="handleDirectRsvp('DECLINED')"
            >
              {{ t('Decline', '拒绝') }}
            </button>
          </div>
        </div>
      </div>

      <!-- External image notice -->
      <div
        v-if="detail && !preferPlainText && sanitized.blockedExternalImages > 0 && !showExternalImages"
        class="flex items-center justify-between gap-3 border-b border-[#e5dec9] bg-[#fbf8ee] px-5 py-2 text-xs text-[#6e5624]"
      >
        <span>{{ t(`Blocked ${sanitized.blockedExternalImages} remote image(s) to protect your privacy.`, `为保护隐私，已默认拦截 ${sanitized.blockedExternalImages} 张外部远程图片。`) }}</span>
        <button
          type="button"
          class="rounded-md border border-[#d7c89c] bg-white px-2.5 py-1 font-semibold text-[#5b451a] hover:bg-[#f5efd9]"
          @click="showExternalImages = true"
        >
          {{ t('Load Images', '显示外部图片') }}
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
            <span class="font-bold text-[#145a46]">{{ t('✨ AI Email Summary', '✨ AI 邮件摘要') }}</span>
            <button
              type="button"
              class="rounded-md border border-[#c3d3c6] bg-white px-2 py-0.5 text-[11px] text-[#52635c] hover:bg-[#e9f1e9]"
              @click="aiSummary = null; aiSummaryError = null; summarizing = false"
            >
              {{ t('Hide', '收起') }}
            </button>
          </div>
          <div v-if="summarizing" class="mt-2 text-[#52635c]">{{ t('Extracting key points and action items…', '正在提炼邮件要点与待办…') }}</div>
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
              <span class="font-semibold text-[#145a46]">{{ t('Translating message…', '正在翻译当前邮件…') }}</span>
            </template>
            <template v-else-if="translateError">
              <span class="text-[#8a3a26]">{{ translateError }}</span>
              <button
                type="button"
                class="rounded-md border border-[#d6907e] bg-white px-2 py-0.5 font-semibold text-[#8a3a26] hover:bg-[#fdf5f2]"
                @click="handleTranslate(translateTargetLang)"
              >
                {{ t('Retry', '重试') }}
              </button>
            </template>
            <template v-else-if="translationResult">
              <span class="font-semibold text-[#145a46]">{{ showingTranslation ? t('Translated to', '已译为') : t('Viewing original', '当前为原文') }}</span>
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
                {{ showingTranslation ? t('Show Original', '查看原文') : t('Show Translation', '查看译文') }}
              </button>
              <span v-if="translationResult.truncated" class="text-[11px] text-[#52635c]">
                {{ t('· Translated first 16,000 chars', '· 已译前 16,000 字') }}
              </span>
            </template>
          </div>
          <button
            type="button"
            class="rounded-md border border-[#c3d3c6] bg-white px-2 py-0.5 text-xs text-[#52635c] hover:bg-[#e9f1e9]"
            @click="translationResult = null; translateError = null; translating = false; showTranslated = true"
          >
            {{ t('Close', '关闭') }}
          </button>
        </div>

        <div v-if="loading" class="py-12 text-center text-sm text-[#52635c]">
          {{ t('Loading message body from server…', '正在从后端读取邮件正文…') }}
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
              <span>{{ t(`Same-subject thread · ${sameSubjectSiblings.length} other message(s)`, `同主题往来 · 另有 ${sameSubjectSiblings.length} 封邮件`) }}</span>
              <span class="text-[#52635c]">{{ threadExpanded ? t('Collapse ▲', '收起 ▲') : t('Expand ▼', '展开 ▼') }}</span>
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
            :class="{ 'mail-light-paper': forceLightCanvas && ui.isDark.value }"
            :style="{ fontSize: `${Math.round(14 * readerFontScale)}px` }"
            v-html="sanitized.html"
          />
          <div v-else class="space-y-3">
            <pre
              class="whitespace-pre-wrap break-words font-sans leading-relaxed text-[#142e2a]"
              :style="{ fontSize: `${Math.round(14 * readerFontScale)}px` }"
            >{{ plainBodyParts.main }}</pre>
            <div v-if="plainBodyParts.quoted" class="pt-1">
              <button
                type="button"
                class="rounded-md border border-[#c3d3c6] bg-[#f6f8f2] px-2.5 py-1 text-xs font-semibold text-[#52635c] hover:bg-[#e9f1e9] hover:text-[#142e2a]"
                @click="showQuotedPlain = !showQuotedPlain"
              >
                {{ showQuotedPlain ? t('Hide quoted text ▲', '隐藏引用内容 ▲') : t('Show quoted text …', '展开引用内容 …') }}
              </button>
              <pre
                v-if="showQuotedPlain"
                class="mt-2 whitespace-pre-wrap break-words border-l-2 border-[#b9cabd] pl-3 font-sans text-xs leading-relaxed text-[#52635c]"
              >{{ plainBodyParts.quoted }}</pre>
            </div>
          </div>

          <!-- Attachments -->
          <div v-if="downloadableAttachments.length > 0" class="mt-6 border-t border-[#d4ded5] pt-4">
            <div class="mb-2 flex flex-wrap items-center justify-between gap-2">
              <span class="text-xs font-bold text-[#142e2a]">
                {{ t(`Attachments (${downloadableAttachments.length})`, `附件（${downloadableAttachments.length}）`) }}
              </span>
              <button
                v-if="downloadableAttachments.length >= 2"
                type="button"
                class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 text-[11px] font-semibold text-[#145a46] hover:bg-[#e8f3ea] disabled:opacity-50"
                :disabled="downloadingZip"
                @click="handleDownloadAllZip"
              >
                {{ downloadingZip ? t('Packaging ZIP…', '打包中…') : t('⬇ Download all (ZIP)', '⬇ 全部打包下载 (ZIP)') }}
              </button>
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
                  v-if="isPreviewableAttachment(att)"
                  type="button"
                  class="rounded border border-[#b9cabd] bg-white px-2 py-0.5 font-medium text-[#145a46] hover:bg-[#e9f1e9]"
                  :disabled="downloadingPart === att.part"
                  @click="handlePreview(att)"
                >
                  {{ downloadingPart === att.part ? '…' : t('Preview', '预览') }}
                </button>
                <button
                  type="button"
                  class="rounded bg-[#145a46] px-2 py-0.5 font-medium text-white hover:bg-[#104b3b]"
                  :disabled="downloadingPart === att.part"
                  @click="handleDownload(att)"
                >
                  {{ downloadingPart === att.part ? '…' : t('Download', '下载') }}
                </button>
              </div>
            </div>
          </div>

          <!-- Inline attachment preview -->
          <div v-if="previewAttachment" class="mt-4 rounded-xl border border-[#d4ded5] bg-[#f6f8f2] p-3">
            <div class="mb-2 flex flex-wrap items-center justify-between gap-2 text-xs font-semibold text-[#142e2a]">
              <div class="flex items-center gap-2">
                <span>{{ t('Preview: ', '预览：') }}{{ previewAttachment.name }}</span>
                <span
                  v-if="previewAttachment.format"
                  class="rounded bg-[#e8f3ea] px-1.5 py-0.5 font-mono text-[10px] uppercase text-[#145a46]"
                >
                  {{ previewAttachment.format }}
                </span>
                <span v-if="previewAttachment.truncated" class="text-[11px] font-normal text-[#52635c]">
                  {{ t('(Truncated preview; download for full file)', '（仅展示前 32,000 字，下载查看原文件）') }}
                </span>
              </div>
              <div class="flex items-center gap-2">
                <button
                  v-if="previewAttachment.kind === 'document' && previewAttachment.text"
                  type="button"
                  class="rounded border border-[#b9cabd] bg-white px-2 py-0.5 text-[11px] font-medium text-[#145a46] hover:bg-[#e9f1e9]"
                  @click="copyPreviewText"
                >
                  {{ t('Copy text', '复制文本') }}
                </button>
                <button
                  type="button"
                  class="text-[#52635c] hover:text-[#142e2a]"
                  @click="closeAttachmentPreview"
                >
                  {{ t('Close Preview', '关闭预览') }}
                </button>
              </div>
            </div>
            <img
              v-if="previewAttachment.kind === 'image' && previewAttachment.url"
              :src="previewAttachment.url"
              :alt="previewAttachment.name"
              class="max-h-[60vh] max-w-full rounded-lg border border-[#d4ded5]"
            >
            <iframe
              v-else-if="previewAttachment.kind === 'pdf' && previewAttachment.url"
              :src="previewAttachment.url"
              class="h-[60vh] w-full rounded-lg border border-[#d4ded5] bg-white"
              :title="t('PDF Attachment Preview', 'PDF 附件预览')"
            />
            <div v-else-if="previewAttachment.kind === 'document'" class="space-y-2">
              <div v-if="previewSheets.length > 0" class="space-y-2">
                <div v-if="previewSheets.length > 1" class="flex flex-wrap gap-1">
                  <button
                    v-for="(sheet, sIdx) in previewSheets"
                    :key="sIdx"
                    type="button"
                    class="rounded-md border px-2 py-1 text-[11px] font-semibold"
                    :class="activeSheetIndex === sIdx ? 'border-[#145a46] bg-[#145a46] text-white' : 'border-[#c3d3c6] bg-white text-[#142e2a] hover:bg-[#e9f1e9]'"
                    @click="activeSheetIndex = sIdx"
                  >
                    {{ sheet.title }}
                  </button>
                </div>
                <div class="max-h-[55vh] overflow-auto rounded-lg border border-[#d4ded5] bg-white">
                  <table class="min-w-full border-collapse text-left text-xs text-[#142e2a]">
                    <tbody>
                      <tr
                        v-for="(row, rIdx) in (previewSheets[activeSheetIndex]?.rows || [])"
                        :key="rIdx"
                        :class="rIdx === 0 ? 'sticky top-0 bg-[#eef8f1] font-semibold' : rIdx % 2 === 1 ? 'bg-white' : 'bg-[#f9fbf9]'"
                      >
                        <td
                          v-for="(cell, cIdx) in row"
                          :key="cIdx"
                          class="whitespace-pre-wrap border border-[#e3ebe4] px-2.5 py-1.5 align-top"
                        >
                          {{ cell }}
                        </td>
                      </tr>
                    </tbody>
                  </table>
                </div>
              </div>
              <pre
                v-else-if="previewAttachment.text"
                class="max-h-[55vh] overflow-auto whitespace-pre-wrap break-words rounded-lg border border-[#d4ded5] bg-white p-4 text-xs leading-relaxed text-[#142e2a]"
                :class="['json', 'xml', 'ics', 'text', 'yaml'].includes((previewAttachment.format || '').toLowerCase()) ? 'font-mono' : 'font-sans'"
              >{{ previewAttachment.text }}</pre>
              <div v-else class="rounded-lg border border-[#d4ded5] bg-white p-4 text-xs text-[#52635c]">
                {{ previewAttachment.note || t('No extractable text in this document.', '未在该文档中提取到可显示的文本内容。') }}
              </div>
            </div>
          </div>
        </template>
      </div>
      <!-- Raw MIME Source overlay -->
      <div
        v-if="rawSourceText !== null"
        class="border-t border-[#d4ded5] bg-[#101916] p-4 text-xs text-[#d6e6de]"
      >
        <div class="mb-2 flex items-center justify-between">
          <span class="font-semibold">{{ t('Raw Message Headers & MIME Source (first 60 KB)', '原始邮件头与 MIME 源码（前 60 KB）') }}</span>
          <button
            type="button"
            class="rounded border border-white/25 px-2 py-0.5 text-[11px] hover:bg-white/10"
            @click="rawSourceText = null"
          >
            {{ t('Hide Source', '收起源码') }}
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
          :placeholder="t(
            `Quick reply to ${detail.summary.from?.name || detail.summary.from?.email}… (⌘/Ctrl+Enter to send)`,
            `快速回复给 ${detail.summary.from?.name || detail.summary.from?.email}… (⌘/Ctrl+Enter 发送)`
          )"
          class="max-h-28 flex-1 resize-none rounded-xl border border-[#c3d3c6] bg-white px-3 py-2 text-xs text-[#142e2a] outline-none focus:border-[#145a46]"
          @keydown.meta.enter.prevent="sendQuickReply"
          @keydown.ctrl.enter.prevent="sendQuickReply"
        />
        <div class="relative">
          <button
            type="button"
            class="rounded-lg border border-[#145a46] bg-[#eef8f1] px-2.5 py-2 text-xs font-semibold text-[#145a46] hover:bg-[#d9eadf] disabled:opacity-50"
            :disabled="draftingAiReply"
            :title="t('Generate a smart reply draft based on this message', 'AI 根据邮件内容智能生成回复草稿')"
            @click.stop="showAiReplyMenu = !showAiReplyMenu; showMoreMenu = false; showMoveMenu = false"
          >
            {{ draftingAiReply ? t('Drafting…', '拟稿中…') : t('✨ AI Reply', '✨ AI 拟回复') }}
          </button>
          <div
            v-if="showAiReplyMenu"
            class="absolute bottom-full right-0 z-30 mb-1.5 w-44 rounded-xl border border-[#d4ded5] bg-white py-1 text-xs text-[#142e2a] shadow-xl"
            @click.stop
          >
            <button type="button" class="block w-full px-3 py-1.5 text-left hover:bg-[#e8f3ea]" @click="handleAiReplyDraft('POLITE_CONFIRM')">{{ t('👍 Polite Confirm', '👍 礼貌确认') }}</button>
            <button type="button" class="block w-full px-3 py-1.5 text-left hover:bg-[#e8f3ea]" @click="handleAiReplyDraft('ASK_DETAILS')">{{ t('❓ Ask Details', '❓ 询问细节') }}</button>
            <button type="button" class="block w-full px-3 py-1.5 text-left hover:bg-[#e8f3ea]" @click="handleAiReplyDraft('DECLINE')">{{ t('🙏 Politely Decline', '🙏 委婉谢绝') }}</button>
            <button type="button" class="block w-full px-3 py-1.5 text-left hover:bg-[#e8f3ea]" @click="handleAiReplyDraft('BRIEF')">{{ t('⚡ Brief Reply', '⚡ 一句话回复') }}</button>
            <button type="button" class="block w-full px-3 py-1.5 text-left hover:bg-[#e8f3ea]" @click="handleAiReplyDraft('CUSTOM')">{{ t('✏️ Custom Prompt…', '✏️ 自定义要求…') }}</button>
          </div>
        </div>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-2 text-xs font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
          :title="t('Open full composer', '展开完整写信器')"
          @click="emit('reply', detail)"
        >
          {{ t('Full Compose', '完整写信') }}
        </button>
        <button
          type="button"
          :disabled="quickReplySending || !quickReplyText.trim()"
          class="rounded-lg bg-[#145a46] px-3.5 py-2 text-xs font-semibold text-white hover:bg-[#104b3b] disabled:opacity-50"
          @click="sendQuickReply"
        >
          {{ quickReplySending ? t('Sending…', '发送中…') : t('Reply', '回复') }}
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
              {{ t(`Contact History (${mergedHistoryEntries.length})`, `往来历史 (${mergedHistoryEntries.length})`) }}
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
            v-for="tab in [{ k: 'ALL', l: t('All', '全部') }, { k: 'IN', l: t('Received', '收到') }, { k: 'OUT', l: t('Sent', '发出') }, { k: 'ATTACH', l: t('Attachments', '含附件') }]"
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
            {{ t('Loading contact history…', '正在加载往来历史…') }}
          </div>
          <div v-else-if="filteredHistoryEntries.length === 0" class="p-6 text-center text-xs text-[#52635c]">
            {{ t('No matching messages yet. Click below to search older messages on the server.', '暂无匹配的往来邮件，可点击下方检索远端历史。') }}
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
                  {{ item.outgoing ? t('Sent', '发出') : t('Received', '收到') }}
                </span>
                <span v-if="item.summary.id === detail.summary.id" class="font-bold text-[#145a46]">{{ t('Current', '当前') }}</span>
                <span v-else-if="item.sameSubject" class="text-[#145a46]">{{ t('Same Subject', '同主题') }}</span>
              </div>
              <span class="text-[#52635c]">{{ formatMailTime(item.summary.receivedAt) }}</span>
            </div>
            <div class="mt-1 line-clamp-2 text-xs font-semibold text-[#142e2a]">
              {{ item.summary.subject || t('(No subject)', '(无主题)') }}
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
            {{ historySearchingRemote ? t('Searching server history…', '正在检索远端历史…') : t('Search Older Server History', '搜索远端更早历史') }}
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
