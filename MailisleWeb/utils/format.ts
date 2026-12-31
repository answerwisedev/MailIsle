import { getLocale, tr } from './i18n.ts'
import type { MailAddress, MessageDetail, MessageSummary } from '../types/mailisle'

export function isArchivedMail(message: MessageSummary): boolean {
  const roles = Object.values(message.folderRoles || {})
  return roles.includes('archive') && !roles.includes('inbox')
}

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
  if (sameYear) {
    return getLocale() === 'zh'
      ? `${mo}月${dd}日 ${hh}:${mm}`
      : `${date.toLocaleString('en-US', { month: 'short' })} ${dd}, ${hh}:${mm}`
  }
  return `${date.getFullYear()}/${mo}/${dd}`
}

export function formatDayDivider(timestampMs: number, nowMs = Date.now()): string {
  if (!timestampMs || !Number.isFinite(timestampMs)) return ''
  const date = new Date(timestampMs)
  const now = new Date(nowMs)
  const dayStart = (d: Date) => new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime()
  const diffDays = Math.round((dayStart(now) - dayStart(date)) / 86_400_000)

  if (diffDays === 0) return tr('Today', '今天')
  if (diffDays === 1) return tr('Yesterday', '昨天')
  if (date.getFullYear() === now.getFullYear()) {
    return getLocale() === 'zh'
      ? `${date.getMonth() + 1}月${date.getDate()}日`
      : date.toLocaleDateString('en-US', { month: 'short', day: 'numeric' })
  }
  return getLocale() === 'zh'
    ? `${date.getFullYear()}年${date.getMonth() + 1}月${date.getDate()}日`
    : date.toLocaleDateString('en-US', { year: 'numeric', month: 'short', day: 'numeric' })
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
  if (!trimmed) return tr('Re: (No subject)', 'Re: (无主题)')
  if (/^(re|回复)\s*[:：]/i.test(trimmed)) return trimmed
  return `Re: ${trimmed}`
}

export function normalizeForwardSubject(subject: string): string {
  const trimmed = (subject || '').trim()
  if (!trimmed) return tr('Fwd: (No subject)', 'Fwd: (无主题)')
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
  const loc = getLocale() === 'zh' ? 'zh-CN' : 'en-US'
  const dateStr = detail.summary.receivedAt ? new Date(detail.summary.receivedAt).toLocaleString(loc) : ''
  const original = (detail.bodyText || '').trim()
  if (!original) return ''
  const quoted = original
    .split(/\r?\n/)
    .map(line => `> ${line}`)
    .join('\n')
  return getLocale() === 'zh'
    ? `\n\n在 ${dateStr}，${sender} 写道：\n${quoted}`
    : `\n\nOn ${dateStr}, ${sender} wrote:\n${quoted}`
}

