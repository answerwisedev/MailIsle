import type { MessageSummary } from '../types/mailisle'

export interface ParsedSearchQuery {
  folderRole: string | null
  fromTerms: string[]
  excludedFromTerms: string[]
  toTerms: string[]
  excludedToTerms: string[]
  subjectTerms: string[]
  excludedSubjectTerms: string[]
  filenameTerms: string[]
  excludedFilenameTerms: string[]
  labelTerms: string[]
  excludedLabelTerms: string[]
  requireUnread: boolean
  excludeUnread: boolean
  requireStarred: boolean
  excludeStarred: boolean
  requireAttachment: boolean
  excludeAttachment: boolean
  afterMs: number | null
  beforeMs: number | null
  terms: string[]
  excludedTerms: string[]
}

const FOLDER_ROLES = new Set(['inbox', 'sent', 'archive', 'trash', 'junk', 'anywhere'])
const RELATIVE_RE = /^(\d{1,5})([dwmy])$/
const FULL_DATE_RE = /^(\d{4})[-/](\d{1,2})[-/](\d{1,2})$/
const YEAR_MONTH_RE = /^(\d{4})[-/](\d{1,2})$/

export function tokenizeSearchQuery(input: string): string[] {
  const tokens: string[] = []
  let current = ''
  let inQuotes = false
  for (const ch of input.trim()) {
    if (ch === '"') {
      inQuotes = !inQuotes
      current += ch
    } else if (/\s/.test(ch) && !inQuotes) {
      if (current) {
        tokens.push(current)
        current = ''
      }
    } else {
      current += ch
    }
  }
  if (current) tokens.push(current)
  return tokens
}

function unquote(value: string): string {
  if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
    return value.slice(1, -1)
  }
  return value.replaceAll('"', '')
}

function parseDateStartMs(value: string): number | null {
  const full = FULL_DATE_RE.exec(value)
  if (full) {
    const y = Number(full[1])
    const m = Number(full[2])
    const d = Number(full[3])
    const ms = Date.UTC(y, m - 1, d)
    const dt = new Date(ms)
    if (dt.getUTCFullYear() === y && dt.getUTCMonth() === m - 1 && dt.getUTCDate() === d) return ms
    return null
  }
  const ym = YEAR_MONTH_RE.exec(value)
  if (ym) {
    const y = Number(ym[1])
    const m = Number(ym[2])
    if (m >= 1 && m <= 12) return Date.UTC(y, m - 1, 1)
  }
  return null
}

function parseRelativeDurationMs(value: string): number | null {
  const m = RELATIVE_RE.exec(value)
  if (!m) return null
  const amount = Math.min(36500, Math.max(1, Number(m[1])))
  const unit = m[2]
  const days = unit === 'd' ? amount : unit === 'w' ? amount * 7 : unit === 'm' ? amount * 30 : amount * 365
  return days * 86_400_000
}

