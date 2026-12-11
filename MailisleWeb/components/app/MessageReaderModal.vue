<script setup lang="ts">
import { useAuthStore } from '~/stores/auth'
import { useMailStore } from '~/stores/mail'
import type { AttachmentView, FolderView, MessageDetail } from '~/types/mailisle'
import {
  extractVerificationCode,
  formatAddress,
  formatBytes,
  formatMailTime,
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
}>()

const auth = useAuthStore()
const mail = useMailStore()

const showExternalImages = ref(false)
const preferPlainText = ref(false)
const cidBlobUrls = ref<Record<string, string>>({})
const downloadingPart = ref<string | null>(null)
const previewAttachment = ref<{ name: string; url: string; kind: 'image' | 'pdf' } | null>(null)
const confirmDelete = ref(false)
const showMoveMenu = ref(false)
const showLabelMenu = ref(false)
const accountFolders = ref<FolderView[]>([])
const loadingFolders = ref(false)
const unsubscribing = ref(false)
const rsvpSending = ref(false)
const rawSourceText = ref<string | null>(null)
const loadingRaw = ref(false)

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
  showExternalImages.value = false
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
  (next) => {
    if (next) loadCidImages(next)
    else revokeBlobUrls()
  },
  { immediate: true }
)

onBeforeUnmount(() => {
  revokeBlobUrls()
})

const sanitized = computed(() => {
  if (!props.detail?.bodyHtml) {
    return { html: '', blockedExternalImages: 0 }
  }
  return sanitizeMailHtml(props.detail.bodyHtml, {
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
    <div class="flex max-h-[90vh] w-full max-w-4xl flex-col overflow-hidden rounded-2xl border border-[#d4ded5] bg-white shadow-2xl">
      <!-- Header -->
      <div class="flex items-start justify-between gap-4 border-b border-[#d4ded5] bg-[#f6f8f2] px-5 py-4">
        <div class="min-w-0 flex-1">
          <h2 class="truncate text-lg font-bold text-[#142e2a]">
            {{ detail?.summary.subject || (loading ? '正在加载邮件正文…' : '邮件正文') }}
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
          v-if="detail.bodyHtml"
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1.5 font-medium text-[#52635c] hover:bg-[#e9f1e9]"
          @click="preferPlainText = !preferPlainText"
        >
          {{ preferPlainText ? 'HTML' : '纯文本' }}
        </button>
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
            v-if="!detail.summary.inTrash"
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
              <span class="text-[#8a3a26]">不可恢复，确认删除？</span>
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
        <div v-if="loading" class="py-12 text-center text-sm text-[#52635c]">
          正在从后端读取邮件正文…
        </div>
        <div v-else-if="error" class="rounded-xl border border-[#e3c4b8] bg-[#fdf5f2] p-4 text-sm text-[#8a3a26]">
          {{ error }}
        </div>
        <template v-else-if="detail">
          <div
            v-if="!preferPlainText && sanitized.html"
            class="mail-html-body overflow-x-auto text-sm leading-relaxed text-[#142e2a]"
            v-html="sanitized.html"
          />
          <pre
            v-else
            class="whitespace-pre-wrap break-words font-sans text-sm leading-relaxed text-[#142e2a]"
          >{{ detail.bodyText || '(无正文内容)' }}</pre>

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