export function buildForwardBody(detail: MessageDetail): string {
  const sender = formatAddress(detail.summary.from)
  const loc = getLocale() === 'zh' ? 'zh-CN' : 'en-US'
  const dateStr = detail.summary.receivedAt ? new Date(detail.summary.receivedAt).toLocaleString(loc) : ''
  const toLine = (detail.to || []).map(formatAddress).filter(Boolean).join(', ')
  const ccLine = (detail.cc || []).map(formatAddress).filter(Boolean).join(', ')
  const lines = [
    '',
    '',
    tr('---------- Forwarded message ----------', '---------- 转发邮件 ----------'),
    `${tr('From: ', '发件人：')}${sender}`,
    `${tr('Date: ', '日期：')}${dateStr}`,
    `${tr('Subject: ', '主题：')}${detail.summary.subject || tr('(No subject)', '(无主题)')}`,
    ...(toLine ? [`${tr('To: ', '收件人：')}${toLine}`] : []),
    ...(ccLine ? [`${tr('Cc: ', '抄送：')}${ccLine}`] : []),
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

export function extractVerificationCode(subject: string, bodyText?: string | null): string | null {
  const combined = `${subject || ''}\n${bodyText || ''}`
  const hasOtpContext =
    /(验证码|校验码|动态码|安全码|一次性密码|登录码|confirmation code|verification code|security code|passcode|one-time password|login code|\botp\b|\b2fa\b)/i.test(
      combined
    )
  if (!hasOtpContext) return null

  const targeted = combined.match(
    /(?:验证码|校验码|动态码|安全码|一次性密码|登录码|verification code|security code|confirmation code|passcode|login code|one-time password|\botp\b)[^0-9A-Za-z]{0,18}(\d{4,8})\b/i
  )
  if (targeted?.[1]) return targeted[1]

  const standalone = (subject || '').match(/\b(\d{4,8})\b/) || (bodyText || '').match(/(?:^|\s)(\d{6})(?:\s|$|[。.!！,，])/m)
  return standalone?.[1] || null
}

export function applyRecipientSuggestion(currentInput: string, email: string): string {
  const parts = currentInput.split(/[,，;；]/)
  const prefix = parts
    .slice(0, -1)
    .map(p => p.trim())
    .filter(Boolean)
  const lower = email.trim().toLowerCase()
  if (!prefix.some(p => p.toLowerCase() === lower)) {
    prefix.push(email.trim())
  }
  return `${prefix.join(', ')}, `
}

export function extractTrailingRecipientQuery(currentInput: string): string {
  const parts = currentInput.split(/[,，;；]/)
  return (parts[parts.length - 1] || '').trim()
}

/**
 * Splits a plain-text reply body into its fresh message portion and trailing quoted history
 * (e.g., `--- Original Message ---`, `—— 原始邮件 ——`, `On ... wrote:`, or leading `>` lines).
 */
export function splitQuotedText(body: string): { main: string; quoted: string } {
  if (!body) return { main: '', quoted: '' }
  const lines = body.split(/\r?\n/)
  const markerPatterns = [
    /^-{2,}\s*Original Message\s*-{2,}$/i,
    /^—{2,}\s*原始邮件\s*—{2,}$/,
    /^-{2,}\s*Forwarded message\s*-{2,}$/i,
    /^-{2,}\s*转发邮件\s*-{2,}$/,
    /^On .+wrote:\s*$/i,
    /^在 .+写道[：:]\s*$/
  ]
  for (let i = 1; i < lines.length; i++) {
    const trimmed = lines[i].trim()
    if (markerPatterns.some(re => re.test(trimmed))) {
      const main = lines.slice(0, i).join('\n').trimEnd()
      const quoted = lines.slice(i).join('\n').trim()
      if (main.length > 0 && quoted.length > 0) return { main, quoted }
    }
  }
  // Fall back to a contiguous trailing block of >= 2 lines starting with `>`
  let firstQuote = -1
  let quoteLines = 0
  for (let i = lines.length - 1; i >= 1; i--) {
    const trimmed = lines[i].trim()
    if (trimmed.startsWith('>')) {
      firstQuote = i
      quoteLines++
    } else if (trimmed === '' && quoteLines > 0) {
      continue
    } else {
      break
    }
  }
  if (firstQuote > 0 && quoteLines >= 2) {
    const main = lines.slice(0, firstQuote).join('\n').trimEnd()
    const quoted = lines.slice(firstQuote).join('\n').trim()
    if (main.length > 0 && quoted.length > 0) return { main, quoted }
  }
  return { main: body, quoted: '' }
}

const ATTACHMENT_INTENT_RE = /(?:附件|见附|附上|附带|附寄|\b(?:attached|attaching|attachment|attachments|enclosed|find\s+attached|see\s+attached|i(?:'ve|\s+have)\s+attached)\b)/i

/**
 * Detects whether newly authored subject/body text mentions an attachment when no files are attached.
 * Strips quoted reply blocks, trailing signatures, and `>` quote lines to avoid false positives.
 */
export function mentionsForgottenAttachment(
  subject: string,
  bodyText: string,
  hasAttachments: boolean
): boolean {
  if (hasAttachments) return false
  const mainBody = splitQuotedText(bodyText || '').main
  const withoutSig = mainBody.split(/\r?\n-- \r?\n/)[0] || ''
  const authoredLines = withoutSig
    .split(/\r?\n/)
    .filter(line => !line.trim().startsWith('>'))
    .join('\n')
  const combined = `${subject || ''}\n${authoredLines}`.trim()
  if (!combined) return false
  return ATTACHMENT_INTENT_RE.test(combined)
}

const CONSUMER_EMAIL_DOMAINS = new Set([
  'gmail.com', 'googlemail.com', 'outlook.com', 'hotmail.com', 'live.com', 'msn.com',
  'icloud.com', 'me.com', 'mac.com', 'qq.com', 'foxmail.com', '163.com', '126.com',
  'yeah.net', 'sina.com', 'sohu.com', 'aliyun.com', 'yahoo.com', 'yahoo.co.jp',
  'proton.me', 'protonmail.com', 'fastmail.com', 'zoho.com', 'gmx.com', 'aol.com'
])

function emailDomain(raw: string): string | null {
  const cleaned = (raw || '').trim().toLowerCase()
  const at = cleaned.lastIndexOf('@')
  if (at <= 0 || at >= cleaned.length - 1) return null
  const domain = cleaned.slice(at + 1).replace(/[>\s,;]+$/g, '')
  return domain.includes('.') ? domain : null
}

/**
 * When sending from a custom / organization domain, detects recipients whose domain
 * differs from the sender domain. Personal freemail domains return empty so normal
 * personal mail is never cluttered with warnings.
 */
export function detectExternalRecipients(
  fromEmail: string,
  recipients: string[]
): { count: number; domains: string[] } {
  const ownDomain = emailDomain(fromEmail)
  if (!ownDomain || CONSUMER_EMAIL_DOMAINS.has(ownDomain)) {
    return { count: 0, domains: [] }
  }
  const externalDomains = new Set<string>()
  let count = 0
  for (const addr of recipients) {
    const d = emailDomain(addr)
    if (!d || d === ownDomain) continue
    count++
    externalDomains.add(d)
  }
  return { count, domains: Array.from(externalDomains) }
}

const SLASH_TEMPLATE_RE = /(?:^|[\s\n])\/([^\s/]{0,30})$/

/**
 * Extracts a trailing `/keyword` slash-template query from the compose body,
 * or returns null when the user is not currently invoking a slash template.
 */
export function extractSlashTemplateQuery(bodyText: string): string | null {
  const match = SLASH_TEMPLATE_RE.exec(bodyText || '')
  return match ? match[1].toLowerCase() : null
}

export function localTimezoneLabel(date = new Date()): string {
  const offsetMin = -date.getTimezoneOffset()
  if (offsetMin === 0) return 'UTC'
  const sign = offsetMin > 0 ? '+' : '-'
  const absMin = Math.abs(offsetMin)
  const hours = Math.floor(absMin / 60)
  const mins = absMin % 60
  return mins === 0 ? `UTC${sign}${hours}` : `UTC${sign}${hours}:${String(mins).padStart(2, '0')}`
}

export function formatDateTimeWithTz(timestampMs: number, nowMs = Date.now()): string {
  if (!timestampMs || !Number.isFinite(timestampMs)) return ''
  const date = new Date(timestampMs)
  const now = new Date(nowMs)
  const hh = String(date.getHours()).padStart(2, '0')
  const mm = String(date.getMinutes()).padStart(2, '0')
  const tz = localTimezoneLabel(date)
  const dayStart = (d: Date) => new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime()
  const diffDays = Math.round((dayStart(date) - dayStart(now)) / 86_400_000)
  if (diffDays === 0) {
    return `${tr('Today', '今天')} ${hh}:${mm} (${tz})`
  }
  if (diffDays === 1) {
    return `${tr('Tomorrow', '明天')} ${hh}:${mm} (${tz})`
  }
  const mo = String(date.getMonth() + 1).padStart(2, '0')
  const dd = String(date.getDate()).padStart(2, '0')
  return `${mo}/${dd} ${hh}:${mm} (${tz})`
}

export function toDatetimeLocalValue(timestampMs: number): string {
  const d = new Date(timestampMs)
  const yyyy = d.getFullYear()
  const mo = String(d.getMonth() + 1).padStart(2, '0')
  const dd = String(d.getDate()).padStart(2, '0')
  const hh = String(d.getHours()).padStart(2, '0')
  const mm = String(d.getMinutes()).padStart(2, '0')
  return `${yyyy}-${mo}-${dd}T${hh}:${mm}`
}
