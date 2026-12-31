<script setup lang="ts">
import { MAX_SEND_ATTACHMENT_BYTES, MAX_SEND_ATTACHMENTS } from '~/composables/useMailisleApi'
import { useAuthStore } from '~/stores/auth'
import { useMailStore } from '~/stores/mail'
import type { ContactSuggestion, DraftSummary, MessageDetail } from '~/types/mailisle'
import {
  applyRecipientSuggestion,
  buildForwardBody,
  buildQuotedReplyBody,
  buildReplyAllRecipients,
  composeBodyWithSignature,
  detectExternalRecipients,
  extractSlashTemplateQuery,
  extractTrailingRecipientQuery,
  formatBytes,
  formatDateTimeWithTz,
  generateUuid,
  localTimezoneLabel,
  mentionsForgottenAttachment,
  normalizeForwardSubject,
  normalizeReplySubject,
  parseEmailList,
  toDatetimeLocalValue
} from '~/utils/format'

export type ComposeMode = 'new' | 'reply' | 'replyAll' | 'forward' | 'draft'

export interface RestoredComposeData {
  accountId: string
  fromEmail: string
  toText: string
  ccText: string
  bccText: string
  subject: string
  bodyText: string
  inReplyTo?: string | null
  files?: File[]
}

const props = defineProps<{
  mode?: ComposeMode
  replyDetail?: MessageDetail | null
  initialDraft?: DraftSummary | null
  restored?: RestoredComposeData | null
}>()

const emit = defineEmits<{
  close: []
  sent: []
  undoRestore: [data: RestoredComposeData]
}>()

const auth = useAuthStore()
const mail = useMailStore()
const { t, isZh } = useI18n()

const accountId = ref<string>(mail.accounts[0]?.id || '')
const fromEmail = ref<string>(mail.accounts[0]?.email || '')
const toText = ref('')
const ccText = ref('')
const bccText = ref('')
const showBcc = ref(false)
const subject = ref('')
const bodyText = ref('')
const richMode = ref(false)
const bodyHtml = ref('')
const richEditorRef = ref<HTMLElement | null>(null)
const showScheduleMenu = ref(false)
const showTemplateMenu = ref(false)
const customScheduleAt = ref('')
const scheduling = ref(false)
const dragOver = ref(false)
const inReplyTo = ref<string | null>(null)

function appendFiles(picked: File[]) {
  if (!picked.length) return
  const next = [...files.value, ...picked]
  if (next.length > MAX_SEND_ATTACHMENTS) {
    errorMsg.value = t(`Up to ${MAX_SEND_ATTACHMENTS} attachments per message`, `每封邮件最多 ${MAX_SEND_ATTACHMENTS} 个附件`)
    return
  }
  const bytes = next.reduce((s, f) => s + f.size, 0)
  if (bytes > MAX_SEND_ATTACHMENT_BYTES) {
    errorMsg.value = t('Total attachment size cannot exceed 10 MB', '附件合计不能超过 10 MB')
    return
  }
  errorMsg.value = null
  files.value = next
}

function handlePaste(event: ClipboardEvent) {
  const items = Array.from(event.clipboardData?.items || [])
  const pastedImages: File[] = []
  for (const item of items) {
    if (item.kind === 'file' && item.type.startsWith('image/')) {
      const file = item.getAsFile()
      if (file) {
        const ext = file.type.split('/')[1] || 'png'
        const named = new File([file], `screenshot-${Date.now()}.${ext}`, { type: file.type })
        pastedImages.push(named)
      }
    }
  }
  if (pastedImages.length > 0) {
    appendFiles(pastedImages)
    mail.showToast(t(`Pasted ${pastedImages.length} screenshot(s) from clipboard as attachment(s)`, `已从剪贴板粘贴 ${pastedImages.length} 张截图作为附件`), 'success')
  }
}

function handleDrop(event: DragEvent) {
  dragOver.value = false
  const dropped = Array.from(event.dataTransfer?.files || [])
  if (dropped.length > 0) {
    appendFiles(dropped)
    mail.showToast(t(`Added ${dropped.length} dropped attachment(s)`, `已拖入 ${dropped.length} 个附件`), 'success')
  }
}

function applyTemplate(tpl: { subject: string; bodyText: string; bodyHtml?: string | null }) {
  showTemplateMenu.value = false
  if (!subject.value.trim() && tpl.subject) {
    subject.value = tpl.subject
  }
  if (richMode.value && richEditorRef.value) {
    const insertHtml = tpl.bodyHtml || `<p>${escapeHtml(tpl.bodyText)}</p>`
    richEditorRef.value.innerHTML = `${insertHtml}${richEditorRef.value.innerHTML}`
    syncRichContent()
  } else {
    bodyText.value = bodyText.value ? `${tpl.bodyText}\n\n${bodyText.value}` : tpl.bodyText
  }
}
const files = ref<File[]>([])
const draftId = ref<string | null>(null)
const draftRevision = ref<string | null>(null)
const existingFileIds = ref<string[]>([])
const existingFileNames = ref<string[]>([])
const sending = ref(false)
const savingDraft = ref(false)
const loadingForwardFiles = ref(false)
const draftHint = ref('')
const errorMsg = ref<string | null>(null)
const fileInputRef = ref<HTMLInputElement | null>(null)
const activeSignature = computed(() => mail.getSignatureForSender(accountId.value, fromEmail.value))

