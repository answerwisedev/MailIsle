import type { MailAddress } from '../types/mailisle'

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
