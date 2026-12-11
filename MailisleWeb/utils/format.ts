import type { MailAddress, MessageDetail } from '../types/mailisle'

export function formatMailTime(timestampMs: number, nowMs = Date.now()): string {
  if (!timestampMs || !Number.isFinite(timestampMs)) return ''
  const date = new Date(timestampMs)
  const now = new Date(nowMs)

  const sameDay =
    date.getFullYear() === now.getFullYear() &&
    date.getMonth() === now.getMonth() &&
    date.getDate() === now.getDate()

  const hh = String(date.getHours()).padStart(2, '0')
  const mm = String(date.getMinutes()).padStart(2, '0')
  if (sameDay) return `${hh}:${mm}`

  const sameYear = date.getFullYear() === now.getFullYear()
  const mo = date.getMonth() + 1
  const dd = date.getDate()
  if (sameYear) return `${mo}月${dd}日 ${hh}:${mm}`
  return `${date.getFullYear()}/${mo}/${dd}`
}

export function formatDayDivider(timestampMs: number, nowMs = Date.now()): string {
  if (!timestampMs || !Number.isFinite(timestampMs)) return ''
  const date = new Date(timestampMs)
  const now = new Date(nowMs)
  const dayStart = (d: Date) => new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime()
  const diffDays = Math.round((dayStart(now) - dayStart(date)) / 86_400_000)

  if (diffDays === 0) return '今天'
  if (diffDays === 1) return '昨天'
  if (date.getFullYear() === now.getFullYear()) {
    return `${date.getMonth() + 1}月${date.getDate()}日`
  }
  return `${date.getFullYear()}年${date.getMonth() + 1}月${date.getDate()}日`
}

export function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes < 0) return '0 B'
  if (bytes < 1024) return `${bytes} B`
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`
}

export function formatAddress(addr?: MailAddress | null): string {
  if (!addr) return ''
  const name = (addr.name || '').trim()
  const email = (addr.email || '').trim()
  if (name && email && name.toLowerCase() !== email.toLowerCase()) {
    return `${name} <${email}>`
  }
  return name || email
}

export function extractAvatarChar(name?: string, email?: string): string {
  const source = (name || email || '?').trim()
  return source ? source[0].toUpperCase() : '?'
}

export function parseEmailList(input: string): string[] {
  return input
    .split(/[,;，；\s]+/)
    .map(part => part.trim())
    .filter(Boolean)
}

export function normalizeReplySubject(subject: string): string {
  const trimmed = (subject || '').trim()
  if (!trimmed) return 'Re: (无主题)'
  if (/^(re|回复)\s*[:：]/i.test(trimmed)) return trimmed
  return `Re: ${trimmed}`
}

export function normalizeForwardSubject(subject: string): string {
  const trimmed = (subject || '').trim()
  if (!trimmed) return 'Fwd: (无主题)'
  if (/^(fwd?|fw|转发)\s*[:：]/i.test(trimmed)) return trimmed
  return `Fwd: ${trimmed}`
}

export function buildReplyAllRecipients(
  detail: MessageDetail,
  ownEmails: string[]
): { to: string[]; cc: string[] } {
  const ownSet = new Set(ownEmails.map(e => e.trim().toLowerCase()).filter(Boolean))
  const seen = new Set<string>()
  const to: string[] = []
  const cc: string[] = []

  const addUnique = (target: string[], raw?: string | null) => {
    const email = (raw || '').trim()
    const key = email.toLowerCase()
    if (!email || ownSet.has(key) || seen.has(key)) return
    seen.add(key)
    target.push(email)
  }

  const primarySender = detail.summary.replyTo?.[0]?.email || detail.summary.from?.email
  addUnique(to, primarySender)
  for (const addr of detail.to || []) addUnique(to, addr.email)
  for (const addr of detail.cc || []) addUnique(cc, addr.email)

  if (to.length === 0 && primarySender) {
    to.push(primarySender.trim())
  }
  return { to, cc }
}

export function buildQuotedReplyBody(detail: MessageDetail): string {
  const sender = formatAddress(detail.summary.from) || detail.summary.from?.email || ''
  const dateStr = detail.summary.receivedAt ? new Date(detail.summary.receivedAt).toLocaleString('zh-CN') : ''
  const original = (detail.bodyText || '').trim()
  if (!original) return ''
  const quoted = original
    .split(/\r?\n/)
    .map(line => `> ${line}`)
    .join('\n')
  return `\n\n在 ${dateStr}，${sender} 写道：\n${quoted}`
}

export function buildForwardBody(detail: MessageDetail): string {
  const sender = formatAddress(detail.summary.from)
  const dateStr = detail.summary.receivedAt ? new Date(detail.summary.receivedAt).toLocaleString('zh-CN') : ''
  const toLine = (detail.to || []).map(formatAddress).filter(Boolean).join(', ')
  const ccLine = (detail.cc || []).map(formatAddress).filter(Boolean).join(', ')
  const lines = [
    '',
    '',
    '---------- 转发邮件 ----------',
    `发件人：${sender}`,
    `日期：${dateStr}`,
    `主题：${detail.summary.subject || '(无主题)'}`,
    ...(toLine ? [`收件人：${toLine}`] : []),
    ...(ccLine ? [`抄送：${ccLine}`] : []),
    '',
    (detail.bodyText || '').trim()
  ]
  return lines.join('\n')
}

export function composeBodyWithSignature(prefix: string, signature?: string | null, suffix = ''): string {
  const sig = (signature || '').trim()
  const sigBlock = sig ? `\n\n-- \n${sig}` : ''
  return `${prefix}${sigBlock}${suffix}`
}

export function generateUuid(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return crypto.randomUUID()
  }
  // RFC 4122 v4 fallback
  return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, ch => {
    const r = (Math.random() * 16) | 0
    const v = ch === 'x' ? r : (r & 0x3) | 0x8
    return v.toString(16)
  })
}

export function isImageAttachment(contentType: string, name: string): boolean {
  if (/^image\//i.test(contentType || '')) return true
  return /\.(png|jpe?g|gif|webp|bmp|svg)$/i.test(name || '')
}

export function isPdfAttachment(contentType: string, name: string): boolean {
  if (/^application\/pdf$/i.test(contentType || '')) return true
  return /\.pdf$/i.test(name || '')
}