// Recipient autocomplete state
const activeRecipientField = ref<'to' | 'cc' | 'bcc' | null>(null)
const contactSuggestions = ref<ContactSuggestion[]>([])
let contactTimer: ReturnType<typeof setTimeout> | null = null

function updateRecipientSuggestions(field: 'to' | 'cc' | 'bcc') {
  activeRecipientField.value = field
  const raw = field === 'to' ? toText.value : field === 'cc' ? ccText.value : bccText.value
  const query = extractTrailingRecipientQuery(raw)
  if (contactTimer) clearTimeout(contactTimer)
  contactTimer = setTimeout(async () => {
    contactSuggestions.value = await mail.searchContacts(query, 8)
  }, 120)
}

function pickSuggestion(item: ContactSuggestion) {
  const field = activeRecipientField.value
  if (!field) return
  if (field === 'to') toText.value = applyRecipientSuggestion(toText.value, item.email)
  else if (field === 'cc') ccText.value = applyRecipientSuggestion(ccText.value, item.email)
  else bccText.value = applyRecipientSuggestion(bccText.value, item.email)
  contactSuggestions.value = []
  activeRecipientField.value = null
}

function closeSuggestionsLater() {
  setTimeout(() => {
    activeRecipientField.value = null
  }, 160)
}

const currentAccount = computed(() => mail.accounts.find(a => a.id === accountId.value) || null)

const externalRecipientNotice = computed(() =>
  detectExternalRecipients(fromEmail.value, [
    ...parseEmailList(toText.value),
    ...parseEmailList(ccText.value),
    ...parseEmailList(bccText.value)
  ])
)

const slashTemplateQuery = computed(() =>
  richMode.value || mail.templates.length === 0 ? null : extractSlashTemplateQuery(bodyText.value)
)

const slashTemplateMatches = computed(() => {
  const q = slashTemplateQuery.value
  if (q === null) return []
  return mail.templates
    .filter((tpl) => {
      if (!q) return true
      return (
        tpl.name.toLowerCase().includes(q)
        || (tpl.shortcut || '').toLowerCase().includes(q)
        || (tpl.subject || '').toLowerCase().includes(q)
      )
    })
    .slice(0, 6)
})

function applySlashTemplate(tpl: { subject: string; bodyText: string }) {
  if (!subject.value.trim() && tpl.subject) {
    subject.value = tpl.subject
  }
  bodyText.value = bodyText.value.replace(/\/[^\s/]{0,30}$/, tpl.bodyText)
}

const fromOptions = computed(() => {
  const acc = currentAccount.value
  if (!acc) return []
  const list = [{ email: acc.email, label: `${acc.name} <${acc.email}>` }]
  for (const id of acc.identities || []) {
    if (id.email && id.email.toLowerCase() !== acc.email.toLowerCase()) {
      list.push({ email: id.email, label: id.name ? `${id.name} <${id.email}>` : id.email })
    }
  }
  return list
})

watch(accountId, () => {
  const opts = fromOptions.value
  if (opts.length > 0 && !opts.some(o => o.email === fromEmail.value)) {
    fromEmail.value = opts[0].email
  }
})

