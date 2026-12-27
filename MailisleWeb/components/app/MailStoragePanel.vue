<script setup lang="ts">
import { useAuthStore } from '~/stores/auth'
import type { StorageView } from '~/types/mailisle'

const auth = useAuthStore()
const { t } = useI18n()
const usage = ref<StorageView>()
const days = ref(0)
const size = ref(0)
const busy = ref(false)
const feedback = ref('')
const mib = (bytes: number) => (bytes / 1048576).toFixed(2)

async function update(action: 'load' | 'save' | 'clear') {
  if (busy.value) return
  if (action === 'clear' && !window.confirm(t(
    'Clear downloadable incoming bodies across accounts? Original mail, sent mail and drafts stay intact. Reopen messages to search their bodies again.',
    '清理所有账户可重新下载的收信正文？原邮箱、已发邮件和草稿不受影响。清理后需重新打开邮件才能搜索其正文。'
  ))) return
  busy.value = true
  feedback.value = ''
  try {
    const data = action === 'clear' ? await auth.api.clearServerBodies()
      : action === 'save' ? await auth.api.saveCachePolicy({ retentionDays: days.value, maxMiB: size.value })
        : await auth.api.cacheUsage()
    usage.value = data
    if (action !== 'clear') {
      days.value = data.policy.retentionDays
      size.value = data.policy.maxMiB
    }
    if (action === 'save') feedback.value = t('Saved', '设置已保存')
    if (action === 'clear') feedback.value = t('Cleared ' + data.removed + ' bodies', '已清理 ' + data.removed + ' 封正文')
  } catch (err) {
    feedback.value = err instanceof Error ? err.message : t('Request failed', '操作失败')
  } finally {
    busy.value = false
  }
}
onMounted(() => update('load'))
</script>

<template>
  <form class="space-y-4 text-[#142e2a]" @submit.prevent="update('save')">
    <div class="flex items-center justify-between">
      <strong>{{ t('Server cache', '服务器缓存') }}</strong>
      <button class="text-[#145a46] underline" type="button" :disabled="busy" @click="update('load')">
        {{ busy ? t('Working…', '处理中…') : t('Refresh', '刷新') }}
      </button>
    </div>
    <template v-if="usage">
      <div class="space-y-2 rounded-xl border border-[#d4ded5] bg-[#f6f8f2] p-4">
        <p>{{ t('Indexed', '全文索引') }} {{ usage.indexed }} / {{ usage.messages }}</p>
        <p>{{ t('Bodies', '正文') }} {{ mib(usage.bodyBytes) }} MiB · {{ t('Reclaimable', '可清理') }} {{ mib(usage.reclaimableBytes) }} MiB</p>
      </div>
      <p>{{ t('Oldest downloadable incoming bodies are cleared first. Set either limit to 0 to disable it.', '自动清理可重新下载的收信正文，按下载时间从旧到新。每项填 0 可关闭该限制。') }}</p>
      <div class="grid gap-3 sm:grid-cols-2">
        <label>{{ t('Retention days', '保留天数') }}
          <input v-model.number="days" type="number" required min="0" max="3650" :disabled="busy" class="mt-1 w-full rounded-lg border border-[#b9cabd] px-3 py-2">
        </label>
        <label>{{ t('Reclaimable body limit (MiB)', '可清理正文上限 (MiB)') }}
          <input v-model.number="size" type="number" required min="0" max="1048576" :disabled="busy" class="mt-1 w-full rounded-lg border border-[#b9cabd] px-3 py-2">
        </label>
      </div>
      <div class="flex flex-wrap justify-between gap-2">
        <button type="button" class="rounded-lg border border-[#e3c4b8] px-3 py-2 text-[#8a3a26] disabled:opacity-50"
          :disabled="busy || !usage.reclaimableBytes" @click="update('clear')">{{ t('Clear bodies now', '立即清理正文') }}</button>
        <button type="submit" class="rounded-lg bg-[#145a46] px-4 py-2 text-white" :disabled="busy">{{ t('Save', '保存') }}</button>
      </div>
    </template>
    <p role="status">{{ feedback }}</p>
  </form>
</template>
