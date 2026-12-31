<script setup lang="ts">
import { useMailStore } from '~/stores/mail'
import { useUiPrefs } from '~/composables/useUiPrefs'

export interface PaletteCommand {
  id: string
  group: 'action' | 'view' | 'account' | 'search'
  title: string
  subtitle?: string
  shortcut?: string
  keywords?: string
  run: () => void
}

const props = defineProps<{
  splitPaneActive?: boolean
}>()

const emit = defineEmits<{
  close: []
  compose: []
  sync: []
  openQuickView: [query: string]
  openDrafts: []
  openScheduled: []
  openHub: [tab: 'attachments' | 'subscriptions']
  openProductivity: []
  openAccounts: []
  openSecurity: []
  selectAccount: [accountId: string | null]
  toggleSplitPane: []
  runSearch: [query: string]
}>()

const mail = useMailStore()
const ui = useUiPrefs()
const { t, isZh, toggleLocale } = useI18n()

const query = ref('')
const activeIndex = ref(0)
const inputRef = ref<HTMLInputElement | null>(null)
const listRef = ref<HTMLElement | null>(null)

watch(activeIndex, (idx) => {
  nextTick(() => {
    const el = listRef.value?.querySelector(`[data-cmd-idx="${idx}"]`)
    if (el instanceof HTMLElement) {
      el.scrollIntoView({ block: 'nearest' })
    }
  })
})

