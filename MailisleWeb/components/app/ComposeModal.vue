<script setup lang="ts">
import { MAX_SEND_ATTACHMENT_BYTES, MAX_SEND_ATTACHMENTS } from '~/composables/useMailisleApi'
import { useAuthStore } from '~/stores/auth'
import { useMailStore } from '~/stores/mail'
import type { DraftSummary, MessageDetail } from '~/types/mailisle'
import { formatBytes, generateUuid, normalizeReplySubject, parseEmailList } from '~/utils/format'

const props = defineProps<{
  replyDetail?: MessageDetail | null
  initialDraft?: DraftSummary | null
}>()

const emit = defineEmits<{
  close: []
  sent: []
}>()

const auth = useAuthStore()
const mail = useMailStore()

const accountId = ref<string>(mail.accounts[0]?.id || '')
const fromEmail = ref<string>(mail.accounts[0]?.email || '')
const toText = ref('')
const ccText = ref('')
const subject = ref('')
const bodyText = ref('')
const inReplyTo = ref<string | null>(null)
const files = ref<File[]>([])
const draftId = ref<string | null>(null)
const draftRevision = ref<string | null>(null)
const existingFileIds = ref<string[]>([])
const existingFileNames = ref<string[]>([])
const sending = ref(false)
const savingDraft = ref(false)
const draftHint = ref('')
const errorMsg = ref<string | null>(null)
const fileInputRef = ref<HTMLInputElement | null>(null)

const currentAccount = computed(() => mail.accounts.find(a => a.id === accountId.value) || null)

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
  if (props.initialDraft) {
    try {
      const full = await auth.api.getDraft(props.initialDraft.id)
      draftId.value = full.summary.id
      draftRevision.value = full.summary.revision
      accountId.value = full.content.accountId || mail.accounts[0]?.id || ''
      fromEmail.value = full.content.from || currentAccount.value?.email || ''
      toText.value = full.content.toText || ''
      ccText.value = full.content.ccText || ''
      subject.value = full.content.subject || ''
      bodyText.value = full.content.bodyText || ''
      inReplyTo.value = full.content.inReplyTo || null
      existingFileIds.value = (full.files || []).map(f => f.id)
      existingFileNames.value = (full.files || []).map(f => f.name)
      draftHint.value = '已载入同步草稿'
    } catch (err) {
      errorMsg.value = err instanceof Error ? err.message : '载入草稿失败'
    }
    return
  }

  if (props.replyDetail) {
    const d = props.replyDetail
    accountId.value = d.summary.accountId || mail.accounts[0]?.id || ''
    fromEmail.value = d.summary.accountEmail || currentAccount.value?.email || ''
    const replyTarget = d.summary.replyTo?.[0]?.email || d.summary.from.email
    toText.value = replyTarget || ''
    subject.value = normalizeReplySubject(d.summary.subject)
    inReplyTo.value = d.messageId || d.summary.messageId || null
    bodyText.value = ''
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
    errorMsg.value = `每封邮件最多 ${MAX_SEND_ATTACHMENTS} 个附件`
    return
  }
  const bytes = next.reduce((s, f) => s + f.size, 0)
  if (bytes > MAX_SEND_ATTACHMENT_BYTES) {
    errorMsg.value = '附件合计不能超过 10 MB'
    return
  }
  errorMsg.value = null
  files.value = next
}

async function handleSaveDraft() {
  if (!accountId.value) {
    errorMsg.value = '请先选择发件邮箱'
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
    draftHint.value = '草稿已同步至云端'
    mail.showToast('草稿已同步', 'success')
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '保存草稿失败'
  } finally {
    savingDraft.value = false
  }
}

async function handleSend() {
  errorMsg.value = null
  const to = parseEmailList(toText.value)
  const cc = parseEmailList(ccText.value)
  if (!accountId.value || !fromEmail.value) {
    errorMsg.value = '请先配置并选择发件邮箱'
    return
  }
  if (to.length === 0) {
    errorMsg.value = '请至少填写一个收件人邮箱'
    return
  }
  if (!subject.value.trim() && !bodyText.value.trim() && files.value.length === 0) {
    errorMsg.value = '请填写主题或正文'
    return
  }

  sending.value = true
  try {
    const result = await mail.sendMailSafe(
      {
        requestId: draftRevision.value || generateUuid(),
        accountId: accountId.value,
        from: fromEmail.value,
        to,
        cc,
        subject: subject.value.trim() || '(无主题)',
        bodyText: bodyText.value,
        inReplyTo: inReplyTo.value,
        references: inReplyTo.value ? [inReplyTo.value] : [],
        draftId: draftId.value
      },
      files.value
    )
    if (result.status === 'SENT') {
      mail.showToast('邮件已提交发送', 'success')
      emit('sent')
      emit('close')
    } else {
      errorMsg.value = `提交状态：${result.status}，请勿重复发送，可稍后查询状态`
    }
  } catch (err) {
    errorMsg.value = err instanceof Error ? err.message : '发送失败'
  } finally {
    sending.value = false
  }
}
</script>

