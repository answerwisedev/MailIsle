import type { ChangesResponse, ConversationView, MessageSummary } from '../types/mailisle'

export function mergeConversationChanges(current: ConversationView[], event: ChangesResponse): ConversationView[] | undefined {
  if (event.reset || !event.updated || !event.removed) return undefined
  const conversations = new Map(current.map(item => [item.id, item]))
  for (const id of event.removed) conversations.delete(id)
  for (const item of event.updated) conversations.set(item.id, item)
  return Array.from(conversations.values()).sort((a, b) => b.lastAt - a.lastAt)
}

export function isInboxMessage(message: MessageSummary): boolean {
  const roles = Object.values(message.folderRoles || {})
  return !message.inTrash && !roles.includes('trash') && !roles.includes('junk') &&
    (roles.length ? roles.includes('inbox') : message.folder.toUpperCase() === 'INBOX')
}

export function syncInterval(live: boolean, fastPolling: boolean): number {
  return live || fastPolling ? 60_000 : 15_000
}

export function conversationUnreadForAccount(
  c: Pick<ConversationView, 'unreadCount' | 'unreadByAccount'>,
  accountId?: string | null
): number {
  if (!accountId || !c.unreadByAccount || !Object.keys(c.unreadByAccount).length) {
    return c.unreadCount || 0
  }
  return c.unreadByAccount[accountId] || 0
}

export function inboxCounts(conversations: ConversationView[], messages: MessageSummary[]) {
  const byAccount: Record<string, number> = {}
  let total = 0
  for (const c of conversations) {
    if (c.archived || !c.unreadCount) continue
    total += c.unreadCount
    const counts = c.unreadByAccount && Object.keys(c.unreadByAccount).length
      ? c.unreadByAccount : { [c.accountId]: c.unreadCount }
    for (const [id, n] of Object.entries(counts)) byAccount[id] = (byAccount[id] || 0) + n
  }
  if (!conversations.length) {
    for (const m of messages) {
      if (m.unread && isInboxMessage(m)) {
        total++
        byAccount[m.accountId] = (byAccount[m.accountId] || 0) + 1
      }
    }
  }
  return { total, byAccount }
}
