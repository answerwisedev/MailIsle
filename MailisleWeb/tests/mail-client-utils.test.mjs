import assert from 'node:assert/strict'
import { createServer } from 'node:http'
import { test } from 'node:test'
import { setLocale } from '../utils/i18n.ts'
import { createMailisleApiClient, MailisleApiError } from '../composables/useMailisleApi.ts'
import {
  applyRecipientSuggestion,
  buildForwardBody,
  buildReplyAllRecipients,
  composeBodyWithSignature,
  detectExternalRecipients,
  extractSlashTemplateQuery,
  extractTrailingRecipientQuery,
  extractVerificationCode,
  formatBytes,
  formatDateTimeWithTz,
  isArchivedMail,
  isImageAttachment,
  isPdfAttachment,
  localTimezoneLabel,
  mentionsForgottenAttachment,
  normalizeForwardSubject,
  normalizeReplySubject,
  parseEmailList,
  splitQuotedText,
  toDatetimeLocalValue
} from '../utils/format.ts'
import { sanitizeMailHtml } from '../utils/mailHtml.ts'
import { matchesLocalMailSearch, parseMailSearchQuery } from '../utils/searchQuery.ts'

test('sanitizeMailHtml strips scripts/events, blocks external trackers by default, and resolves cid images', () => {
  const dirty = `
    <div>
      <script>alert('xss')</script>
      <iframe src="https://evil.test"></iframe>
      <p onclick="steal()" style="background: url(https://evil.test/track.gif); color: #142e2a">Hello</p>
      <a href="javascript:alert(1)">Bad link</a>
      <a href="https://mailisle.com">Good link</a>
      <img src="https://tracker.example/open.png" alt="tracker">
      <img src="cid:logo@mailisle" alt="logo">
    </div>
  `
  const blocked = sanitizeMailHtml(dirty, {
    allowExternalImages: false,
    cidMap: { '<logo@mailisle>': 'blob:https://mailisle.com/1234' }
  })

  assert.equal(blocked.blockedExternalImages, 1)
  assert.doesNotMatch(blocked.html, /<script/i)
  assert.doesNotMatch(blocked.html, /<iframe/i)
  assert.doesNotMatch(blocked.html, /onclick=/i)
  assert.doesNotMatch(blocked.html, /javascript:/i)
  assert.doesNotMatch(blocked.html, /tracker\.example/)
  assert.doesNotMatch(blocked.html, /evil\.test\/track\.gif/)
  assert.match(blocked.html, /src="blob:https:\/\/mailisle\.com\/1234"/)
  assert.match(blocked.html, /href="https:\/\/mailisle\.com"[^>]*target="_blank"[^>]*rel="noopener noreferrer"/)

  const allowed = sanitizeMailHtml(dirty, { allowExternalImages: true })
  assert.equal(allowed.blockedExternalImages, 0)
  assert.match(allowed.html, /src="https:\/\/tracker\.example\/open\.png"[^>]*referrerpolicy="no-referrer"/)
})