const commands = computed<PaletteCommand[]>(() => {
  const list: PaletteCommand[] = [
    {
      id: 'compose',
      group: 'action',
      title: t('Compose new email', '写新邮件'),
      subtitle: t('Open email composer', '打开写信窗口'),
      shortcut: 'C',
      keywords: 'new write send mail 写信 发送 新邮件',
      run: () => emit('compose')
    },
    {
      id: 'sync',
      group: 'action',
      title: t('Sync all mailboxes', '同步全部邮箱'),
      subtitle: t('Fetch latest messages from connected accounts', '从已连接邮箱拉取最新邮件'),
      shortcut: 'Shift+R',
      keywords: 'refresh reload fetch 刷新 同步 收信',
      run: () => emit('sync')
    },
    {
      id: 'view-inbox',
      group: 'view',
      title: t('Unified Inbox (All accounts)', '统一收件箱（全部邮箱）'),
      subtitle: t('Show messages across all mailboxes', '查看所有邮箱的收件箱'),
      keywords: 'inbox all unified 收件箱 全部',
      run: () => emit('selectAccount', null)
    },
    {
      id: 'view-starred',
      group: 'view',
      title: t('Starred Mail', '星标邮件'),
      subtitle: t('All starred messages across accounts', '跨账号查看全部星标收藏邮件'),
      keywords: 'star starred favorite 收藏 星标',
      run: () => emit('openQuickView', 'is:starred in:anywhere')
    },
    {
      id: 'view-sent',
      group: 'view',
      title: t('Sent Mail', '已发送'),
      subtitle: t('All sent messages across accounts', '跨账号查看全部已发送邮件'),
      keywords: 'sent outbox outgoing 已发送 发件箱',
      run: () => emit('openQuickView', 'in:sent')
    },
    {
      id: 'view-unread',
      group: 'view',
      title: t('All Unread Mail', '全部未读邮件'),
      subtitle: t('Unread messages across mailboxes', '查看所有未读邮件'),
      keywords: 'unread new 未读',
      run: () => emit('openQuickView', 'is:unread in:inbox')
    },
    {
      id: 'drafts',
      group: 'view',
      title: t('Synced Drafts', '同步草稿箱'),
      subtitle: t(`${mail.drafts.length} draft(s)`, `当前 ${mail.drafts.length} 封草稿`),
      keywords: 'draft drafts 草稿',
      run: () => emit('openDrafts')
    },
    {
      id: 'scheduled',
      group: 'view',
      title: t('Scheduled Sends', '定时发送队列'),
      subtitle: t(`${mail.scheduledSends.length} scheduled`, `当前 ${mail.scheduledSends.length} 封待发`),
      keywords: 'schedule timer later 定时 队列',
      run: () => emit('openScheduled')
    },
    {
      id: 'hub-attachments',
      group: 'view',
      title: t('Attachments Hub', '附件中心'),
      subtitle: t('Browse attachments across all mailboxes', '跨邮箱集中浏览与下载附件'),
      keywords: 'attachment file pdf docx xlsx 附件 文件',
      run: () => emit('openHub', 'attachments')
    },
    {
      id: 'hub-subscriptions',
      group: 'view',
      title: t('Subscriptions & Unsubscribe', '订阅与一键退订'),
      subtitle: t('Manage newsletters and RFC 8058 unsubscribe', '集中管理新闻订阅与一键退订'),
      keywords: 'newsletter unsubscribe 退订 订阅',
      run: () => emit('openHub', 'subscriptions')
    },
    {
      id: 'productivity',
      group: 'view',
      title: t('Labels, Rules & Templates', '标签 / 自动规则 / 回复模板'),
      subtitle: t('Manage labels, mail filters, and templates', '管理自定义标签、过滤规则与常用模板'),
      keywords: 'label rule filter template 标签 规则 模板',
      run: () => emit('openProductivity')
    },
    {
      id: 'accounts',
      group: 'view',
      title: t('Mailbox Accounts', '邮箱连接与账户管理'),
      subtitle: t(`${mail.accounts.length} account(s) connected`, `已连接 ${mail.accounts.length} 个邮箱`),
      keywords: 'account imap jmap gmail outlook 邮箱 账户',
      run: () => emit('openAccounts')
    },
    {
      id: 'security',
      group: 'view',
      title: t('AI / MCP Access & Security', 'AI / MCP 接入与账户安全'),
      subtitle: t('Manage MCP tokens, OAuth grants, audit log & password', '管理 AI/MCP 令牌、邮箱隔离权限与审计日志'),
      keywords: 'mcp ai claude token oauth security password 令牌 安全 审计',
      run: () => emit('openSecurity')
    },
    {
      id: 'toggle-split',
      group: 'action',
      title: props.splitPaneActive
        ? t('Switch to Modal Reader', '切换为弹窗阅读模式')
        : t('Switch to Split-Pane Reader', '切换为双栏分屏阅读模式'),
      subtitle: t('Desktop mail reading layout', '桌面端邮件阅读布局'),
      keywords: 'split pane layout modal 分栏 弹窗 布局',
      run: () => emit('toggleSplitPane')
    },
    {
      id: 'toggle-theme',
      group: 'action',
      title: t('Cycle Theme (System / Light / Dark)', '切换主题（跟随系统 / 浅色 / 深色）'),
      subtitle: ui.theme.value,
      keywords: 'theme dark light mode 主题 深色 浅色 暗黑',
      run: () => ui.cycleTheme()
    },
    {
      id: 'toggle-lang',
      group: 'action',
      title: isZh.value ? 'Switch language to English' : '切换界面语言为中文',
      keywords: 'language locale english chinese 语言 中英文',
      run: () => toggleLocale()
    }
  ]

  for (const sv of mail.savedSearches) {
    list.push({
      id: `sv-${sv.id}`,
      group: 'view',
      title: `★ ${sv.name}`,
      subtitle: sv.query,
      keywords: `smart view saved search ${sv.name} ${sv.query} 智能视图 收藏搜索`,
      run: () => emit('openQuickView', sv.query)
    })
  }

  for (const acc of mail.accounts) {
    list.push({
      id: `acc-${acc.id}`,
      group: 'account',
      title: acc.name || acc.email,
      subtitle: acc.email,
      keywords: `mailbox account ${acc.name} ${acc.email} 切换邮箱`,
      run: () => emit('selectAccount', acc.id)
    })
  }
  return list
})

const filtered = computed<PaletteCommand[]>(() => {
  const q = query.value.trim().toLowerCase()
  const base = !q
    ? commands.value
    : commands.value.filter((cmd) => {
        const hay = `${cmd.title} ${cmd.subtitle || ''} ${cmd.keywords || ''}`.toLowerCase()
        return hay.includes(q)
      })
  if (q) {
    return [
      ...base,
      {
        id: 'search-direct',
        group: 'search',
        title: t(`Search all mail for "${query.value.trim()}"`, `全文搜索邮件：「${query.value.trim()}」`),
        subtitle: t('Supports from:, filename:, newer_than:7d, label:, -exclude', '支持 from:、filename:、newer_than:7d、label:、-排除'),
        shortcut: '↵',
        run: () => emit('runSearch', query.value.trim())
      }
    ]
  }
  return base
})

