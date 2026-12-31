export interface ApiResponse<T> {
  code: number
  data: T
  msg: string
}

export interface SystemStatus {
  initialized: boolean
  allowRegistration?: boolean
  demoEnabled?: boolean
  socialProviders?: string[]
  passwordRecovery?: boolean
}

export interface SocialAuthStartView {
  flowId: string
  provider: string
  authorizeUrl: string
  expiresAt: number
}

export interface SocialAuthPollView {
  flowId: string
  provider: string
  status: 'PENDING' | 'COMPLETED' | 'FAILED' | 'EXPIRED'
  error?: string | null
  auth?: AuthView | null
}

export interface OAuthProviderView {
  id: string
  name: string
  configured: boolean
}

export interface SystemCapabilities {
  mailProtocols: string[]
  mailServerMode: string
  selfHostedImapSmtp: boolean
  jmap: boolean
  accountSync: boolean
  draftSync: boolean
  mailServerProvisioning: boolean
  interactiveOAuth: boolean
  oauthProviders: OAuthProviderView[]
  conversationView: boolean
  conversationReadConfirmation: boolean
  archive?: boolean
  spam?: boolean
  moveFolder?: boolean
  signatures?: boolean
  contacts?: boolean
  smartTriage?: boolean
  batchActions?: boolean
  undoSend?: boolean
  htmlCompose?: boolean
  scheduledSend?: boolean
  snooze?: boolean
  mute?: boolean
  unsubscribe?: boolean
  calendarInvite?: boolean
  calendarRsvp?: boolean
  rawExport?: boolean
  labels?: boolean
  rules?: boolean
  templates?: boolean
  folderManagement?: boolean
  localSearch?: boolean
  translation?: boolean
  aiAssistant?: boolean
  pin?: boolean
  messageSnooze?: boolean
  pushNotifications: boolean
  maxAttachmentBytes: number
  maxSendAttachmentBytes: number
  maxSendAttachments: number
}

export interface Owner {
  id: string
  username: string
}

/** How the signed-in account proves its identity before a sensitive change. */
export interface AccountSecurity {
  /** False on servers released before password changes and recovery codes. */
  supported: boolean
  hasPassword: boolean
  hasRecoveryCode: boolean
  identityProviders: string[]
}

export interface AuthView {
  token: string
  expiresAt: number
  owner: Owner
}

export type MailProtocol = 'IMAP_SMTP' | 'JMAP'
export type TransportSecurity = 'TLS' | 'STARTTLS' | 'NONE'
export type MailAuthType = 'PASSWORD' | 'OAUTH2'

export interface Endpoint {
  host: string
  port: number
  security: TransportSecurity
}

export interface Identity {
  email: string
  name: string
  signature?: string
}

export interface AccountInput {
  name: string
  email: string
  providerId: string
  protocol: MailProtocol
  imap: Endpoint
  smtp: Endpoint
  username: string
  authType: MailAuthType
  secret?: string | null
  identities: Identity[]
  verifyConnection: boolean
  saveSentCopy: boolean
  jmapUrl?: string | null
  signature?: string
}

export interface AccountView {
  id: string
  name: string
  email: string
  providerId: string
  protocol: MailProtocol
  imap: Endpoint
  smtp: Endpoint
  username: string
  authType: MailAuthType
  identities: Identity[]
  hasSecret: boolean
  updatedAt: number
  saveSentCopy: boolean
  jmapUrl?: string | null
  signature?: string
}

export interface ProviderPreset {
  id: string
  name: string
  imap: Endpoint | null
  smtp: Endpoint | null
  hint: string
  protocol: MailProtocol
  jmapUrl?: string | null
}

export interface MailboxConfiguration {
  provider: ProviderPreset | null
  source: 'DOMAIN' | 'MX' | 'MANUAL' | string
}

export interface FolderView {
  path: string
  name: string
  inTrash: boolean
  role?: string | null
}

export interface MailAddress {
  name: string
  email: string
}