test('format utilities parse addresses, normalize reply subjects, and detect attachment types', () => {
  assert.deepEqual(parseEmailList('a@test.com, b@test.com；c@test.com\nd@test.com'), [
    'a@test.com',
    'b@test.com',
    'c@test.com',
    'd@test.com'
  ])
  assert.equal(normalizeReplySubject('周四安排'), 'Re: 周四安排')
  assert.equal(normalizeReplySubject('Re: 周四安排'), 'Re: 周四安排')
  assert.equal(normalizeReplySubject('回复：周四安排'), '回复：周四安排')
  assert.equal(normalizeForwardSubject('周四安排'), 'Fwd: 周四安排')
  assert.equal(normalizeForwardSubject('Fwd: 周四安排'), 'Fwd: 周四安排')
  assert.equal(normalizeForwardSubject('转发：周四安排'), '转发：周四安排')

  const sampleDetail = {
    summary: {
      id: 'm1',
      accountId: 'a1',
      accountName: 'Work',
      accountEmail: 'me@example.com',
      folder: 'INBOX',
      subject: 'Q4 Plan',
      from: { name: 'Alice', email: 'alice@example.com' },
      receivedAt: 1733875200000,
      unread: false,
      to: [{ name: 'Me', email: 'me@example.com' }, { name: 'Bob', email: 'bob@example.com' }],
      cc: [{ name: 'Carol', email: 'carol@example.com' }, { name: 'Bob', email: 'bob@example.com' }]
    },
    to: [{ name: 'Me', email: 'me@example.com' }, { name: 'Bob', email: 'bob@example.com' }],
    cc: [{ name: 'Carol', email: 'carol@example.com' }, { name: 'Bob', email: 'bob@example.com' }],
    bodyText: 'Let us review the Q4 plan.',
    bodyHtml: null,
    attachments: [],
    contentVersion: 2
  }
  const replyAll = buildReplyAllRecipients(sampleDetail, ['me@example.com'])
  assert.deepEqual(replyAll.to, ['alice@example.com', 'bob@example.com'])
  assert.deepEqual(replyAll.cc, ['carol@example.com'])

  const fwdBody = buildForwardBody(sampleDetail)
  assert.match(fwdBody, /---------- Forwarded message ----------/)
  assert.match(fwdBody, /Q4 Plan/)
  assert.match(fwdBody, /Let us review the Q4 plan\./)
  setLocale('zh')
  assert.match(buildForwardBody(sampleDetail), /---------- 转发邮件 ----------/)
  setLocale('en')

  const splitMarker = splitQuotedText('Sounds good!\n\n--- Original Message ---\n> Let us meet at 3pm.')
  assert.equal(splitMarker.main, 'Sounds good!')
  assert.match(splitMarker.quoted, /Original Message/)

  const splitAngle = splitQuotedText('Got it, thanks.\n\n> Line 1\n> Line 2')
  assert.equal(splitAngle.main, 'Got it, thanks.')
  assert.equal(splitAngle.quoted, '> Line 1\n> Line 2')

  const noQuote = splitQuotedText('Just a normal message without quotes.')
  assert.equal(noQuote.main, 'Just a normal message without quotes.')
  assert.equal(noQuote.quoted, '')

  assert.equal(composeBodyWithSignature('Hi', 'Best,\nAnswer'), 'Hi\n\n-- \nBest,\nAnswer')
  assert.equal(composeBodyWithSignature('Hi', ''), 'Hi')
  assert.equal(formatBytes(1536), '1.5 KB')
  assert.equal(isImageAttachment('image/png', 'pic.png'), true)
  assert.equal(isPdfAttachment('application/pdf', 'doc.pdf'), true)

  assert.equal(extractVerificationCode('您的登录验证码', '本次安全验证码：482910，5分钟有效'), '482910')
  assert.equal(extractVerificationCode('Your verification code is 739104', ''), '739104')
  assert.equal(extractVerificationCode('2026 年 Q4 汇报', '预算 100000 元，请查收'), null)

  assert.equal(extractTrailingRecipientQuery('alice@a.com, bo'), 'bo')
  assert.equal(applyRecipientSuggestion('alice@a.com, bo', 'bob@b.com'), 'alice@a.com, bob@b.com, ')
  assert.equal(applyRecipientSuggestion('alice@a.com, al', 'alice@a.com'), 'alice@a.com, ')
})

