<script setup lang="ts">
import { useMailStore } from '~/stores/mail'
import type { DraftSummary } from '~/types/mailisle'
import { formatMailTime } from '~/utils/format'

const emit = defineEmits<{
  close: []
  openDraft: [draft: DraftSummary]
}>()

const mail = useMailStore()
const { t } = useI18n()

onMounted(() => {
  mail.refreshDrafts()
})
</script>

<template>
  <div class="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-3 sm:p-6" @click.self="emit('close')">
    <div class="flex max-h-[85vh] w-full max-w-2xl flex-col overflow-hidden rounded-2xl border border-[#d4ded5] bg-white shadow-2xl">
      <div class="flex items-center justify-between border-b border-[#d4ded5] bg-[#f6f8f2] px-5 py-3.5">
        <h2 class="text-base font-bold text-[#142e2a]">{{ t(`Synced Drafts (${mail.drafts.length})`, `跨设备同步草稿（${mail.drafts.length}）`) }}</h2>
        <div class="flex items-center gap-2">
          <button
            type="button"
            class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1 text-xs font-medium text-[#145a46] hover:bg-[#e9f1e9]"
            :disabled="mail.loadingDrafts"
            @click="mail.refreshDrafts()"
          >
            {{ mail.loadingDrafts ? t('Refreshing…', '刷新中…') : t('Refresh', '刷新') }}
          </button>
          <button
            type="button"
            class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1 text-xs font-semibold text-[#142e2a]"
            @click="emit('close')"
          >
            {{ t('Close', '关闭') }}
          </button>
        </div>
      </div>

      <div class="min-h-0 flex-1 overflow-y-auto divide-y divide-[#e6ede7]">
        <div v-if="mail.drafts.length === 0" class="py-12 text-center text-sm text-[#52635c]">
          {{ t('No synced cloud drafts yet. Drafts are automatically saved and synced when editing in chat or compose.', '暂无云端同步草稿。在聊天或写信页编辑时会自动保存并同步。') }}
        </div>

        <div
          v-for="draft in mail.drafts"
          :key="draft.id"
          class="flex items-start justify-between gap-3 px-5 py-3.5 hover:bg-[#f6f8f2]"
        >
          <div class="min-w-0 flex-1">
            <div class="truncate text-sm font-bold text-[#142e2a]">
              {{ draft.subject || t('(Untitled draft)', '(无主题草稿)') }}
            </div>
            <div class="mt-0.5 truncate text-xs text-[#52635c]">
              {{ t('To: ', '收件人：') }}{{ draft.recipient || draft.contactEmail || t('Unspecified', '未填写') }} · {{ t('Updated ', '更新于 ') }}{{ formatMailTime(draft.updatedAt) }}
            </div>
            <div v-if="draft.preview" class="mt-1 line-clamp-2 text-xs text-[#52635c]">
              {{ draft.preview }}
            </div>
          </div>

          <div class="flex shrink-0 items-center gap-1.5 text-xs">
            <button
              type="button"
              class="rounded-lg bg-[#145a46] px-3 py-1.5 font-semibold text-white hover:bg-[#104b3b]"
              @click="emit('openDraft', draft)"
            >
              {{ t('Continue editing', '继续编辑') }}
            </button>
            <button
              type="button"
              class="rounded-lg border border-[#e3c4b8] bg-white px-2.5 py-1.5 font-medium text-[#8a3a26] hover:bg-[#fdf5f2]"
              @click="mail.deleteSyncedDraft(draft.id, draft.revision)"
            >
              {{ t('Delete', '删除') }}
            </button>
          </div>
        </div>
      </div>
    </div>
  </div>
</template>
