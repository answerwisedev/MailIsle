<script setup lang="ts">
import MailStoragePanel from './MailStoragePanel.vue'
import { useMailStore } from '~/stores/mail'

const emit = defineEmits<{
  close: []
}>()

const mail = useMailStore()
const { t } = useI18n()

const tab = ref<'labels' | 'rules' | 'templates' | 'storage'>('labels')
const busy = ref(false)

// Label form
const labelName = ref('')
const labelColor = ref('#145a46')
const presetColors = ['#145a46', '#a84b34', '#2a5d9f', '#8e5c1a', '#6b469c', '#3c6e47']

// Rule form
const ruleName = ref('')
const ruleMatchFrom = ref('')
const ruleMatchBody = ref('')
const ruleMatchSubject = ref('')
const ruleMatchAttachment = ref(false)
const ruleMarkRead = ref(true)
const ruleArchive = ref(false)
const ruleTrash = ref(false)
const ruleSpam = ref(false)
const ruleMoveFolder = ref('')
const ruleLabelId = ref('')
const runningRules = ref(false)

// Template form
const tplName = ref('')
const tplShortcut = ref('')
const tplSubject = ref('')
const tplBody = ref('')

onMounted(() => {
  Promise.all([
    mail.refreshLabels().catch(() => {}),
    mail.refreshRules().catch(() => {}),
    mail.refreshTemplates().catch(() => {})
  ])
})

async function submitLabel() {
  if (!labelName.value.trim() || busy.value) return
  busy.value = true
  try {
    await mail.createLabel({ name: labelName.value.trim(), color: labelColor.value })
    labelName.value = ''
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to create label', '创建标签失败'), 'error')
  } finally {
    busy.value = false
  }
}

async function submitRule() {
  if (!ruleName.value.trim() || busy.value) return
  busy.value = true
  try {
    await mail.createRule({
      name: ruleName.value.trim(),
      matchFrom: ruleMatchFrom.value.trim(),
      matchBody: ruleMatchBody.value.trim(),
      matchSubject: ruleMatchSubject.value.trim(),
      matchHasAttachment: ruleMatchAttachment.value,
      actionMarkRead: ruleMarkRead.value,
      actionArchive: ruleArchive.value,
      actionTrash: ruleTrash.value,
      actionSpam: ruleSpam.value,
      actionMoveFolder: ruleMoveFolder.value.trim() || null,
      actionLabelId: ruleLabelId.value || null
    })
    ruleName.value = ''
    ruleMatchFrom.value = ''
    ruleMatchSubject.value = ''
    ruleMatchAttachment.value = false
    ruleArchive.value = false
    ruleMatchBody.value = ''
    ruleTrash.value = false
    ruleSpam.value = false
    ruleMoveFolder.value = ''
    ruleLabelId.value = ''
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to create rule', '创建规则失败'), 'error')
  } finally {
    busy.value = false
  }
}

async function handleRunRules() {
  if (runningRules.value) return
  runningRules.value = true
  try {
    await mail.runRulesNow()
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to run rules', '执行规则失败'), 'error')
  } finally {
    runningRules.value = false
  }
}

async function submitTemplate() {
  if (!tplName.value.trim() || !tplBody.value.trim() || busy.value) return
  busy.value = true
  try {
    await mail.createTemplate({
      name: tplName.value.trim(),
      shortcut: tplShortcut.value.trim(),
      subject: tplSubject.value.trim(),
      bodyText: tplBody.value
    })
    tplName.value = ''
    tplShortcut.value = ''
    tplSubject.value = ''
    tplBody.value = ''
  } catch (err) {
    mail.showToast(err instanceof Error ? err.message : t('Failed to save template', '保存模板失败'), 'error')
  } finally {
    busy.value = false
  }
}
</script>