test('createMailisleApiClient sends Bearer token, handles 401, and enforces attachment limits', async () => {
  let unauthorizedCalled = 0
  let lastAuthHeader = ''
  let lastMultipartBody = ''

  const server = createServer((req, res) => {
    lastAuthHeader = req.headers.authorization || ''
    if (req.url === '/api/v1/auth/me') {
      if (lastAuthHeader !== 'Bearer valid-token') {
        res.writeHead(401, { 'Content-Type': 'application/json' })
        res.end(JSON.stringify({ code: 401, data: null, msg: '未登录' }))
        return
      }
      res.writeHead(200, { 'Content-Type': 'application/json' })
      res.end(JSON.stringify({ code: 0, data: { id: 'owner-1', username: 'alice' }, msg: '' }))
      return
    }
    if (req.url?.startsWith('/api/v1/drafts/') && req.method === 'PUT') {
      const chunks = []
      req.on('data', c => chunks.push(c))
      req.on('end', () => {
        lastMultipartBody = Buffer.concat(chunks).toString('utf8')
        res.writeHead(200, { 'Content-Type': 'application/json' })
        res.end(JSON.stringify({
          code: 0,
          data: {
            summary: { id: 'd1', slot: 'draft', revision: 'r1', accountId: 'a1', subject: 'Hi', recipient: '', preview: '', updatedAt: 1 },
            content: { accountId: 'a1', toText: '', ccText: '', subject: 'Hi', bodyText: 'Body' },
            files: []
          },
          msg: ''
        }))
      })
      return
    }
    res.writeHead(404)
    res.end()
  })

  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve))
  const address = server.address()
  const baseUrl = `http://127.0.0.1:${address.port}`

  try {
    let token = 'valid-token'
    const api = createMailisleApiClient({
      getBaseUrl: () => baseUrl,
      getToken: () => token,
      onUnauthorized: () => {
        unauthorizedCalled += 1
      }
    })

    const owner = await api.me()
    assert.equal(owner.username, 'alice')
    assert.equal(lastAuthHeader, 'Bearer valid-token')

    // Verify multipart draft uses "message" and "attachments" field names matching Drafts.kt
    const file = new File(['hello-bytes'], 'note.txt', { type: 'text/plain' })
    await api.saveDraft(
      '00000000-0000-4000-8000-000000000001',
      {
        slot: 'draft',
        revision: '00000000-0000-4000-8000-000000000002',
        content: { accountId: 'a1', toText: '', ccText: '', subject: 'Hi', bodyText: 'Body' },
        fileIds: ['f1']
      },
      [file]
    )
    assert.match(lastMultipartBody, /name="message"/)
    assert.match(lastMultipartBody, /name="attachments"/)

    // Verify attachment count guard (max 8)
    const tooMany = Array.from({ length: 9 }, (_, i) => new File(['x'], `f${i}.txt`))
    await assert.rejects(
      () =>
        api.sendMail(
          { requestId: 'r1', accountId: 'a1', from: 'a@b.c', to: ['x@y.z'], subject: 'S', bodyText: 'B' },
          tooMany
        ),
      err => err instanceof MailisleApiError && err.status === 413
    )

    // Verify 401 triggers onUnauthorized
    token = 'expired-token'
    await assert.rejects(() => api.me(), err => err instanceof MailisleApiError && err.status === 401)

    // Verify raw browser network fetch errors map to friendly localized guidance
    const unreachableApi = createMailisleApiClient({
      getBaseUrl: () => 'http://127.0.0.1:1',
      getToken: () => null
    })
    setLocale('en')
    await assert.rejects(
      () => unreachableApi.getStatus(),
      err => err instanceof MailisleApiError && err.status === 0 && /Unable to reach the MailIsle server/i.test(err.message)
    )
    setLocale('zh')
    await assert.rejects(
      () => unreachableApi.getStatus(),
      err => err instanceof MailisleApiError && err.status === 0 && /暂时无法连接到 MailIsle 服务器/.test(err.message)
    )
    setLocale('en')
    assert.equal(unauthorizedCalled, 1)
  } finally {
    await new Promise(resolve => server.close(resolve))
  }
})

test('archive status follows mailbox roles and respects an inbox membership', () => {
  assert.equal(isArchivedMail({ folderRoles: { a: 'archive', b: 'custom' } }), true)
  assert.equal(isArchivedMail({ folderRoles: { a: 'archive', b: 'inbox' } }), false)
  assert.equal(isArchivedMail({}), false)
})