export interface MessageSummary {
  id: string
  accountId: string
  accountName: string
  accountEmail: string
  folder: string
  subject: string
  from: MailAddress
  receivedAt: number
  unread: boolean
  to: MailAddress[]
  cc: MailAddress[]
  messageId?: string | null
  inReplyTo?: string | null
  replyTo?: MailAddress[]
  bcc?: MailAddress[]
  outgoing?: boolean
  clientRequestId?: string | null
  starred?: boolean
  inTrash?: boolean
  folderRoles?: Record<string, string>
  attachmentNames?: string[] | null
  snippet?: string | null
}

export interface AttachmentView {
  part: string
  name: string
  contentType: string
  size: number
  contentId?: string | null
  inline?: boolean
  downloadMessageId?: string | null
}

export interface AttachmentPreviewResult {
  name: string
  contentType: string
  format: 'docx' | 'xlsx' | 'csv' | 'tsv' | 'markdown' | 'json' | 'ics' | 'pdf' | 'text' | string
  text: string
  truncated: boolean
  charCount: number
  size: number
  note?: string | null
}

export interface SavedSearchView {
  id: string
  name: string
  query: string
  icon: string
  createdAt: number
}

export interface UnsubscribeInfo {
  url?: string | null
  mailto?: string | null
  oneClick?: boolean
}

export interface CalendarInviteView {
  summary: string
  start?: string | null
  end?: string | null
  location?: string | null
  organizer?: string | null
  uid?: string | null
  method?: string | null
  description?: string | null
}

export interface MailAuthStatus {
  spf?: string | null
  dkim?: string | null
  dmarc?: string | null
}

export interface UnsubscribeResult {
  performed: boolean
  method: 'ONE_CLICK_POST' | 'URL' | 'MAILTO' | string
  target?: string | null
  message: string
}

export interface ScheduledSendView {
  id: string
  accountId: string
  from: string
  to: string[]
  cc: string[]
  bcc: string[]
  subject: string
  bodyPreview: string
  sendAt: number
  status: 'SCHEDULED' | 'SENDING' | 'SENT' | 'FAILED' | 'UNKNOWN' | 'CANCELLED' | string
  lastError?: string | null
  createdAt: number
  attachmentCount?: number
}

export interface MailLabelView {
  id: string
  name: string
  color: string
  createdAt: number
}

export interface MailLabelInput {
  name: string
  color: string
}

export interface StoragePolicy {
  retentionDays: number
  maxMiB: number
}

export interface StorageView {
  messages: number
  indexed: number
  bodyBytes: number
  reclaimableBytes: number
  policy: StoragePolicy
  removed: number
}

export interface MailRuleView {
  id: string
  name: string
  enabled: boolean
  matchFrom: string
  matchSubject: string
  matchBody: string
  matchHasAttachment: boolean
  actionMarkRead: boolean
  actionArchive: boolean
  actionSpam: boolean
  actionTrash: boolean
  actionMoveFolder?: string | null
  actionLabelId?: string | null
  createdAt: number
}

export interface MailRuleInput {
  name: string
  enabled?: boolean
  matchFrom?: string
  matchSubject?: string
  matchBody?: string
  matchHasAttachment?: boolean
  actionMarkRead?: boolean
  actionArchive?: boolean
  actionSpam?: boolean
  actionTrash?: boolean
  actionMoveFolder?: string | null
  actionLabelId?: string | null
}

export interface RuleRunResult {
  matched: number
  applied: number
  errors: string[]
}

export interface MailTemplateView {
  id: string
  name: string
  shortcut: string
  subject: string
  bodyText: string
  bodyHtml?: string | null
  updatedAt: number
}

export interface MailTemplateInput {
  name: string
  shortcut?: string
  subject?: string
  bodyText: string
  bodyHtml?: string | null
}

export interface MessageDetail {
  summary: MessageSummary
  to: MailAddress[]
  cc: MailAddress[]
  bodyText: string
  bodyHtml: string | null
  attachments: AttachmentView[]
  messageId?: string | null
  contentVersion: number
  unsubscribe?: UnsubscribeInfo | null
  calendarInvite?: CalendarInviteView | null
  authStatus?: MailAuthStatus | null
}