export function parseMailSearchQuery(rawQuery: string, nowMs = Date.now()): ParsedSearchQuery {
  const parsed: ParsedSearchQuery = {
    folderRole: null,
    fromTerms: [],
    excludedFromTerms: [],
    toTerms: [],
    excludedToTerms: [],
    subjectTerms: [],
    excludedSubjectTerms: [],
    filenameTerms: [],
    excludedFilenameTerms: [],
    labelTerms: [],
    excludedLabelTerms: [],
    requireUnread: false,
    excludeUnread: false,
    requireStarred: false,
    excludeStarred: false,
    requireAttachment: false,
    excludeAttachment: false,
    afterMs: null,
    beforeMs: null,
    terms: [],
    excludedTerms: []
  }

  for (const rawToken of tokenizeSearchQuery(rawQuery)) {
    const negated = rawToken.startsWith('-') && rawToken.length > 1
    const body = negated ? rawToken.slice(1) : rawToken
    const colonIdx = body.indexOf(':')
    if (colonIdx > 0 && !body.startsWith('"')) {
      const key = body.slice(0, colonIdx).toLowerCase()
      const value = unquote(body.slice(colonIdx + 1)).trim().toLowerCase()
      if (value) {
        let handled = true
        if (key === 'from') (negated ? parsed.excludedFromTerms : parsed.fromTerms).push(value)
        else if (key === 'to') (negated ? parsed.excludedToTerms : parsed.toTerms).push(value)
        else if (key === 'subject') (negated ? parsed.excludedSubjectTerms : parsed.subjectTerms).push(value)
        else if (key === 'filename' || key === 'file') {
          if (negated) parsed.excludedFilenameTerms.push(value)
          else {
            parsed.filenameTerms.push(value)
            parsed.requireAttachment = true
          }
        } else if (key === 'label') (negated ? parsed.excludedLabelTerms : parsed.labelTerms).push(value)
        else if (key === 'has' && (value === 'attachment' || value === 'attachments')) {
          if (negated) parsed.excludeAttachment = true
          else parsed.requireAttachment = true
        } else if (key === 'is' && value === 'unread') {
          if (negated) parsed.excludeUnread = true
          else parsed.requireUnread = true
        } else if (key === 'is' && value === 'read') {
          if (negated) parsed.requireUnread = true
          else parsed.excludeUnread = true
        } else if (key === 'is' && value === 'starred') {
          if (negated) parsed.excludeStarred = true
          else parsed.requireStarred = true
        } else if (key === 'in' && !negated && FOLDER_ROLES.has(value)) {
          parsed.folderRole = value
        } else if (key === 'after') {
          const bound = parseDateStartMs(value)
          if (bound !== null) {
            if (!negated) parsed.afterMs = parsed.afterMs === null ? bound : Math.max(parsed.afterMs, bound)
            else parsed.beforeMs = parsed.beforeMs === null ? bound : Math.min(parsed.beforeMs, bound)
          } else handled = false
        } else if (key === 'before') {
          const bound = parseDateStartMs(value)
          if (bound !== null) {
            if (!negated) parsed.beforeMs = parsed.beforeMs === null ? bound : Math.min(parsed.beforeMs, bound)
            else parsed.afterMs = parsed.afterMs === null ? bound : Math.max(parsed.afterMs, bound)
          } else handled = false
        } else if (key === 'newer_than' && !negated) {
          const delta = parseRelativeDurationMs(value)
          if (delta !== null) {
            const bound = nowMs - delta
            parsed.afterMs = parsed.afterMs === null ? bound : Math.max(parsed.afterMs, bound)
          } else handled = false
        } else if (key === 'older_than' && !negated) {
          const delta = parseRelativeDurationMs(value)
          if (delta !== null) {
            const bound = nowMs - delta
            parsed.beforeMs = parsed.beforeMs === null ? bound : Math.min(parsed.beforeMs, bound)
          } else handled = false
        } else {
          handled = false
        }
        if (handled) continue
      }
    }
    const cleaned = unquote(body).trim().toLowerCase()
    if (cleaned) (negated ? parsed.excludedTerms : parsed.terms).push(cleaned)
  }
  return parsed
}

export function matchesLocalMailSearch(
  msg: MessageSummary,
  parsed: ParsedSearchQuery,
  labelNames: string[] = []
): boolean {
  if (parsed.requireUnread && !msg.unread) return false
  if (parsed.excludeUnread && msg.unread) return false
  if (parsed.requireStarred && !msg.starred) return false
  if (parsed.excludeStarred && msg.starred) return false
  const attachments = msg.attachmentNames || []
  if (parsed.requireAttachment && attachments.length === 0) return false
  if (parsed.excludeAttachment && attachments.length > 0) return false
  if (parsed.afterMs !== null && msg.receivedAt < parsed.afterMs) return false
  if (parsed.beforeMs !== null && msg.receivedAt >= parsed.beforeMs) return false

  const fromStr = `${msg.from?.name || ''} ${msg.from?.email || ''}`.toLowerCase()
  if (parsed.fromTerms.some(t => !fromStr.includes(t))) return false
  if (parsed.excludedFromTerms.some(t => fromStr.includes(t))) return false

  const toStr = [...(msg.to || []), ...(msg.cc || [])]
    .map(a => `${a.name || ''} ${a.email || ''}`)
    .join(' ')
    .toLowerCase()
  if (parsed.toTerms.some(t => !toStr.includes(t))) return false
  if (parsed.excludedToTerms.some(t => toStr.includes(t))) return false

  const subj = (msg.subject || '').toLowerCase()
  if (parsed.subjectTerms.some(t => !subj.includes(t))) return false
  if (parsed.excludedSubjectTerms.some(t => subj.includes(t))) return false

  const lowerAttach = attachments.map(a => a.toLowerCase())
  if (parsed.filenameTerms.some(t => !lowerAttach.some(a => a.includes(t)))) return false
  if (parsed.excludedFilenameTerms.some(t => lowerAttach.some(a => a.includes(t)))) return false

  const lowerLabels = labelNames.map(l => l.toLowerCase())
  if (parsed.labelTerms.some(t => !lowerLabels.some(l => l === t))) return false
  if (parsed.excludedLabelTerms.some(t => lowerLabels.some(l => l === t))) return false

  if (parsed.terms.length > 0 || parsed.excludedTerms.length > 0) {
    const haystack = [subj, (msg.snippet || '').toLowerCase(), fromStr, toStr, ...lowerAttach].join(' ')
    if (parsed.terms.some(t => !haystack.includes(t))) return false
    if (parsed.excludedTerms.some(t => haystack.includes(t))) return false
  }
  return true
}