test('conversation archive and restore never call the mailbox move endpoint', async () => {
  const requests = []
  const server = createServer(async (req, res) => {
    let payload = ''
    for await (const chunk of req) payload += chunk
    requests.push([req.method, req.url, JSON.parse(payload)])
    res.setHeader('Content-Type', 'application/json')
    res.end(JSON.stringify({ code: 0, data: true }))
  })
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve))
  try {
    const api = createMailisleApiClient({
      getBaseUrl: () => 'http://127.0.0.1:' + server.address().port,
      getToken: () => 'local-fixture',
      onUnauthorized: () => assert.fail('unexpected logout')
    })
    for (const archived of [true, false]) {
      assert.equal(await api.archiveConversation('contact/1', archived), true)
    }
    assert.deepEqual(requests, [
      ['PATCH', '/api/v1/conversations/contact%2F1/archive', { archived: true }],
      ['PATCH', '/api/v1/conversations/contact%2F1/archive', { archived: false }]
    ])
  } finally {
    server.close()
  }
})

test('archiving a chat message returns its replacement mailbox locator', async () => {
  const summary = { id: 'new-location', folderRoles: { Archive: 'archive' } }
  let request
  const server = createServer((req, res) => {
    request = [req.method, req.url]
    res.setHeader('Content-Type', 'application/json')
    res.end(JSON.stringify({ code: 0, data: summary }))
  })
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve))
  try {
    const api = createMailisleApiClient({
      getBaseUrl: () => 'http://127.0.0.1:' + server.address().port,
      getToken: () => 'local-fixture',
      onUnauthorized: () => assert.fail('unexpected logout')
    })
    assert.deepEqual(await api.archiveConversationMessage('contact', 'stable'), summary)
    assert.deepEqual(request, ['POST', '/api/v1/conversations/contact/messages/stable/archive?includeSummary=true&receipt=true'])
  } finally {
    server.close()
  }
})

test('conversation deltas merge changed contacts and discard removed contacts or reset on gaps', async () => {
  const { mergeConversationChanges } = await import('../utils/changes.ts')
  const old = [{ id: 'a', lastAt: 1 }, { id: 'b', lastAt: 2 }, { id: 'c', lastAt: 3 }]
  const event = { updated: [{ id: 'a', lastAt: 4, archived: true }], removed: ['b'] }
  const merged = mergeConversationChanges(old, event)
  assert.deepEqual(merged, [event.updated[0], old[2]])
  assert.deepEqual(mergeConversationChanges(merged, event), merged)
  assert.equal(mergeConversationChanges(old, { ...event, reset: true }), undefined)
  assert.equal(mergeConversationChanges(old, { revision: 1 }), undefined)
})

test('move receipt, server undo and incremental long poll use independent requests', async () => {
  const requests = []
  const server = createServer((req, res) => {
    requests.push([req.method, req.url])
    const data = req.url.includes('undo/') ? { succeeded: ['id'], failed: [] }
      : req.url.includes('/changes') ? { revision: 4, removed: ['one'], updated: [] }
        : { ok: true, undoToken: 'receipt' }
    res.setHeader('Content-Type', 'application/json')
    res.end(JSON.stringify({ code: 0, data }))
  })
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve))
  try {
    const api = createMailisleApiClient({
      getBaseUrl: () => 'http://127.0.0.1:' + server.address().port,
      getToken: () => 'fixture', onUnauthorized: () => assert.fail('unexpected logout')
    })
    const move = await api.trashMessage('id')
    assert.deepEqual((await api.undoMove(move.undoToken)).succeeded, ['id'])
    assert.deepEqual((await api.pollChanges(3)).removed, ['one'])
    assert.deepEqual(requests, [
      ['POST', '/api/v1/messages/id/trash?receipt=true'],
      ['POST', '/api/v1/messages/undo/receipt'],
      ['GET', '/api/v1/conversations/changes?after=3&delta=true']
    ])
  } finally { server.close() }
})