<template>
  <div class="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-3 sm:p-6" @click.self="emit('close')">
    <div class="flex max-h-[88vh] w-full max-w-2xl flex-col overflow-hidden rounded-2xl border border-[#d4ded5] bg-white shadow-2xl">
      <div class="flex items-center justify-between border-b border-[#d4ded5] bg-[#f6f8f2] px-5 py-3.5">
        <div class="flex items-center gap-2">
          <h2 class="text-base font-bold text-[#142e2a]">
            {{ t('Productivity: Labels · Rules · Templates', '效率工具：标签 · 规则 · 模板') }}
          </h2>
        </div>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="emit('close')"
        >
          {{ t('Close', '关闭') }}
        </button>
      </div>

      <!-- Tabs -->
      <div class="flex flex-wrap border-b border-[#d4ded5] bg-white px-5 pt-2 text-xs font-semibold">
        <button
          type="button"
          class="border-b-2 px-3 py-2 transition"
          :class="tab === 'labels' ? 'border-[#145a46] text-[#145a46]' : 'border-transparent text-[#52635c]'"
          @click="tab = 'labels'"
        >
          {{ t('Labels', '彩色标签') }} ({{ mail.labels.length }})
        </button>
        <button
          type="button"
          class="border-b-2 px-3 py-2 transition"
          :class="tab === 'rules' ? 'border-[#145a46] text-[#145a46]' : 'border-transparent text-[#52635c]'"
          @click="tab = 'rules'"
        >
          {{ t('Rules', '自动规则') }} ({{ mail.rules.length }})
        </button>
        <button
          type="button"
          class="border-b-2 px-3 py-2 transition"
          :class="tab === 'templates' ? 'border-[#145a46] text-[#145a46]' : 'border-transparent text-[#52635c]'"
          @click="tab = 'templates'"
        >
          {{ t('Templates', '回复模板') }} ({{ mail.templates.length }})
        </button>
        <button type="button" class="border-b-2 px-3 py-2 transition"
          :class="tab === 'storage' ? 'border-[#145a46] text-[#145a46]' : 'border-transparent text-[#52635c]'"
          @click="tab = 'storage'">{{ t('Server cache', '服务器缓存') }}</button>
      </div>

      <div class="min-h-0 flex-1 space-y-4 overflow-y-auto p-5 text-xs">
        <!-- LABELS TAB -->
        <template v-if="tab === 'labels'">
          <div class="space-y-2 rounded-xl border border-[#d4ded5] bg-[#f6f8f2] p-3.5">
            <div class="font-semibold text-[#142e2a]">{{ t('Create Cross-Mailbox Label', '新建跨邮箱标签') }}</div>
            <div class="flex flex-wrap items-center gap-2">
              <input
                v-model="labelName"
                type="text"
                :placeholder="t('e.g., Todo / Finance / VIP', '例如：待办 / 报销 / VIP')"
                class="min-w-[10rem] flex-1 rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5"
              >
              <div class="flex items-center gap-1">
                <button
                  v-for="c in presetColors"
                  :key="c"
                  type="button"
                  class="h-6 w-6 rounded-full border-2"
                  :style="{ backgroundColor: c, borderColor: labelColor === c ? '#142e2a' : 'transparent' }"
                  @click="labelColor = c"
                />
              </div>
              <button
                type="button"
                class="rounded-lg bg-[#145a46] px-3 py-1.5 font-semibold text-white hover:bg-[#104b3b]"
                :disabled="busy || !labelName.trim()"
                @click="submitLabel"
              >
                {{ t('Add', '添加标签') }}
              </button>
            </div>
          </div>

          <div v-if="mail.labels.length === 0" class="py-6 text-center text-[#52635c]">
            {{ t('No labels created yet.', '还没有创建标签。') }}
          </div>
          <div v-else class="flex flex-wrap gap-2">
            <div
              v-for="label in mail.labels"
              :key="label.id"
              class="inline-flex items-center gap-2 rounded-full border border-[#d4ded5] bg-white px-3 py-1"
            >
              <span class="h-2.5 w-2.5 rounded-full" :style="{ backgroundColor: label.color }" />
              <span class="font-medium text-[#142e2a]">{{ label.name }}</span>
              <button type="button" class="text-[#8a3a26] hover:underline" @click="mail.deleteLabel(label.id)">×</button>
            </div>
          </div>
        </template>

        <!-- RULES TAB -->
        <template v-else-if="tab === 'rules'">
          <div class="space-y-2.5 rounded-xl border border-[#d4ded5] bg-[#f6f8f2] p-3.5">
            <div class="flex items-center justify-between">
              <span class="font-semibold text-[#142e2a]">{{ t('Create Mail Rule', '新建自动分拣规则') }}</span>
              <button
                v-if="mail.rules.length > 0"
                type="button"
                class="rounded-lg border border-[#145a46] bg-white px-2.5 py-1 font-semibold text-[#145a46] hover:bg-[#e8f3ea]"
                :disabled="runningRules"
                @click="handleRunRules"
              >
                {{ runningRules ? t('Running…', '执行中…') : t('Run Rules Now', '立即对收件箱运行全部规则') }}
              </button>
            </div>
            <p>{{ t('New mail is filtered before alerts. Body filters download content. Manual runs check the latest 200 inbox messages.', '新来信在通知前自动处理。正文条件会下载邮件。手动执行检查最近 200 封收件箱邮件。') }}</p>
            <div class="grid gap-2 sm:grid-cols-2">
              <input v-model="ruleMatchBody" type="text" maxlength="200" :placeholder="t('Body contains', '正文包含（可选）')" class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5">
              <input v-model="ruleName" type="text" :placeholder="t('Rule name', '规则名称')" class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5">
              <input v-model="ruleMatchFrom" type="text" :placeholder="t('From contains', '发件人包含（可选）')" class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5">
              <input v-model="ruleMatchSubject" type="text" :placeholder="t('Subject contains', '主题包含（可选）')" class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5">
            </div>
            <div class="flex flex-wrap items-center gap-3 text-[#142e2a]">
              <label class="inline-flex items-center gap-1"><input v-model="ruleMatchAttachment" type="checkbox"> {{ t('Has attachment', '仅含附件') }}</label>
              <label class="inline-flex items-center gap-1"><input v-model="ruleMarkRead" type="checkbox"> {{ t('Mark read', '标为已读') }}</label>
              <label class="inline-flex items-center gap-1"><input v-model="ruleArchive" :disabled="ruleSpam || ruleTrash || !!ruleMoveFolder.trim()" type="checkbox"> {{ t('Archive', '自动归档') }}</label>
              <label class="inline-flex items-center gap-1"><input v-model="ruleTrash" :disabled="ruleSpam || ruleArchive || !!ruleMoveFolder.trim()" type="checkbox"> {{ t('Trash', '移入垃圾箱') }}</label>
              <label class="inline-flex items-center gap-1"><input v-model="ruleSpam" :disabled="ruleTrash || ruleArchive || !!ruleMoveFolder.trim()" type="checkbox"> {{ t('Mark spam', '标垃圾邮件') }}</label>
            </div>
            <div class="flex flex-wrap items-center gap-2">
              <input v-model="ruleMoveFolder" :disabled="ruleSpam || ruleTrash || ruleArchive" type="text" :placeholder="t('Move to folder', '移动到文件夹（可选）')" class="min-w-[10rem] flex-1 rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5">
              <select v-model="ruleLabelId" class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5">
                <option value="">{{ t('Apply label (optional)', '附加标签（可选）') }}</option>
                <option v-for="l in mail.labels" :key="l.id" :value="l.id">{{ l.name }}</option>
              </select>
              <button
                type="button"
                class="rounded-lg bg-[#145a46] px-3 py-1.5 font-semibold text-white hover:bg-[#104b3b]"
                :disabled="busy || !ruleName.trim()"
                @click="submitRule"
              >
                {{ t('Save Rule', '保存规则') }}
              </button>
            </div>
          </div>

          <div v-if="mail.rules.length === 0" class="py-6 text-center text-[#52635c]">
            {{ t('No rules yet.', '还没有自动规则。') }}
          </div>
          <div v-else class="divide-y divide-[#e6ede7] rounded-xl border border-[#d4ded5]">
            <div v-for="rule in mail.rules" :key="rule.id" class="flex items-center justify-between gap-3 px-3.5 py-2.5">
              <div class="min-w-0">
                <div class="font-semibold text-[#142e2a]">{{ rule.name }}</div>
                <div class="text-[11px] text-[#52635c]">
                  <span v-if="rule.matchFrom">{{ t('From:', '发件人:') }}{{ rule.matchFrom }} · </span>
                  <span v-if="rule.matchSubject">{{ t('Subject:', '主题:') }}{{ rule.matchSubject }} · </span>
                  <span v-if="rule.matchBody">{{ t(`Body contains "${rule.matchBody}"`, `正文含“${rule.matchBody}”`) }} · </span>
                  <span v-if="rule.matchHasAttachment">{{ t('Has attachment', '含附件') }} · </span>
                  <span v-if="rule.actionTrash">{{ t('Move to Trash', '移入垃圾箱') }} </span>
                  <span v-if="rule.actionLabelId">{{ t('Apply label', '添加标签') }} </span>
                  <span v-if="rule.actionMarkRead">{{ t('Mark read', '标已读') }} </span>
                  <span v-if="rule.actionArchive">{{ t('Archive', '归档') }} </span>
                  <span v-if="rule.actionSpam">{{ t('Mark spam', '垃圾邮件') }} </span>
                  <span v-if="rule.actionMoveFolder">{{ t('Move to ', '移至 ') }}{{ rule.actionMoveFolder }} </span>
                </div>
              </div>
              <div class="flex shrink-0 items-center gap-2">
                <button
                  type="button"
                  class="rounded border px-2 py-0.5 text-[11px]"
                  :class="rule.enabled ? 'border-[#145a46] text-[#145a46]' : 'border-[#c3d3c6] text-[#52635c]'"
                  @click="mail.toggleRule(rule)"
                >
                  {{ rule.enabled ? t('On', '已启用') : t('Off', '已停用') }}
                </button>
                <button type="button" class="text-[#8a3a26] hover:underline" @click="mail.deleteRule(rule.id)">
                  {{ t('Delete', '删除') }}
                </button>
              </div>
            </div>
          </div>
        </template>

        <!-- TEMPLATES TAB -->
        <MailStoragePanel v-else-if="tab === 'storage'" />
        <template v-else>
          <div class="space-y-2 rounded-xl border border-[#d4ded5] bg-[#f6f8f2] p-3.5">
            <div class="font-semibold text-[#142e2a]">{{ t('Create Reply Template', '新建常用回复模板') }}</div>
            <div class="grid gap-2 sm:grid-cols-3">
              <input v-model="tplName" type="text" :placeholder="t('Template name', '模板名称')" class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5">
              <input v-model="tplShortcut" type="text" :placeholder="t('Shortcut (e.g. ack)', '快捷指令（如 ack）')" class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5">
              <input v-model="tplSubject" type="text" :placeholder="t('Subject (optional)', '默认主题（可选）')" class="rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5">
            </div>
            <textarea
              v-model="tplBody"
              rows="3"
              :placeholder="t('Template body…', '输入模板正文… 写信时可一键插入或输入 /快捷指令 展开')"
              class="w-full rounded-lg border border-[#b9cabd] bg-white px-2.5 py-1.5"
            />
            <div class="text-right">
              <button
                type="button"
                class="rounded-lg bg-[#145a46] px-3 py-1.5 font-semibold text-white hover:bg-[#104b3b]"
                :disabled="busy || !tplName.trim() || !tplBody.trim()"
                @click="submitTemplate"
              >
                {{ t('Save Template', '保存模板') }}
              </button>
            </div>
          </div>

          <div v-if="mail.templates.length === 0" class="py-6 text-center text-[#52635c]">
            {{ t('No templates saved yet.', '还没有保存模板。') }}
          </div>
          <div v-else class="divide-y divide-[#e6ede7] rounded-xl border border-[#d4ded5]">
            <div v-for="tpl in mail.templates" :key="tpl.id" class="flex items-start justify-between gap-3 px-3.5 py-2.5">
              <div class="min-w-0">
                <div class="flex items-center gap-2 font-semibold text-[#142e2a]">
                  <span>{{ tpl.name }}</span>
                  <kbd v-if="tpl.shortcut" class="rounded bg-[#e8f3ea] px-1.5 py-0.5 font-mono text-[10px] text-[#145a46]">/{{ tpl.shortcut }}</kbd>
                </div>
                <div class="mt-0.5 line-clamp-2 text-[11px] text-[#52635c]">{{ tpl.bodyText }}</div>
              </div>
              <button type="button" class="shrink-0 text-[#8a3a26] hover:underline" @click="mail.deleteTemplate(tpl.id)">
                {{ t('Delete', '删除') }}
              </button>
            </div>
          </div>
        </template>
      </div>
    </div>
  </div>
</template>