async function initFromProps() {
  if (props.restored) {
    accountId.value = props.restored.accountId || mail.accounts[0]?.id || ''
    fromEmail.value = props.restored.fromEmail || currentAccount.value?.email || ''
    toText.value = props.restored.toText || ''
    ccText.value = props.restored.ccText || ''
    bccText.value = props.restored.bccText || ''
    showBcc.value = Boolean(props.restored.bccText?.trim())
    subject.value = props.restored.subject || ''
    bodyText.value = props.restored.bodyText || ''
    inReplyTo.value = props.restored.inReplyTo || null
    files.value = [...(props.restored.files || [])]
    draftHint.value = t('Restored content from undone send', '已恢复撤销发送的邮件内容')
    return
  }

  if (props.initialDraft) {
    try {
      const full = await auth.api.getDraft(props.initialDraft.id)
      draftId.value = full.summary.id
      draftRevision.value = full.summary.revision
      accountId.value = full.content.accountId || mail.accounts[0]?.id || ''
      fromEmail.value = full.content.from || currentAccount.value?.email || ''
      toText.value = full.content.toText || ''
      ccText.value = full.content.ccText || ''
      bccText.value = full.content.bccText || ''
      showBcc.value = Boolean(full.content.bccText?.trim())
      subject.value = full.content.subject || ''
      bodyText.value = full.content.bodyText || ''
      inReplyTo.value = full.content.inReplyTo || null
      existingFileIds.value = (full.files || []).map(f => f.id)
      existingFileNames.value = (full.files || []).map(f => f.name)
      draftHint.value = t('Synced draft loaded', '已载入同步草稿')
    } catch (err) {
      errorMsg.value = err instanceof Error ? err.message : t('Failed to load draft', '载入草稿失败')
    }
    return
  }

  if (props.replyDetail) {
    const d = props.replyDetail
    const mode = props.mode || 'reply'
    accountId.value = d.summary.accountId || mail.accounts[0]?.id || ''
    fromEmail.value = d.summary.accountEmail || currentAccount.value?.email || ''
    const sig = mail.getSignatureForSender(accountId.value, fromEmail.value)

    if (mode === 'forward') {
      toText.value = ''
      ccText.value = ''
      subject.value = normalizeForwardSubject(d.summary.subject)
      inReplyTo.value = null
      bodyText.value = composeBodyWithSignature('', sig, buildForwardBody(d))
      // Carry over downloadable attachments from the original email (within 8-file / 10MB cap)
      const originalAtts = (d.attachments || []).filter(a => !(a.inline && a.contentId))
      if (originalAtts.length > 0) {
        loadingForwardFiles.value = true
        try {
          const loaded: File[] = []
          let totalBytes = 0
          for (const att of originalAtts.slice(0, MAX_SEND_ATTACHMENTS)) {
            if (totalBytes + att.size > MAX_SEND_ATTACHMENT_BYTES) continue
            const msgId = att.downloadMessageId || d.summary.id
            const blob = await auth.api.downloadAttachmentBlob(msgId, att.part)
            if (totalBytes + blob.size > MAX_SEND_ATTACHMENT_BYTES) continue
            loaded.push(new File([blob], att.name || 'attachment', { type: att.contentType || 'application/octet-stream' }))
            totalBytes += blob.size
          }
          files.value = loaded
          if (loaded.length < originalAtts.length) {
            draftHint.value = t(
              `Attached ${loaded.length}/${originalAtts.length} original attachment(s) (items exceeding 8 files or 10 MB were omitted)`,
              `已携带 ${loaded.length}/${originalAtts.length} 个原附件（超出 8 个或 10 MB 限制的部分已省略）`
            )
          }
        } catch {
          draftHint.value = t('Some original attachments could not be loaded automatically; please add them manually', '部分原附件未能自动载入，请检查后手动添加')
        } finally {
          loadingForwardFiles.value = false
        }
      }
      return
    }

    if (mode === 'replyAll') {
      const recipients = buildReplyAllRecipients(d, mail.allOwnAddresses())
      toText.value = recipients.to.join(', ')
      ccText.value = recipients.cc.join(', ')
      subject.value = normalizeReplySubject(d.summary.subject)
      inReplyTo.value = d.messageId || d.summary.messageId || null
      bodyText.value = composeBodyWithSignature('', sig, buildQuotedReplyBody(d))
      return
    }

    const replyTarget = d.summary.replyTo?.[0]?.email || d.summary.from.email
    toText.value = replyTarget || ''
    ccText.value = ''
    subject.value = normalizeReplySubject(d.summary.subject)
    inReplyTo.value = d.messageId || d.summary.messageId || null
    bodyText.value = composeBodyWithSignature('', sig, buildQuotedReplyBody(d))
    return
  }

  // New compose: append configured signature cleanly
  const sig = mail.getSignatureForSender(accountId.value, fromEmail.value)
  if (sig) {
    bodyText.value = composeBodyWithSignature('', sig)
  }
}

onMounted(() => {
  initFromProps()
})

function onPickFiles(event: Event) {
  const input = event.target as HTMLInputElement
  const picked = Array.from(input.files || [])
  input.value = ''
  if (!picked.length) return
  const next = [...files.value, ...picked]
  if (next.length > MAX_SEND_ATTACHMENTS) {
    errorMsg.value = t(`Up to ${MAX_SEND_ATTACHMENTS} attachments per message`, `每封邮件最多 ${MAX_SEND_ATTACHMENTS} 个附件`)
    return
  }
  const bytes = next.reduce((s, f) => s + f.size, 0)
  if (bytes > MAX_SEND_ATTACHMENT_BYTES) {
    errorMsg.value = t('Total attachment size cannot exceed 10 MB', '附件合计不能超过 10 MB')
    return
  }
  errorMsg.value = null
  files.value = next
}

async function handleSaveDraft() {
  if (!accountId.value) {
    errorMsg.value = t('Please select a sender account first', '请先选择发件邮箱')
    return
  }
  savingDraft.value = true
  errorMsg.value = null
  try {
    const id = draftId.value || generateUuid()
    const nextRev = generateUuid()
    const hasNewFiles = files.value.length > 0
    const saved = await mail.saveSyncedDraft(
      id,
      {
        slot: 'draft',
        revision: nextRev,
        expectedRevision: draftRevision.value,
        content: {
          accountId: accountId.value,
          from: fromEmail.value,
          toText: toText.value,
          ccText: ccText.value,
          bccText: bccText.value,
          subject: subject.value,
          bodyText: bodyText.value,
          inReplyTo: inReplyTo.value
        },
        fileIds: hasNewFiles ? files.value.map((_, i) => `f-${i}-${generateUuid().slice(0, 8)}`) : existingFileIds.value,
        reuseFiles: !hasNewFiles
      },
      files.value
    )
    draftId.value = saved.summary.id
    draftRevision.value = saved.summary.revision
    existingFileIds.value = (saved.files || []).map(f => f.id)
    existingFileNames.value = (saved.files || []).map(f => f.name)
    files.value = []
    draftHint.value = t('Draft synced to cloud', '草稿已同步至云端')
    mail.showToast(t('Draft synced', '草稿已同步'), 'success')
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : t('Failed to save draft', '保存草稿失败')
  } finally {
    savingDraft.value = false
  }
}