test('trash confirmation is scoped to the preview and storage cleanup is separate from deletion', async () => {
  const calls = []
  const server = createServer(async (req, res) => {
    let raw = ''
    for await (const part of req) raw += part
    const body = raw ? JSON.parse(raw) : undefined
    calls.push([req.method, req.url, body])
    const data = req.url.endsWith('/preview') ? { confirmation: 'snapshot', count: 3, protectedCount: 1 }
      : req.url.endsWith('/empty') ? { deleted: 3, failed: 0, protectedCount: 1 } : {}
    res.setHeader('Content-Type', 'application/json')
    res.end(JSON.stringify({ code: 0, data }))
  })
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve))
  try {
    const api = createMailisleApiClient({
      getBaseUrl: () => 'http://127.0.0.1:' + server.address().port,
      getToken: () => 'fixture', onUnauthorized: () => assert.fail('unexpected logout')
    })
    const preview = await api.trashPreview('a/b')
    assert.equal(calls.length, 1)
    assert.equal(preview.protectedCount, 1)
    assert.equal((await api.emptyTrash('a/b', preview.confirmation)).deleted, 3)
    const batch = { action: 'PERMANENT_DELETE', ids: ['one', 'two'] }
    await api.batchMailAction(batch)
    const policy = { retentionDays: 30, maxMiB: 512 }
    await api.cacheUsage()
    await api.saveCachePolicy(policy)
    await api.clearServerBodies()
    const rule = { name: 'filter', matchBody: 'offer', actionMarkRead: true, actionTrash: true }
    await api.createRule(rule)
    await api.searchLocalMessages({ q: 'in:archive project' })
    assert.deepEqual(calls, [
      ['GET', '/api/v1/accounts/a%2Fb/trash/preview', undefined],
      ['POST', '/api/v1/accounts/a%2Fb/trash/empty', { confirmation: 'snapshot' }],
      ['POST', '/api/v1/messages/batch', batch],
      ['GET', '/api/v1/storage/cache', undefined],
      ['PUT', '/api/v1/storage/cache', policy],
      ['POST', '/api/v1/storage/cache/clear', { confirm: true }],
      ['POST', '/api/v1/rules', rule],
      ['GET', '/api/v1/messages/search?q=in%3Aarchive+project&limit=50', undefined]
    ])
  } finally { server.close() }
})

test('inbox badges use JMAP membership and polling falls back when monitoring stops', async () => {
  const { isInboxMessage, syncInterval } = await import('../utils/changes.ts')
  assert.equal(isInboxMessage({ folder: 'INBOX' }), true)
  assert.equal(isInboxMessage({ folder: 'mb-work', folderRoles: { a: 'inbox', b: 'custom' } }), true)
  assert.equal(isInboxMessage({ folder: 'INBOX', folderRoles: { b: 'archive' } }), false)
  assert.equal(isInboxMessage({ folder: 'mb-a', folderRoles: { a: 'inbox', b: 'junk' } }), false)
  assert.equal(isInboxMessage({ folder: 'INBOX', inTrash: true }), false)
  assert.equal(syncInterval(true, false), 60000)
  assert.equal(syncInterval(false, false), 15000)
})

test('per-account badges distribute a shared contact once and exclude archived conversations', async () => {
  const { conversationUnreadForAccount, inboxCounts } = await import('../utils/changes.ts')
  const split = { accountId: 'a', unreadCount: 3, unreadByAccount: { a: 1, b: 2 } }
  const old = { accountId: 'a', unreadCount: 1 }
  assert.deepEqual(inboxCounts([split, old, { ...split, archived: true }], []),
    { total: 4, byAccount: { a: 2, b: 2 } })
  assert.equal(inboxCounts([{ ...split, archived: true }], [{ unread: true, folder: 'INBOX' }]).total, 0)
  assert.equal(conversationUnreadForAccount(split, null), 3)
  assert.equal(conversationUnreadForAccount(split, 'a'), 1)
  assert.equal(conversationUnreadForAccount(split, 'b'), 2)
  assert.equal(conversationUnreadForAccount(split, 'c'), 0)
  assert.equal(conversationUnreadForAccount(old, 'a'), 1)
})