export interface ContactHistoryItem {
  id: string
  summary: MessageSummary
  outgoing: boolean
  sameSubject: boolean
}

export interface ContactHistoryResponse {
  email: string
  conversationId: string
  totalCount: number
  entries: ContactHistoryItem[]
  accountIds: string[]
}

export interface MailboxFailure {
  accountId: string
  accountName: string
  message: string
}

export interface InboxView {
  messages: MessageSummary[]
  failures: MailboxFailure[]
}

export interface CachedMail {
  id: string
  conversationId: string
  summary: MessageSummary
  outgoing: boolean
  participants: MailAddress[]
  blindCopy: boolean
  detail?: MessageDetail | null
}

export interface ConversationView {
  id: string
  accountId: string
  accountName: string
  accountEmail: string
  participants: MailAddress[]
  title: string
  lastSubject: string
  lastAt: number
  unreadCount: number
  unreadByAccount?: Record<string, number>
  messageCount: number
  blindCopy: boolean
  lastOutgoing: boolean
  accountIds: string[]
  legacyConversationIds?: Record<string, string[]>
  category?: 'PEOPLE' | 'NOTIFICATIONS' | string
  snoozedUntil?: number | null
  muted?: boolean
  archived?: boolean
}

export interface ContactSuggestion {
  email: string
  name: string
  lastAt: number
  messageCount: number
  category: 'PEOPLE' | 'NOTIFICATIONS' | string
}

export type BatchMailAction = 'MARK_READ' | 'MARK_UNREAD' | 'ARCHIVE' | 'SPAM' | 'TRASH' | 'MOVE' | 'PERMANENT_DELETE'

export interface BatchMailInput {
  ids: string[]
  action: BatchMailAction
  folder?: string | null
}

export interface BatchMailFailure {
  id: string
  message: string
}

export interface MoveReceipt {
  ok: boolean
  summary?: MessageSummary | null
  undoToken?: string | null
}

export interface BatchMailResult {
  undoToken?: string | null
  undoCount?: number
  succeeded: string[]
  failed: BatchMailFailure[]
}

export interface TimelineCursor {
  at: number
  id: string
}

export interface ConversationTimeline {
  entries: CachedMail[]
  next: TimelineCursor | null
  replyTo?: string | null
}

export interface ConversationSync {
  failures: MailboxFailure[]
  warnings: MailboxFailure[]
  syncing: boolean
  revision?: number | null
}

export interface ChangesResponse {
  updated?: ConversationView[]
  removed?: string[]
  reset?: boolean
  revision: number
  live: boolean
  fastPolling?: boolean
}

export interface MarkReadResult {
  marked: number
  remaining: number
  failures: MailboxFailure[]
}

export interface HistoryQuery {
  accountId: string
  keyword?: string
  attachmentName?: boolean
  contact?: string | null
  since?: number | null
  before?: number | null
  cursor?: Record<string, string>
}

export interface HistoryResult {
  messages: CachedMail[]
  cursor: Record<string, string>
  more: boolean
  warnings: string[]
}

export interface SendInput {
  requestId: string
  accountId: string
  from: string
  to: string[]
  cc?: string[]
  bcc?: string[]
  subject: string
  bodyText: string
  bodyHtml?: string | null
  inReplyTo?: string | null
  references?: string[]
  draftId?: string | null
}

export interface SendResult {
  requestId: string
  status: 'SENT' | 'PENDING' | 'FAILED' | 'UNKNOWN' | string
  messageId?: string | null
  sentCopySaved: boolean
}

export interface PendingSendRecord {
  requestId: string
  accountId: string
  from: string
  to: string[]
  subject: string
  bodyText: string
  createdAt: number
  conversationId?: string | null
  status: string
  lastError?: string
}

export interface OAuthStartInput {
  provider: string
  email: string
  name?: string
  accountId?: string | null
}

