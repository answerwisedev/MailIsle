<script setup lang="ts">
import { useMailStore } from '~/stores/mail'
import { formatMailTime } from '~/utils/format'

const emit = defineEmits<{
  close: []
}>()

const mail = useMailStore()
const { t, isZh } = useI18n()
const busyId = ref<string | null>(null)

onMounted(() => {
  mail.refreshScheduledSends().catch(() => {})
})

async function handleCancel(id: string) {
  busyId.value = id
  try {
    await mail.cancelScheduledSend(id)
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to cancel', '取消失败'), 'error')
  } finally {
    busyId.value = null
  }
}

function statusLabel(status: string): string {
  if (status === 'SCHEDULED') return t('Scheduled', '等待发送')
  if (status === 'SENDING') return t('Sending', '发送中')
  if (status === 'FAILED') return t('Failed', '发送失败')
  if (status === 'UNKNOWN') return t('Status pending', '状态待确认')
  return status
}

function formatExactTime(value: string): string {
  return new Date(value).toLocaleString(isZh.value ? 'zh-CN' : 'en-US')
}
</script>

<template>
  <div class="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-3 sm:p-6" @click.self="emit('close')">
    <div class="flex max-h-[84vh] w-full max-w-xl flex-col overflow-hidden rounded-2xl border border-[#d4ded5] bg-white shadow-2xl">
      <div class="flex items-center justify-between border-b border-[#d4ded5] bg-[#f6f8f2] px-5 py-3.5">
        <div>
          <h2 class="text-base font-bold text-[#142e2a]">{{ t('Scheduled Sends', '定时发送队列') }}</h2>
          <p class="text-[11px] text-[#52635c]">{{ t('Cancel anytime before delivery; once sending starts, the original request ID prevents duplicate sends.', '到点前可随时取消；已开始投递后按原请求 ID 防重发。') }}</p>
        </div>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="emit('close')"
        >
          {{ t('Close', '关闭') }}
        </button>
      </div>

      <div class="min-h-0 flex-1 overflow-y-auto divide-y divide-[#e6ede7]">
        <div v-if="mail.scheduledSends.length === 0" class="py-12 text-center text-xs text-[#52635c]">
          {{ t('No scheduled messages pending.', '暂无待发送的定时邮件。') }}
        </div>

        <div
          v-for="item in mail.scheduledSends"
          :key="item.id"
          class="flex items-start justify-between gap-3 px-5 py-3.5"
        >
          <div class="min-w-0 flex-1">
            <div class="flex items-center gap-2">
              <span class="truncate text-sm font-semibold text-[#142e2a]">{{ item.subject || t('(No subject)', '(无主题)') }}</span>
              <span class="shrink-0 rounded-full bg-[#e8f3ea] px-2 py-0.5 text-[10px] font-semibold text-[#145a46]">
                {{ statusLabel(item.status) }}
              </span>
            </div>
            <div class="mt-0.5 truncate text-xs text-[#52635c]">
              {{ t('To: ', '收件人：') }}{{ item.to.join(', ') }}
              <span v-if="item.attachmentCount"> · 📎 {{ item.attachmentCount }}</span>
            </div>
            <div class="mt-0.5 text-[11px] text-[#145a46]">
              {{ t(`Scheduled for: ${formatMailTime(item.sendAt)} (${formatExactTime(item.sendAt)})`, `预定发送：${formatMailTime(item.sendAt)}（${formatExactTime(item.sendAt)}）`) }}
            </div>
            <div v-if="item.lastError" class="mt-1 text-[11px] text-[#8a3a26]">
              {{ item.lastError }}
            </div>
          </div>

          <button
            v-if="item.status === 'SCHEDULED'"
            type="button"
            class="shrink-0 rounded-lg border border-[#e3c4b8] bg-white px-2.5 py-1 text-xs font-medium text-[#8a3a26] hover:bg-[#fdf5f2] disabled:opacity-60"
            :disabled="busyId === item.id"
            @click="handleCancel(item.id)"
          >
            {{ busyId === item.id ? t('Canceling…', '取消中…') : t('Cancel', '取消定时') }}
          </button>
        </div>
      </div>
    </div>
  </div>
</template>