test('account security calls match the server contract and keep the session after a wrong password', async () => {
  const seen = []
  const replies = {
    '/api/v1/auth/social/start': [200, { flowId: 'f', provider: 'google', authorizeUrl: 'https://accounts.example.test/a', expiresAt: 1 }],
    '/api/v1/auth/reauth/social': [200, { flowId: 'r', provider: 'google', authorizeUrl: 'https://accounts.example.test/r', expiresAt: 1 }],
    '/api/v1/auth/me': [200, { id: 'o', username: 'alice', hasPassword: false, hasRecoveryCode: true, identityProviders: ['google'] }],
    '/api/v1/auth/recover': [200, { token: 't', expiresAt: 1, owner: { id: 'o', username: 'alice' } }],
    '/api/v1/auth/account/delete': [403, null]
  }
  const server = createServer(async (req, res) => {
    let raw = ''
    for await (const chunk of req) raw += chunk
    seen.push([req.url, req.headers.authorization, raw ? JSON.parse(raw) : null])
    const [status, data] = replies[req.url]
    res.writeHead(status, { 'Content-Type': 'application/json' })
    res.end(JSON.stringify({ code: status === 200 ? 0 : status, data, msg: '' }))
  })
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve))
  let signedOut = false
  const api = createMailisleApiClient({
    getBaseUrl: () => `http://127.0.0.1:${server.address().port}`,
    getToken: () => 'session',
    onUnauthorized: () => { signedOut = true }
  })
  try {
    assert.equal((await api.startSocialAuth('google')).authorizeUrl, 'https://accounts.example.test/a')
    assert.equal((await api.startReauthentication('google')).authorizeUrl, 'https://accounts.example.test/r')
    assert.deepEqual(await api.accountSecurity(), {
      supported: true, hasPassword: false, hasRecoveryCode: true, identityProviders: ['google']
    })
    replies['/api/v1/auth/me'] = [200, { id: 'o', username: 'alice' }]
    assert.deepEqual(await api.accountSecurity(), {
      supported: false, hasPassword: true, hasRecoveryCode: false, identityProviders: []
    })
    await api.recoverAccount('alice', 'CODE', 'new-password')
    await assert.rejects(api.deleteOwnerAccount('wrong'), err => err instanceof MailisleApiError && err.status === 403)
    assert.equal(signedOut, false)
    // Public calls carry no session; re-authentication must be bound to one.
    const authorization = Object.fromEntries(seen.map(([url, header]) => [url, header]))
    assert.equal(authorization['/api/v1/auth/recover'], undefined)
    assert.equal(authorization['/api/v1/auth/reauth/social'], 'Bearer session')
    assert.deepEqual(seen.find(([url]) => url.endsWith('/recover'))[2], {
      username: 'alice', recoveryCode: 'CODE', newPassword: 'new-password'
    })
  } finally {
    server.close()
  }
})

test('parseMailSearchQuery & matchesLocalMailSearch handle quotes, negation, dates, filename, and labels', () => {
  const now = Date.UTC(2026, 5, 15, 12, 0, 0) // 2026-06-15
  const recentMsg = {
    id: 'm1',
    accountId: 'a1',
    accountName: 'Work',
    accountEmail: 'me@work.com',
    folder: 'INBOX',
    subject: 'Q2 Quarterly Invoice Ready',
    from: { name: 'Stripe Billing', email: 'billing@stripe.com' },
    to: [{ name: 'Me', email: 'me@work.com' }],
    cc: [],
    receivedAt: Date.UTC(2026, 5, 12), // 3 days before now
    unread: true,
    starred: true,
    inTrash: false,
    attachmentNames: ['invoice-2026-q2.pdf'],
    snippet: 'Your quarterly invoice is attached.'
  }
  const oldSpamMsg = {
    ...recentMsg,
    id: 'm2',
    subject: 'Weekly Promo Newsletter',
    from: { name: 'No Reply', email: 'noreply@promo.test' },
    receivedAt: Date.UTC(2026, 2, 1), // March 1
    unread: false,
    starred: false,
    attachmentNames: ['brochure.png'],
    snippet: 'Buy now!'
  }

  const q1 = parseMailSearchQuery('"quarterly invoice" filename:pdf newer_than:7d label:Finance -from:noreply', now)
  assert.equal(matchesLocalMailSearch(recentMsg, q1, ['Finance']), true)
  assert.equal(matchesLocalMailSearch(recentMsg, q1, ['Personal']), false)
  assert.equal(matchesLocalMailSearch(oldSpamMsg, q1, ['Finance']), false)

  const q2 = parseMailSearchQuery('after:2026-06-01 before:2026-06-20 -promo is:starred', now)
  assert.equal(matchesLocalMailSearch(recentMsg, q2), true)
  assert.equal(matchesLocalMailSearch(oldSpamMsg, q2), false)

  // Invalid date degrades cleanly to literal text instead of throwing
  const q3 = parseMailSearchQuery('after:hours', now)
  assert.equal(q3.afterMs, null)
  assert.deepEqual(q3.terms, ['after:hours'])
})

