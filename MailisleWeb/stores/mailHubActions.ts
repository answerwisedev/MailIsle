import type { Ref } from 'vue'
import type { MailisleApiClient } from '~/composables/useMailisleApi'
import type {
  AccountInput,
  AccountView,
  ConversationView,
  FolderView,
  MailLabelInput,
  MailLabelView,
  MailRuleInput,
  MailRuleView,
  MailTemplateInput,
  MailTemplateView,
  MessageDetail,
  MessageSummary,
  RuleRunResult,
  ScheduledSendView,
  SendInput,
  SendResult,
  UnsubscribeResult
} from '~/types/mailisle'
import { generateUuid } from '~/utils/format'
import { tr } from '~/utils/i18n'

export interface MailHubActionsDeps {
  getApi: () => MailisleApiClient
  getToken: () => string | null
  scheduledSends: Ref<ScheduledSendView[]>
  conversations: Ref<ConversationView[]>
  foldersByAccount: Ref<Record<string, FolderView[]>>
  labels: Ref<MailLabelView[]>
  labelAssignments: Ref<Record<string, string[]>>
  rules: Ref<MailRuleView[]>
  templates: Ref<MailTemplateView[]>
  detailCache: Ref<Record<string, MessageDetail>>
  showToast: (text: string, kind?: 'info' | 'success' | 'error', undoToken?: string | null) => void
  refreshConversations: (patch?: ConversationView[]) => Promise<void>
  refreshAccounts: () => Promise<void>
  triggerBackgroundSync: (showNotification?: boolean) => Promise<void>
  loadMailList: () => Promise<void>
}

/**
 * Cohesive productivity, labels, rules, templates, scheduled sends, and mailbox
 * management actions extracted from `stores/mail.ts`.
 */