function escapeHtml(text: string): string {
  return text
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/\n/g, '<br>')
}

function toggleRichMode() {
  if (!richMode.value) {
    richMode.value = true
    bodyHtml.value = bodyText.value ? `<p>${escapeHtml(bodyText.value)}</p>` : '<p><br></p>'
    nextTick(() => {
      if (richEditorRef.value) richEditorRef.value.innerHTML = bodyHtml.value
    })
  } else {
    if (richEditorRef.value) {
      bodyText.value = richEditorRef.value.innerText || bodyText.value
    }
    richMode.value = false
    bodyHtml.value = ''
  }
}

function syncRichContent() {
  if (!richEditorRef.value) return
  bodyHtml.value = richEditorRef.value.innerHTML
  bodyText.value = richEditorRef.value.innerText
}

function execRichCommand(command: string, value?: string) {
  richEditorRef.value?.focus()
  document.execCommand(command, false, value)
  syncRichContent()
}

function insertRichLink() {
  const url = window.prompt(t('Enter link URL (https://…)', '请输入链接地址（https://…）'), 'https://')
  if (!url || !/^https?:\/\//i.test(url.trim())) return
  execRichCommand('createLink', url.trim())
}

function toggleScheduleMenu() {
  showScheduleMenu.value = !showScheduleMenu.value
  if (showScheduleMenu.value && !customScheduleAt.value) {
    customScheduleAt.value = toDatetimeLocalValue(Date.now() + 2 * 60 * 60 * 1000)
  }
}

function schedulePresets(): Array<{ label: string; at: number }> {
  const now = new Date()
  const inOneHour = now.getTime() + 60 * 60 * 1000
  const tonight = new Date(now)
  tonight.setHours(18, 0, 0, 0)
  if (tonight.getTime() <= now.getTime() + 60_000) tonight.setDate(tonight.getDate() + 1)
  const tomorrowMorning = new Date(now)
  tomorrowMorning.setDate(tomorrowMorning.getDate() + 1)
  tomorrowMorning.setHours(9, 0, 0, 0)
  const deltaMon = (8 - now.getDay()) % 7 || 7
  const nextMonday = new Date(now.getFullYear(), now.getMonth(), now.getDate() + deltaMon, 9, 0, 0)
  return [
    { label: t('In 1 hour', '1 小时后'), at: inOneHour },
    { label: t('Tonight at 18:00', '今晚 18:00'), at: tonight.getTime() },
    { label: t('Tomorrow at 09:00', '明早 09:00'), at: tomorrowMorning.getTime() },
    { label: t('Next Monday at 09:00', '下周一 09:00'), at: nextMonday.getTime() }
  ]
}

async function handleScheduleSend(targetMs: number) {
  errorMsg.value = null
  if (richMode.value) syncRichContent()
  const to = parseEmailList(toText.value)
  const cc = parseEmailList(ccText.value)
  const bcc = parseEmailList(bccText.value)
  if (!accountId.value || !fromEmail.value) {
    errorMsg.value = t('Please configure and select a sender account first', '请先配置并选择发件邮箱')
    return
  }
  if (to.length === 0) {
    errorMsg.value = t('Please enter at least one recipient email address', '请至少填写一个收件人邮箱')
    return
  }
  if (!Number.isFinite(targetMs) || targetMs < Date.now() + 15_000) {
    errorMsg.value = t('Scheduled send time must be at least 15 seconds from now', '定时发送时间需晚于当前时间至少 15 秒')
    return
  }
  const hasAnyAttachment = files.value.length > 0 || existingFileIds.value.length > 0
  if (mentionsForgottenAttachment(subject.value, bodyText.value, hasAnyAttachment)) {
    const proceed = window.confirm(
      t(
        'You mentioned an attachment in this email, but no files are attached. Schedule send anyway?',
        '你在邮件中似乎提到了附件，但当前尚未添加任何文件。确认仍要设定定时发送吗？'
      )
    )
    if (!proceed) return
  }
  scheduling.value = true
  showScheduleMenu.value = false
  try {
    await mail.scheduleSendMail(
      {
        requestId: draftRevision.value || generateUuid(),
        accountId: accountId.value,
        from: fromEmail.value,
        to,
        cc,
        bcc,
        subject: subject.value.trim() || t('(No subject)', '(无主题)'),
        bodyText: bodyText.value,
        bodyHtml: richMode.value && bodyHtml.value.trim() ? bodyHtml.value : null,
        inReplyTo: inReplyTo.value,
        references: inReplyTo.value ? [inReplyTo.value] : [],
        draftId: draftId.value
      },
      targetMs,
      files.value
    )
    emit('sent')
    emit('close')
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : t('Failed to schedule send', '定时发送设定失败')
  } finally {
    scheduling.value = false
  }
}

async function handleSend() {
  errorMsg.value = null
  if (richMode.value) syncRichContent()
  const to = parseEmailList(toText.value)
  const cc = parseEmailList(ccText.value)
  const bcc = parseEmailList(bccText.value)
  if (!accountId.value || !fromEmail.value) {
    errorMsg.value = t('Please configure and select a sender account first', '请先配置并选择发件邮箱')
    return
  }
  if (to.length === 0) {
    errorMsg.value = t('Please enter at least one recipient email address', '请至少填写一个收件人邮箱')
    return
  }
  if (!subject.value.trim() && !bodyText.value.trim() && files.value.length === 0) {
    errorMsg.value = t('Please enter a subject or message body', '请填写主题或正文')
    return
  }
  const hasAnyAttachment = files.value.length > 0 || existingFileIds.value.length > 0
  if (mentionsForgottenAttachment(subject.value, bodyText.value, hasAnyAttachment)) {
    const proceed = window.confirm(
      t(
        'You mentioned an attachment in this email, but no files are attached. Send anyway?',
        '你在邮件中似乎提到了附件，但当前尚未添加任何文件。确认仍要直接发送吗？'
      )
    )
    if (!proceed) return
  }

  const snapshot: RestoredComposeData = {
    accountId: accountId.value,
    fromEmail: fromEmail.value,
    toText: toText.value,
    ccText: ccText.value,
    bccText: bccText.value,
    subject: subject.value,
    bodyText: bodyText.value,
    inReplyTo: inReplyTo.value,
    files: [...files.value]
  }

  mail.queueSendWithUndo(
    {
      requestId: draftRevision.value || generateUuid(),
      accountId: accountId.value,
      from: fromEmail.value,
      to,
      cc,
      bcc,
      subject: subject.value.trim() || t('(No subject)', '(无主题)'),
      bodyText: bodyText.value,
      bodyHtml: richMode.value && bodyHtml.value.trim() ? bodyHtml.value : null,
      inReplyTo: inReplyTo.value,
      references: inReplyTo.value ? [inReplyTo.value] : [],
      draftId: draftId.value
    },
    files.value,
    {
      delaySeconds: 5,
      onUndo: () => emit('undoRestore', snapshot),
      onSent: () => emit('sent')
    }
  )
  emit('close')
}

function onComposeKeydown(e: KeyboardEvent) {
  if ((e.metaKey || e.ctrlKey) && e.key === 'Enter') {
    e.preventDefault()
    handleSend()
  }
}

onBeforeUnmount(() => {
  if (contactTimer) clearTimeout(contactTimer)
})
</script>

<template>
  <div class="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-3 sm:p-6" @click.self="emit('close')">
    <div
      class="flex max-h-[90vh] w-full max-w-2xl flex-col overflow-hidden rounded-2xl border bg-white shadow-2xl transition"
      :class="dragOver ? 'border-2 border-[#145a46] ring-2 ring-[#145a46]/25' : 'border-[#d4ded5]'"
      @paste="handlePaste"
      @dragover.prevent="dragOver = true"
      @dragleave.prevent="dragOver = false"
      @drop.prevent="handleDrop"
    >
      <div class="flex items-center justify-between border-b border-[#d4ded5] bg-[#f6f8f2] px-5 py-3.5">
        <div>
          <h2 class="text-base font-bold text-[#142e2a]">
            {{
              mode === 'forward'
                ? t('Forward Message', '转发邮件')
                : mode === 'replyAll'
                  ? t('Reply All', '回复全部')
                  : replyDetail
                    ? t('Reply', '回复邮件')
                    : initialDraft
                      ? t('Edit Synced Draft', '继续编辑同步草稿')
                      : t('New Message', '撰写新邮件')
            }}
          </h2>
          <p v-if="loadingForwardFiles" class="text-[11px] text-[#52635c]">{{ t('Loading original attachments…', '正在携带原邮件附件…') }}</p>
          <p v-else-if="draftHint" class="text-[11px] text-[#145a46]">{{ draftHint }}</p>
          <p v-else-if="activeSignature" class="text-[11px] text-[#52635c]">{{ t('Sender signature attached automatically', '已自动附带发件签名') }}</p>
        </div>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="emit('close')"
        >
          {{ t('Close', '关闭') }}
        </button>
      </div>

      <div class="min-h-0 flex-1 space-y-3 overflow-y-auto px-5 py-4 text-sm">
        <div class="grid gap-3 sm:grid-cols-2">
          <div>
            <label class="block text-xs font-semibold text-[#142e2a]">{{ t('From Account', '发件邮箱') }}</label>
            <select
              v-model="accountId"
              class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-xs text-[#142e2a]"
            >
              <option v-for="acc in mail.accounts" :key="acc.id" :value="acc.id">
                {{ acc.name }} ({{ acc.email }})
              </option>
            </select>
          </div>
          <div>
            <label class="block text-xs font-semibold text-[#142e2a]">{{ t('From Identity', '发件身份') }}</label>
            <select
              v-model="fromEmail"
              class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5 text-xs text-[#142e2a]"
            >
              <option v-for="opt in fromOptions" :key="opt.email" :value="opt.email">
                {{ opt.label }}
              </option>
            </select>
          </div>
        </div>

        <div class="relative">
          <div class="flex items-center justify-between">
            <label class="block text-xs font-semibold text-[#142e2a]">{{ t('To (comma-separated)', '收件人（多个用逗号分隔）') }}</label>
            <button
              v-if="!showBcc"
              type="button"
              class="text-[11px] font-medium text-[#145a46] hover:underline"
              @click="showBcc = true"
            >
              {{ t('+ Add Bcc', '+ 添加密送 (Bcc)') }}
            </button>
          </div>
          <input
            v-model="toText"
            type="text"
            :placeholder="t('Type a name or email to search contacts…', '输入姓名或邮箱搜索历史联系人…')"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] px-3 py-1.5 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
            @focus="updateRecipientSuggestions('to')"
            @input="updateRecipientSuggestions('to')"
            @blur="closeSuggestionsLater"
          >
          <div
            v-if="activeRecipientField === 'to' && contactSuggestions.length > 0"
            class="absolute left-0 right-0 z-20 mt-1 max-h-48 overflow-y-auto rounded-xl border border-[#d4ded5] bg-white py-1 shadow-lg"
          >
            <button
              v-for="item in contactSuggestions"
              :key="item.email"
              type="button"
              class="flex w-full items-center justify-between gap-2 px-3 py-1.5 text-left text-xs hover:bg-[#e8f3ea]"
              @mousedown.prevent="pickSuggestion(item)"
            >
              <span class="truncate font-medium text-[#142e2a]">
                {{ item.name ? `${item.name} <${item.email}>` : item.email }}
              </span>
              <span class="shrink-0 text-[10px] text-[#52635c]">
                {{ item.category === 'PEOPLE' ? t('Contact', '联系人') : t('Notice', '通知') }}
              </span>
            </button>
          </div>
        </div>

        <div class="relative">
          <label class="block text-xs font-semibold text-[#142e2a]">{{ t('Cc (optional)', '抄送（可选）') }}</label>
          <input
            v-model="ccText"
            type="text"
            placeholder="cc@example.com"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] px-3 py-1.5 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
            @focus="updateRecipientSuggestions('cc')"
            @input="updateRecipientSuggestions('cc')"
            @blur="closeSuggestionsLater"
          >
          <div
            v-if="activeRecipientField === 'cc' && contactSuggestions.length > 0"
            class="absolute left-0 right-0 z-20 mt-1 max-h-48 overflow-y-auto rounded-xl border border-[#d4ded5] bg-white py-1 shadow-lg"
          >
            <button
              v-for="item in contactSuggestions"
              :key="item.email"
              type="button"
              class="flex w-full items-center justify-between gap-2 px-3 py-1.5 text-left text-xs hover:bg-[#e8f3ea]"
              @mousedown.prevent="pickSuggestion(item)"
            >
              <span class="truncate font-medium text-[#142e2a]">
                {{ item.name ? `${item.name} <${item.email}>` : item.email }}
              </span>
              <span class="shrink-0 text-[10px] text-[#52635c]">{{ t(`${item.messageCount} msgs`, `${item.messageCount} 封`) }}</span>
            </button>
          </div>
        </div>

        <div v-if="showBcc" class="relative">
          <label class="block text-xs font-semibold text-[#142e2a]">{{ t('Bcc (optional)', '密送 Bcc（可选）') }}</label>
          <input
            v-model="bccText"
            type="text"
            placeholder="bcc@example.com"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] px-3 py-1.5 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
            @focus="updateRecipientSuggestions('bcc')"
            @input="updateRecipientSuggestions('bcc')"
            @blur="closeSuggestionsLater"
          >
          <div
            v-if="activeRecipientField === 'bcc' && contactSuggestions.length > 0"
            class="absolute left-0 right-0 z-20 mt-1 max-h-48 overflow-y-auto rounded-xl border border-[#d4ded5] bg-white py-1 shadow-lg"
          >
            <button
              v-for="item in contactSuggestions"
              :key="item.email"
              type="button"
              class="flex w-full items-center justify-between gap-2 px-3 py-1.5 text-left text-xs hover:bg-[#e8f3ea]"
              @mousedown.prevent="pickSuggestion(item)"
            >
              <span class="truncate font-medium text-[#142e2a]">
                {{ item.name ? `${item.name} <${item.email}>` : item.email }}
              </span>
              <span class="shrink-0 text-[10px] text-[#52635c]">{{ t(`${item.messageCount} msgs`, `${item.messageCount} 封`) }}</span>
            </button>
          </div>
        </div>

        <div
          v-if="externalRecipientNotice.count > 0"
          class="flex items-center gap-2 rounded-lg border border-[#e5d2a4] bg-[#fdf9ee] px-3 py-1.5 text-xs text-[#6e5214]"
        >
          <span>⚠</span>
          <span>
            {{
              t(
                `Sending to ${externalRecipientNotice.count} external recipient(s): ${externalRecipientNotice.domains.slice(0, 3).join(', ')}`,
                `包含 ${externalRecipientNotice.count} 个外部域名收件人：${externalRecipientNotice.domains.slice(0, 3).join('、')}`
              )
            }}
          </span>
        </div>

        <div>
          <label class="block text-xs font-semibold text-[#142e2a]">{{ t('Subject', '主题') }}</label>
          <input
            v-model="subject"
            type="text"
            :placeholder="t('Message subject', '邮件主题')"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] px-3 py-1.5 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          >
        </div>

        <div>
          <div class="flex items-center justify-between gap-2">
            <label class="block text-xs font-semibold text-[#142e2a]">{{ t('Body (paste screenshots or drop attachments here)', '正文（支持直接粘贴截图或拖入附件）') }}</label>
            <div class="flex items-center gap-1.5">
              <div v-if="mail.templates.length > 0" class="relative">
                <button
                  type="button"
                  class="rounded-md border border-[#c3d3c6] bg-white px-2 py-0.5 text-[11px] font-medium text-[#142e2a] hover:bg-[#e8f3ea]"
                  @click="showTemplateMenu = !showTemplateMenu"
                >
                  {{ t('Templates ▾', '插入模板 ▾') }}
                </button>
                <div
                  v-if="showTemplateMenu"
                  class="absolute right-0 z-30 mt-1 max-h-56 w-56 overflow-y-auto rounded-xl border border-[#d4ded5] bg-white py-1 text-xs shadow-lg"
                >
                  <button
                    v-for="tpl in mail.templates"
                    :key="tpl.id"
                    type="button"
                    class="flex w-full items-center justify-between gap-2 px-3 py-1.5 text-left hover:bg-[#e8f3ea]"
                    @click="applyTemplate(tpl)"
                  >
                    <span class="truncate font-medium text-[#142e2a]">{{ tpl.name }}</span>
                    <kbd v-if="tpl.shortcut" class="shrink-0 font-mono text-[10px] text-[#52635c]">/{{ tpl.shortcut }}</kbd>
                  </button>
                </div>
              </div>
              <button
                type="button"
                class="rounded-md border border-[#c3d3c6] bg-white px-2 py-0.5 text-[11px] font-medium text-[#145a46] hover:bg-[#e8f3ea]"
                @click="toggleRichMode"
              >
                {{ richMode ? t('Plain Text', '切换纯文本') : t('Rich Text', '富文本排版') }}
              </button>
            </div>
          </div>
          <div v-if="richMode" class="mt-1.5 overflow-hidden rounded-xl border border-[#b9cabd]">
            <div class="flex flex-wrap items-center gap-1 border-b border-[#d4ded5] bg-[#f6f8f2] px-2 py-1.5 text-xs">
              <button type="button" class="rounded px-2 py-0.5 font-bold hover:bg-[#e8f3ea]" @mousedown.prevent="execRichCommand('bold')">B</button>
              <button type="button" class="rounded px-2 py-0.5 italic hover:bg-[#e8f3ea]" @mousedown.prevent="execRichCommand('italic')">I</button>
              <button type="button" class="rounded px-2 py-0.5 underline hover:bg-[#e8f3ea]" @mousedown.prevent="execRichCommand('underline')">U</button>
              <button type="button" class="rounded px-2 py-0.5 hover:bg-[#e8f3ea]" @mousedown.prevent="execRichCommand('insertUnorderedList')">{{ t('• Bullets', '• 列表') }}</button>
              <button type="button" class="rounded px-2 py-0.5 hover:bg-[#e8f3ea]" @mousedown.prevent="execRichCommand('insertOrderedList')">{{ t('1. Numbered', '1. 列表') }}</button>
              <button type="button" class="rounded px-2 py-0.5 hover:bg-[#e8f3ea]" @mousedown.prevent="execRichCommand('formatBlock', 'blockquote')">{{ t('Quote', '引用') }}</button>
              <button type="button" class="rounded px-2 py-0.5 hover:bg-[#e8f3ea]" @mousedown.prevent="insertRichLink">{{ t('Link', '链接') }}</button>
            </div>
            <div
              ref="richEditorRef"
              contenteditable="true"
              class="min-h-[12rem] max-h-[24rem] overflow-y-auto bg-white px-3 py-2 text-sm leading-relaxed text-[#142e2a] focus:outline-none"
              @input="syncRichContent"
              @keydown="onComposeKeydown"
            />
          </div>
          <textarea
            v-else
            v-model="bodyText"
            rows="9"
            :placeholder="t('Write your message… (type / for templates, ⌘/Ctrl + Enter to send)', '输入邮件内容…（输入 / 快捷插入模板，⌘/Ctrl + Enter 发送）')"
            class="mt-1 w-full resize-y rounded-xl border border-[#b9cabd] px-3 py-2 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
            @keydown="onComposeKeydown"
          />
          <div
            v-if="!richMode && slashTemplateMatches.length > 0"
            class="mt-1.5 rounded-xl border border-[#bcd8c5] bg-[#f6fbf7] p-1.5 text-xs shadow-sm"
          >
            <div class="px-2 py-0.5 text-[10px] font-semibold text-[#145a46]">
              {{ t('Quick template (/): click to insert', '快捷模板 (/)：点击插入') }}
            </div>
            <button
              v-for="tpl in slashTemplateMatches"
              :key="tpl.id"
              type="button"
              class="flex w-full items-center justify-between gap-2 rounded-lg px-2 py-1.5 text-left hover:bg-[#e8f3ea]"
              @mousedown.prevent="applySlashTemplate(tpl)"
            >
              <span class="truncate font-medium text-[#142e2a]">{{ tpl.name }}</span>
              <span class="shrink-0 font-mono text-[10px] text-[#52635c]">
                {{ tpl.shortcut ? `/${tpl.shortcut}` : tpl.subject || '' }}
              </span>
            </button>
          </div>
        </div>

        <!-- Attachments -->
        <div class="space-y-1.5">
          <div class="flex items-center justify-between">
            <span class="text-xs font-semibold text-[#142e2a]">{{ t('Attachments (up to 8 files, ≤ 10 MB total)', '附件（最多 8 个，合计 ≤ 10 MB）') }}</span>
            <input ref="fileInputRef" type="file" multiple class="hidden" @change="onPickFiles">
            <button
              type="button"
              class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 text-xs font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
              @click="fileInputRef?.click()"
            >
              {{ t('+ Add Attachment', '+ 添加附件') }}
            </button>
          </div>
          <div v-if="existingFileNames.length > 0" class="flex flex-wrap gap-1.5">
            <span
              v-for="name in existingFileNames"
              :key="name"
              class="rounded-lg bg-[#e8f3ea] px-2 py-0.5 text-xs text-[#145a46]"
            >
              📎 {{ name }} {{ t('(synced with draft)', '（已随草稿同步）') }}
            </span>
          </div>
          <div v-if="files.length > 0" class="flex flex-wrap gap-1.5">
            <span
              v-for="(file, idx) in files"
              :key="`${file.name}-${idx}`"
              class="inline-flex items-center gap-1.5 rounded-lg border border-[#c3d3c6] bg-[#f6f8f2] px-2 py-0.5 text-xs text-[#142e2a]"
            >
              <span>📎 {{ file.name }} ({{ formatBytes(file.size) }})</span>
              <button type="button" class="text-[#8a3a26]" @click="files = files.filter((_, i) => i !== idx)">×</button>
            </span>
          </div>
        </div>

        <div v-if="errorMsg" class="rounded-lg border border-[#e3c4b8] bg-[#fdf5f2] px-3 py-2 text-xs text-[#8a3a26]">
          {{ errorMsg }}
        </div>
      </div>

      <div class="flex items-center justify-between gap-2 border-t border-[#d4ded5] bg-[#f6f8f2] px-5 py-3">
        <button
          type="button"
          class="rounded-lg border border-[#b9cabd] bg-white px-3.5 py-2 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9] disabled:opacity-60"
          :disabled="savingDraft || sending"
          @click="handleSaveDraft"
        >
          {{ savingDraft ? t('Syncing…', '同步中…') : t('Save Synced Draft', '保存同步草稿') }}
        </button>
        <div class="relative flex items-center gap-2">
          <button
            type="button"
            class="rounded-lg border border-[#c3d3c6] bg-white px-3.5 py-2 text-xs font-medium text-[#52635c]"
            @click="emit('close')"
          >
            {{ t('Cancel', '取消') }}
          </button>
          <div class="relative">
            <button
              type="button"
              class="rounded-lg border border-[#145a46] bg-white px-3 py-2 text-xs font-semibold text-[#145a46] hover:bg-[#e8f3ea] disabled:opacity-60"
              :disabled="sending || scheduling"
              @click="toggleScheduleMenu"
            >
              {{ scheduling ? t('Scheduling…', '排期中…') : t('Schedule Send ▾', '定时发送 ▾') }}
            </button>
            <div
              v-if="showScheduleMenu"
              class="absolute bottom-full right-0 z-30 mb-2 w-72 rounded-xl border border-[#d4ded5] bg-white p-2.5 text-xs shadow-xl"
            >
              <div class="mb-1.5 flex items-center justify-between px-1 text-[10px] text-[#52635c]">
                <span class="font-semibold">{{ t('Schedule delivery', '选择发送时间') }}</span>
                <span class="rounded bg-[#e8f3ea] px-1.5 py-0.5 font-mono font-semibold text-[#145a46]">
                  {{ localTimezoneLabel() }}
                </span>
              </div>
              <button
                v-for="preset in schedulePresets()"
                :key="preset.label"
                type="button"
                class="flex w-full items-center justify-between gap-2 rounded-lg px-2.5 py-1.5 text-left text-[#142e2a] hover:bg-[#e8f3ea]"
                @click="handleScheduleSend(preset.at)"
              >
                <span class="font-medium">{{ preset.label }}</span>
                <span class="shrink-0 font-mono text-[10px] text-[#52635c]">
                  {{ formatDateTimeWithTz(preset.at) }}
                </span>
              </button>
              <div class="mt-2 border-t border-[#e6ede7] pt-2">
                <input
                  v-model="customScheduleAt"
                  type="datetime-local"
                  class="w-full rounded-lg border border-[#b9cabd] px-2 py-1 text-[11px]"
                >
                <button
                  type="button"
                  class="mt-1.5 w-full rounded-lg bg-[#145a46] py-1 font-semibold text-white hover:bg-[#104b3b]"
                  :disabled="!customScheduleAt"
                  @click="handleScheduleSend(new Date(customScheduleAt).getTime())"
                >
                  {{ t('Schedule for selected time', '按所选时间发送') }}
                </button>
              </div>
            </div>
          </div>
          <button
            type="button"
            class="rounded-lg bg-[#145a46] px-5 py-2 text-xs font-semibold text-white hover:bg-[#104b3b] disabled:opacity-60"
            :disabled="sending || scheduling"
            @click="handleSend"
          >
            {{ sending ? t('Sending…', '发送中…') : t('Send', '发送邮件') }}
          </button>
        </div>
      </div>
    </div>
  </div>
</template>