test('mentionsForgottenAttachment detects ZH/EN intent while ignoring quoted replies and signatures', () => {
  assert.equal(mentionsForgottenAttachment('报价单', '请查收附件中的合同。', false), true)
  assert.equal(mentionsForgottenAttachment('Invoice attached', 'Hi team, please find attached the Q2 invoice.', false), true)
  // Already attached -> no warning
  assert.equal(mentionsForgottenAttachment('报价单', '请查收附件。', true), false)
  // Mentioned only inside quoted reply or signature -> no false positive
  assert.equal(
    mentionsForgottenAttachment(
      'Re: Weekly sync',
      'Sounds good, see you at 3pm!\n\n-- \nSent with signature\n\n—— 原始邮件 ——\n> Please see attached slides.',
      false
    ),
    false
  )
})

test('detectExternalRecipients flags external domains for work mailboxes and ignores freemail; extractSlashTemplateQuery parses trailing /', () => {
  assert.deepEqual(
    detectExternalRecipients('alice@acme.com', ['bob@acme.com', 'partner@other.io', 'vendor@cloud.dev']),
    { count: 2, domains: ['other.io', 'cloud.dev'] }
  )
  assert.deepEqual(
    detectExternalRecipients('alice@acme.com', ['bob@acme.com']),
    { count: 0, domains: [] }
  )
  // Consumer/freemail senders never trigger false external warnings
  assert.deepEqual(
    detectExternalRecipients('me@gmail.com', ['friend@qq.com', 'work@acme.com']),
    { count: 0, domains: [] }
  )

  assert.equal(extractSlashTemplateQuery('/inv'), 'inv')
  assert.equal(extractSlashTemplateQuery('Hi Bob,\n/thanks'), 'thanks')
  assert.equal(extractSlashTemplateQuery('https://mailisle.com/docs'), null)
  assert.equal(extractSlashTemplateQuery('Regular text'), null)
})

test('timezone-aware date helpers format local TZ clearly and downloadAttachmentsZipBlob hits the ZIP endpoint', async () => {
  const tz = localTimezoneLabel(new Date())
  assert.match(tz, /^UTC([+-]\d{1,2}(:\d{2})?)?$/)

  const now = new Date(2026, 5, 15, 10, 0, 0).getTime()
  const tonight = new Date(2026, 5, 15, 19, 0, 0).getTime()
  const tomorrow = new Date(2026, 5, 16, 9, 0, 0).getTime()
  setLocale('zh')
  assert.ok(formatDateTimeWithTz(tonight, now).includes('今天 19:00'))
  assert.ok(formatDateTimeWithTz(tomorrow, now).includes('明天 09:00'))
  assert.ok(formatDateTimeWithTz(tomorrow, now).includes('UTC'))
  assert.equal(toDatetimeLocalValue(tomorrow), '2026-06-16T09:00')

  let seenUrl = ''
  const server = createServer((req, res) => {
    seenUrl = req.url || ''
    res.writeHead(200, { 'Content-Type': 'application/zip' })
    res.end(Buffer.from('PK\x03\x04demo'))
  })
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve))
  try {
    const api = createMailisleApiClient({
      getBaseUrl: () => `http://127.0.0.1:${server.address().port}`,
      getToken: () => 'tok'
    })
    const blob = await api.downloadAttachmentsZipBlob('msg/42')
    assert.equal(seenUrl, '/api/v1/messages/msg%2F42/attachments/zip')
    assert.equal(blob.size, 8)
  } finally {
    server.close()
  }
})