export function createMailHubActions(deps: MailHubActionsDeps) {
  const {
    getApi,
    getToken,
    scheduledSends,
    conversations,
    foldersByAccount,
    labels,
    labelAssignments,
    rules,
    templates,
    detailCache,
    showToast,
    refreshConversations,
    refreshAccounts,
    triggerBackgroundSync,
    loadMailList
  } = deps

  async function refreshScheduledSends() {
    scheduledSends.value = await getApi().listScheduledSends()
  }

  async function scheduleSendMail(input: SendInput, sendAt: number, files: File[] = []): Promise<ScheduledSendView> {
    const created = await getApi().scheduleSend(input, sendAt, files)
    await refreshScheduledSends().catch(() => {})
    showToast(tr(`Scheduled for ${new Date(sendAt).toLocaleString('en-US')}`, `已设定定时发送（${new Date(sendAt).toLocaleString('zh-CN')}）`), 'success')
    return created
  }

  async function cancelScheduledSend(id: string) {
    await getApi().cancelScheduledSend(id)
    scheduledSends.value = scheduledSends.value.filter(s => s.id !== id)
    showToast(tr('Scheduled send cancelled', '已取消定时发送'), 'info')
  }

  async function snoozeConversation(conversationId: string, until: number | null) {
    await getApi().snoozeConversation(conversationId, until)
    conversations.value = conversations.value.map(c =>
      c.id === conversationId ? { ...c, snoozedUntil: until } : c
    )
    showToast(until ? tr('Conversation snoozed', '已设为稍后处理') : tr('Snooze cleared', '已取消稍后处理'), 'success')
  }

  async function archiveConversation(conversationId: string, archived: boolean) {
    await getApi().archiveConversation(conversationId, archived)
    await refreshConversations()
    showToast(archived ? tr('Conversation archived (will reappear on new mail)', '会话已归档，收到新邮件后将自动恢复') : tr('Conversation restored', '已恢复会话'), 'success')
  }

  async function muteConversation(conversationId: string, muted: boolean) {
    await getApi().muteConversation(conversationId, muted)
    conversations.value = conversations.value.map(c =>
      c.id === conversationId ? { ...c, muted } : c
    )
    showToast(muted ? tr('Contact muted', '已静音该联系人') : tr('Contact unmuted', '已取消静音'), 'info')
  }

  async function createAccountFolder(accountId: string, name: string): Promise<FolderView> {
    const folder = await getApi().createFolder(accountId, name)
    const current = foldersByAccount.value[accountId] || []
    foldersByAccount.value = { ...foldersByAccount.value, [accountId]: [...current, folder] }
    showToast(tr(`Created folder "${folder.name}"`, `已新建文件夹「${folder.name}」`), 'success')
    return folder
  }

  async function deleteAccountFolder(accountId: string, path: string) {
    await getApi().deleteFolder(accountId, path)
    const current = foldersByAccount.value[accountId] || []
    foldersByAccount.value = {
      ...foldersByAccount.value,
      [accountId]: current.filter(f => f.path !== path)
    }
    showToast(tr('Folder deleted', '已删除文件夹'), 'info')
  }

  async function searchLocalMessages(params: {
    q: string
    accountId?: string | null
    hasAttachment?: boolean
    unreadOnly?: boolean
    limit?: number
  }): Promise<MessageSummary[]> {
    return await getApi().searchLocalMessages(params)
  }

  async function unsubscribeMessage(messageId: string): Promise<UnsubscribeResult> {
    const res = await getApi().unsubscribeMessage(messageId)
    showToast(res.message, res.performed ? 'success' : 'info')
    return res
  }

  async function sendCalendarRsvp(
    messageId: string,
    status: 'ACCEPTED' | 'TENTATIVE' | 'DECLINED',
    comment?: string
  ): Promise<SendResult> {
    const res = await getApi().sendCalendarRsvp(messageId, status, generateUuid(), comment)
    const label = status === 'ACCEPTED' ? tr('Accepted', '已接受') : status === 'TENTATIVE' ? tr('Tentative', '已回复待定') : tr('Declined', '已谢绝')
    showToast(tr(`${label} — calendar RSVP (.ics) sent to organizer`, `${label}，已向组织者发送标准日历回执 (.ics)`), 'success')
    return res
  }

  async function refreshLabels() {
    const session = getToken()
    const [list, map] = await Promise.all([
      getApi().listLabels(),
      getApi().getLabelAssignments()
    ])
    if (session !== getToken()) return
    labels.value = list
    labelAssignments.value = map
  }

  async function createLabel(input: MailLabelInput) {
    const created = await getApi().createLabel(input)
    labels.value = [...labels.value, created]
    showToast(tr(`Created label "${created.name}"`, `已创建标签「${created.name}」`), 'success')
    return created
  }

  async function deleteLabel(id: string) {
    await getApi().deleteLabel(id)
    labels.value = labels.value.filter(l => l.id !== id)
    const nextMap: Record<string, string[]> = {}
    for (const [k, ids] of Object.entries(labelAssignments.value)) {
      const filtered = ids.filter(x => x !== id)
      if (filtered.length > 0) nextMap[k] = filtered
    }
    labelAssignments.value = nextMap
    showToast(tr('Label deleted', '已删除标签'), 'info')
  }

  async function setMessageLabels(messageId: string, labelIds: string[]) {
    await getApi().setMessageLabels(messageId, labelIds)
    labelAssignments.value = { ...labelAssignments.value, [messageId]: [...labelIds] }
  }

  async function getMessagesForLabel(labelId: string): Promise<MessageSummary[]> {
    return await getApi().getMessagesForLabel(labelId)
  }

  async function getContactHistory(email: string, subject?: string, limit = 50) {
    return await getApi().getContactHistory(email, subject, limit)
  }

  async function openHistoryEntry(conversationId: string, id: string, summaryId: string): Promise<MessageDetail> {
    if (!summaryId.startsWith('local:')) {
      try {
        const d = await getApi().getMessageDetail(summaryId)
        detailCache.value[summaryId] = d
        return d
      } catch {
        // fall back to conversation cache detail (e.g. sent / local messages)
      }
    }
    const d = await getApi().getConversationDetail(conversationId, id, false)
    detailCache.value[id] = d
    return d
  }

  async function refreshRules() {
    rules.value = await getApi().listRules()
  }

  async function createRule(input: MailRuleInput) {
    const created = await getApi().createRule(input)
    rules.value = [...rules.value, created]
    showToast(tr(`Added rule "${created.name}"`, `已添加规则「${created.name}」`), 'success')
    return created
  }

  async function toggleRule(rule: MailRuleView) {
    const updated = await getApi().updateRule(rule.id, { ...rule, enabled: !rule.enabled })
    rules.value = rules.value.map(r => (r.id === rule.id ? updated : r))
  }

  async function deleteRule(id: string) {
    await getApi().deleteRule(id)
    rules.value = rules.value.filter(r => r.id !== id)
    showToast(tr('Rule deleted', '已删除规则'), 'info')
  }

  async function runRulesNow(): Promise<RuleRunResult> {
    const res = await getApi().runRules(false)
    await Promise.all([refreshLabels().catch(() => {}), refreshConversations().catch(() => {})])
    await loadMailList().catch(() => {})
    showToast(
      tr(
        `Matched ${res.matched}, applied ${res.applied} rule(s)${res.errors?.length ? ' — ' + res.errors[0] : ''}`,
        `匹配 ${res.matched} 封，执行 ${res.applied} 条规则${res.errors?.length ? '，' + res.errors[0] : ''}`
      ),
      res.errors?.length ? 'error' : 'success'
    )
    return res
  }

  async function refreshTemplates() {
    templates.value = await getApi().listTemplates()
  }

  async function createTemplate(input: MailTemplateInput) {
    const created = await getApi().createTemplate(input)
    templates.value = [created, ...templates.value]
    showToast(tr(`Saved template "${created.name}"`, `已保存模板「${created.name}」`), 'success')
    return created
  }

  async function deleteTemplate(id: string) {
    await getApi().deleteTemplate(id)
    templates.value = templates.value.filter(t => t.id !== id)
    showToast(tr('Template deleted', '已删除模板'), 'info')
  }

  async function saveAccount(input: AccountInput, existingId?: string): Promise<AccountView> {
    const saved = existingId
      ? await getApi().updateAccount(existingId, input)
      : await getApi().createAccount(input)
    await refreshAccounts()
    triggerBackgroundSync()
    return saved
  }

  async function removeAccount(id: string) {
    await getApi().deleteAccount(id)
    await refreshAccounts()
    await refreshConversations()
    showToast(tr('Mailbox removed', '已移除邮箱连接'), 'success')
  }

  async function verifyRoundTrip(account: AccountView): Promise<{ verified: boolean; message: string }> {
    const token = `MAILISLE-VERIFY-${generateUuid().slice(0, 8).toUpperCase()}`
    const requestId = generateUuid()
    const sendResult = await getApi().sendMail({
      requestId,
      accountId: account.id,
      from: account.email,
      to: [account.email],
      subject: tr(`MailIsle Round-Trip Verification ${token}`, `信屿真实收发验证 ${token}`),
      bodyText: tr(
        `This is a round-trip delivery verification email sent from MailIsle Web.\n\nToken: ${token}\nTime: ${new Date().toISOString()}`,
        `这是一封由信屿 MailIsle Web 发起的真实收发验证邮件。\n\n验证标识：${token}\n时间：${new Date().toISOString()}`
      )
    })
    if (sendResult.status !== 'SENT') {
      return { verified: false, message: tr(`SMTP did not confirm delivery (status: ${sendResult.status})`, `SMTP 未确认发送（状态：${sendResult.status}）`) }
    }
    for (let attempt = 0; attempt < 6; attempt += 1) {
      await new Promise(resolve => setTimeout(resolve, 3000))
      const inbox = await getApi().listMessages({ accountId: account.id, folder: 'INBOX', limit: 15 })
      const candidate = inbox.messages.find(m => m.subject.includes(token))
      if (candidate) {
        const detail = await getApi().getMessageDetail(candidate.id)
        if ((detail.bodyText || '').includes(token) || (detail.bodyHtml || '').includes(token)) {
          return { verified: true, message: tr(`Round-trip verified (token ${token} found in INBOX)`, `收发验证成功（已通过收件箱核验唯一标识 ${token}）`) }
        }
      }
    }
    return {
      verified: false,
      message: tr(
        `SMTP accepted the message, but token ${token} did not appear in INBOX within 18s (it may still be in transit or filtered).`,
        `SMTP 已接受发信，但 18 秒内尚未在 INBOX 检测到标识 ${token}（可能仍在投递或被归类）`
      )
    }
  }

  return {
    refreshScheduledSends,
    scheduleSendMail,
    cancelScheduledSend,
    snoozeConversation,
    archiveConversation,
    muteConversation,
    createAccountFolder,
    deleteAccountFolder,
    searchLocalMessages,
    unsubscribeMessage,
    sendCalendarRsvp,
    refreshLabels,
    createLabel,
    deleteLabel,
    setMessageLabels,
    getMessagesForLabel,
    getContactHistory,
    openHistoryEntry,
    refreshRules,
    createRule,
    toggleRule,
    deleteRule,
    runRulesNow,
    refreshTemplates,
    createTemplate,
    deleteTemplate,
    saveAccount,
    removeAccount,
    verifyRoundTrip
  }
}