<template>
  <div class="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-3 sm:p-6" @click.self="emit('close')">
    <div class="flex max-h-[90vh] w-full max-w-2xl flex-col overflow-hidden rounded-2xl border border-[#d4ded5] bg-white shadow-2xl">
      <div class="flex items-center justify-between border-b border-[#d4ded5] bg-[#f6f8f2] px-5 py-3.5">
        <div>
          <h2 class="text-base font-bold text-[#142e2a]">
            {{ replyDetail ? '回复邮件' : initialDraft ? '继续编辑同步草稿' : '撰写新邮件' }}
          </h2>
          <p v-if="draftHint" class="text-[11px] text-[#145a46]">{{ draftHint }}</p>
        </div>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="emit('close')"
        >
          关闭
        </button>
      </div>

      <div class="min-h-0 flex-1 space-y-3 overflow-y-auto px-5 py-4 text-sm">
        <div class="grid gap-3 sm:grid-cols-2">
          <div>
            <label class="block text-xs font-semibold text-[#142e2a]">发件邮箱</label>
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
            <label class="block text-xs font-semibold text-[#142e2a]">发件身份</label>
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

        <div>
          <label class="block text-xs font-semibold text-[#142e2a]">收件人（多个用逗号分隔）</label>
          <input
            v-model="toText"
            type="text"
            placeholder="alice@example.com, bob@example.com"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] px-3 py-1.5 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          >
        </div>

        <div>
          <label class="block text-xs font-semibold text-[#142e2a]">抄送（可选）</label>
          <input
            v-model="ccText"
            type="text"
            placeholder="cc@example.com"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] px-3 py-1.5 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          >
        </div>

        <div>
          <label class="block text-xs font-semibold text-[#142e2a]">主题</label>
          <input
            v-model="subject"
            type="text"
            placeholder="邮件主题"
            class="mt-1 w-full rounded-lg border border-[#b9cabd] px-3 py-1.5 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          >
        </div>

        <div>
          <label class="block text-xs font-semibold text-[#142e2a]">正文</label>
          <textarea
            v-model="bodyText"
            rows="9"
            placeholder="输入邮件内容…"
            class="mt-1 w-full resize-y rounded-xl border border-[#b9cabd] px-3 py-2 text-sm text-[#142e2a] focus:border-[#145a46] focus:outline-none"
          />
        </div>

        <!-- Attachments -->
        <div class="space-y-1.5">
          <div class="flex items-center justify-between">
            <span class="text-xs font-semibold text-[#142e2a]">附件（最多 8 个，合计 ≤ 10 MB）</span>
            <input ref="fileInputRef" type="file" multiple class="hidden" @change="onPickFiles">
            <button
              type="button"
              class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 text-xs font-medium text-[#142e2a] hover:bg-[#e9f1e9]"
              @click="fileInputRef?.click()"
            >
              + 添加附件
            </button>
          </div>
          <div v-if="existingFileNames.length > 0" class="flex flex-wrap gap-1.5">
            <span
              v-for="name in existingFileNames"
              :key="name"
              class="rounded-lg bg-[#e8f3ea] px-2 py-0.5 text-xs text-[#145a46]"
            >
              📎 {{ name }}（已随草稿同步）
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
          {{ savingDraft ? '同步中…' : '保存同步草稿' }}
        </button>
        <div class="flex items-center gap-2">
          <button
            type="button"
            class="rounded-lg border border-[#c3d3c6] bg-white px-3.5 py-2 text-xs font-medium text-[#52635c]"
            @click="emit('close')"
          >
            取消
          </button>
          <button
            type="button"
            class="rounded-lg bg-[#145a46] px-5 py-2 text-xs font-semibold text-white hover:bg-[#104b3b] disabled:opacity-60"
            :disabled="sending"
            @click="handleSend"
          >
            {{ sending ? '发送中…' : '发送邮件' }}
          </button>
        </div>
      </div>
    </div>
  </div>
</template>