watch(filtered, () => {
  activeIndex.value = 0
})

function execute(cmd: PaletteCommand) {
  emit('close')
  cmd.run()
}

function onKeydown(e: KeyboardEvent) {
  if (e.key === 'Escape') {
    e.preventDefault()
    emit('close')
  } else if (e.key === 'ArrowDown') {
    e.preventDefault()
    if (filtered.value.length > 0) {
      activeIndex.value = (activeIndex.value + 1) % filtered.value.length
    }
  } else if (e.key === 'ArrowUp') {
    e.preventDefault()
    if (filtered.value.length > 0) {
      activeIndex.value = (activeIndex.value - 1 + filtered.value.length) % filtered.value.length
    }
  } else if (e.key === 'Enter') {
    e.preventDefault()
    const picked = filtered.value[activeIndex.value]
    if (picked) execute(picked)
  }
}

onMounted(() => {
  nextTick(() => inputRef.value?.focus())
})
</script>

<template>
  <div
    class="fixed inset-0 z-50 flex items-start justify-center bg-black/45 px-4 pt-[12vh]"
    @click.self="emit('close')"
  >
    <div class="w-full max-w-xl overflow-hidden rounded-2xl border border-[#c3d3c6] bg-white shadow-2xl">
      <div class="flex items-center gap-2 border-b border-[#d4ded5] bg-[#f6f8f2] px-4 py-3">
        <span class="font-mono text-xs font-bold text-[#145a46]">⌘K</span>
        <input
          ref="inputRef"
          v-model="query"
          type="text"
          :placeholder="t('Type a command, switch mailbox, or search emails…', '输入命令、切换邮箱，或直接全文搜索邮件…')"
          class="min-w-0 flex-1 bg-transparent text-sm text-[#142e2a] placeholder-[#73857d] outline-none"
          @keydown="onKeydown"
        >
        <kbd class="rounded border border-[#c3d3c6] bg-white px-1.5 py-0.5 font-mono text-[10px] text-[#52635c]">Esc</kbd>
      </div>
      <div ref="listRef" class="max-h-[55vh] overflow-y-auto divide-y divide-[#eef3ee] py-1">
        <button
          v-for="(cmd, idx) in filtered"
          :key="cmd.id"
          :data-cmd-idx="idx"
          type="button"
          class="flex w-full items-center justify-between gap-3 px-4 py-2.5 text-left transition"
          :class="idx === activeIndex ? 'bg-[#e8f3ea]' : 'hover:bg-[#f6f8f2]'"
          @mouseenter="activeIndex = idx"
          @click="execute(cmd)"
        >
          <div class="min-w-0 flex-1">
            <div class="truncate text-xs font-semibold text-[#142e2a]">{{ cmd.title }}</div>
            <div v-if="cmd.subtitle" class="truncate text-[11px] text-[#52635c]">{{ cmd.subtitle }}</div>
          </div>
          <div class="flex shrink-0 items-center gap-2">
            <span class="rounded bg-[#edf2ee] px-1.5 py-0.5 text-[10px] text-[#52635c]">
              {{
                cmd.group === 'account'
                  ? t('Mailbox', '邮箱')
                  : cmd.group === 'search'
                    ? t('Search', '搜索')
                    : cmd.group === 'action'
                      ? t('Action', '操作')
                      : t('View', '视图')
              }}
            </span>
            <kbd
              v-if="cmd.shortcut"
              class="rounded border border-[#c3d3c6] bg-white px-1.5 py-0.5 font-mono text-[10px] text-[#52635c]"
            >
              {{ cmd.shortcut }}
            </kbd>
          </div>
        </button>
      </div>
      <div class="flex items-center justify-between border-t border-[#e6ede7] bg-[#f6f8f2] px-4 py-2 text-[11px] text-[#52635c]">
        <span>{{ t('↑/↓ navigate · Enter run · Esc close', '↑/↓ 选择 · Enter 执行 · Esc 关闭') }}</span>
        <span>{{ t('MailIsle Command Palette', 'MailIsle 命令面板') }}</span>
      </div>
    </div>
  </div>
</template>
