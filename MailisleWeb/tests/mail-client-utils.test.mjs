import assert from 'node:assert/strict'
import { createServer } from 'node:http'
import { test } from 'node:test'
import { createMailisleApiClient, MailisleApiError } from '../composables/useMailisleApi.ts'
import {
  applyRecipientSuggestion,
  buildForwardBody,
  buildReplyAllRecipients,
  composeBodyWithSignature,
  extractTrailingRecipientQuery,
  extractVerificationCode,
  formatBytes,
  isImageAttachment,
  isPdfAttachment,
  normalizeForwardSubject,
  normalizeReplySubject,
  parseEmailList
} from '../utils/format.ts'
import { sanitizeMailHtml } from '../utils/mailHtml.ts'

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
  assert.match(fwdBody, /---------- 转发邮件 ----------/)
  assert.match(fwdBody, /Q4 Plan/)
  assert.match(fwdBody, /Let us review the Q4 plan\./)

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
    assert.equal(unauthorizedCalled, 1)
  } finally {
    await new Promise(resolve => server.close(resolve))
  }
})