export interface OAuthStartView {
  id: string
  authorizationUrl: string
  expiresAt: number
}

export interface OAuthFlowView {
  id: string
  status: 'PENDING' | 'PROCESSING' | 'SUCCEEDED' | 'FAILED' | 'CANCELLED' | 'EXPIRED' | string
  accountId?: string | null
  message?: string | null
}

export interface DraftContent {
  accountId: string
  from?: string | null
  toText: string
  ccText: string
  bccText?: string
  subject: string
  bodyText: string
  bodyHtml?: string | null
  inReplyTo?: string | null
  contactEmail?: string | null
}

export interface DraftWrite {
  slot: string
  revision: string
  expectedRevision?: string | null
  content: DraftContent
  fileIds?: string[]
  reuseFiles?: boolean
}

export interface DraftFile {
  id: string
  name: string
  size: number
  sha256?: string | null
}

export interface DraftSummary {
  id: string
  slot: string
  revision: string
  accountId: string
  subject: string
  recipient: string
  contactEmail?: string | null
  preview: string
  updatedAt: number
  status?: string | null
}

export interface DraftView {
  summary: DraftSummary
  content: DraftContent
  files: DraftFile[]
  fileRevalidation?: boolean
}

export interface TranslateResult {
  translatedSubject: string
  translatedText: string
  translatedHtml?: string | null
  detectedSourceLang: string
  targetLang: string
  provider: string
  truncated?: boolean
}

export interface AiSummaryResult {
  summary: string
  keyPoints: string[]
  actionItems: string[]
  provider: string
  cached?: boolean
}

export interface AiReplyDraftResult {
  draftText: string
  provider: string
}

export interface MessageTriageState {
  pinnedIds: string[]
  snoozed: Record<string, number>
}

export interface AttachmentHubItem {
  messageId: string
  downloadMessageId: string
  accountId: string
  accountName: string
  subject: string
  from: MailAddress
  receivedAt: number
  part: string | null
  name: string
  contentType: string
  size: number
  category: 'image' | 'pdf' | 'document' | 'archive' | 'other' | string
  needsDetail?: boolean
}

export interface AttachmentHubPage {
  items: AttachmentHubItem[]
  total: number
  hasMore: boolean
  counts: Record<string, number>
}

export interface SubscriptionItem {
  senderEmail: string
  senderName: string
  domain: string
  messageCount: number
  unreadCount: number
  latestReceivedAt: number
  latestSubject: string
  sampleMessageId: string
  canUnsubscribe: boolean
  oneClickUnsubscribe: boolean
  unsubscribeUrl?: string | null
  accountIds: string[]
}

export interface SubscriptionHubPage {
  items: SubscriptionItem[]
  totalSenders: number
  totalMessages: number
}

export type ApiTokenScope = 'read' | 'triage' | 'draft' | 'send'

export interface ApiTokenView {
  id: string
  name: string
  tokenPrefix: string
  scopes: ApiTokenScope[]
  allowedAccountIds?: string[]
  createdAt: number
  lastUsedAt?: number | null
  expiresAt?: number | null
}

export interface ApiTokenCreatedView {
  token: ApiTokenView
  plainToken: string
}

export interface CreateApiTokenInput {
  name: string
  scopes: ApiTokenScope[]
  allowedAccountIds?: string[]
  expiresInDays?: number | null
}

export interface McpAuditLogView {
  id: string
  tokenId: string
  tokenName: string
  tokenPrefix: string
  toolName: string
  outcome: 'SUCCESS' | 'DENIED' | 'ERROR' | string
  summary: string
  durationMs: number
  createdAt: number
}

export interface McpOAuthGrantView {
  id: string
  clientId: string
  clientName: string
  tokenPrefix: string
  scopes: ApiTokenScope[]
  allowedAccountIds?: string[]
  createdAt: number
  lastUsedAt?: number | null
  expiresAt: number
}

export interface McpOAuthClientInfoView {
  clientId: string
  clientName: string
  redirectUri: string
  requestedScopes: ApiTokenScope[]
}
