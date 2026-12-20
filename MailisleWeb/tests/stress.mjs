import assert from 'node:assert/strict'
import { existsSync, readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'
import { registerHooks } from 'node:module'
import { createPinia, setActivePinia } from 'pinia'
import { ref, computed } from 'vue'
import { inboxCounts, mergeConversationChanges } from '../utils/changes.ts'

const marker = name => join(process.env.STRESS_DIR, name)
const signal = name => writeFileSync(marker(name), '')
async function wait(name) {
  for (let i = 0; i < 2400; i++) {
    if (existsSync(marker(name))) return
    await delay(50)
  }
  throw Error('Timed out waiting for ' + name)
}

// Supply Nuxt's auto-imports and project alias in this isolated Node process.
const apiBase = 'http://127.0.0.1:' + Number(process.env.STRESS_PORT)
Object.assign(globalThis, { ref, computed, useRuntimeConfig: () => ({ public: { apiBase } }) })
registerHooks({
  resolve(specifier, context, resolve) {
    const path = specifier.startsWith('~/')
      ? new URL('../' + specifier.slice(2) + '.ts', import.meta.url).href : specifier
    return resolve(path, context)
  }
})
const { useAuthStore } = await import('../stores/auth.ts')
const { useMailStore } = await import('../stores/mail.ts')
setActivePinia(createPinia())
const auth = useAuthStore()
await auth.login('tester', process.env.STRESS_AUTH)
const api = auth.api
const mail = useMailStore()
const accountId = 'account'
const count = rows => inboxCounts(rows, []).byAccount[accountId]
const ids = async () => (await api.listMessages({ accountId })).messages.map(m => m.id)
const archive = async () => {
  const selected = await ids()
  assert.equal(selected.length, 50)
  const result = await mail.batchMail(selected, 'ARCHIVE')
  assert.equal(result.failed.length, 0)
  assert.equal(result.succeeded.length, 50)
  return result
}

const repeated = await api.syncConversations(false)
assert.equal(repeated.failures.length, 0)
await wait('ready')
const start = Date.now()
await archive()
const current = await api.listConversations()
assert.equal(count(current), 1050)
const baseline = await api.pollChanges()
signal('archived')
const event = await api.pollChanges(baseline.revision)
await wait('trashed')
const merged = mergeConversationChanges(current, event)
assert.ok(merged)
assert.equal(count(merged), 1000)
assert.equal(count(await api.listConversations()), 1000)
const preview = await api.trashPreview(accountId)
assert.equal(preview.count, 50)
signal('previewed')
await wait('extra')
await assert.rejects(api.emptyTrash(accountId, preview.confirmation), { status: 409 })
const fresh = await api.trashPreview(accountId)
assert.equal(fresh.count, 51)
const result = await api.emptyTrash(accountId, fresh.confirmation)
assert.equal(result.deleted, 51)
assert.equal(result.failed, 0)
signal('emptied')
await wait('confirmed')
const undo = await archive()
assert.equal(undo.undoCount, 50)
const before = Date.now()
const restored = await api.undoMove(undo.undoToken)
assert.equal(restored.succeeded.length, 50)
await assert.rejects(api.undoMove(undo.undoToken), { status: 409 })
assert.equal(count(await api.listConversations()), 999)
console.log('STRESS Web archive/trash/empty/undo', Date.now()-start, 'ms, undo + recheck', Date.now()-before, 'ms')
signal('done')

// Both devices select the same cached UID before sending concurrent archive requests.
await wait('selected')
const selected = readFileSync(marker('target'), 'utf8')
assert.ok((await ids()).includes(selected))
const at = Date.now() + 500
writeFileSync(marker('start'), String(at))
signal('race')
await delay(at - Date.now())
const raced = await api.batchMailAction({ ids: [selected], action: 'ARCHIVE' })
assert.equal(raced.succeeded.length + raced.failed.length, 1)
await wait('finished')
assert.equal(raced.succeeded.length + Number(readFileSync(marker('successes'), 'utf8')), 1)
assert.equal(count(await api.listConversations()), 998)
console.log('STRESS concurrent archive accepted exactly once')

const checkpoint = await api.pollChanges()
signal('web-paused')
await wait('offline')
await assert.rejects(api.pollChanges(checkpoint.revision), { status: 0 })
signal('web-offline')
await wait('reconnect')
const reconnect = await api.pollChanges(checkpoint.revision)
assert.ok(reconnect.revision > checkpoint.revision)
assert.equal(reconnect.reset, true)
signal('fail-messages')
await assert.rejects(mail.loadMailList(accountId, 'INBOX', true), { status: 503 })
const replay = await api.pollChanges(checkpoint.revision)
assert.ok(replay.revision >= reconnect.revision)
await mail.loadMailList(accountId, 'INBOX', true)
assert.equal(mail.mailMessages.length, 50)
await mail.refreshConversations()
const online = mail.conversations
assert.equal(count(online), 1618)
signal('web-online')
await wait('ack-lost')
const reconciled = await api.pollChanges(reconnect.revision)
assert.equal(count(mergeConversationChanges(online, reconciled)), 1617)
assert.equal(count(await api.listConversations()), 1617)
assert.ok(!(await ids()).includes(readFileSync(marker('uncertain-id'), 'utf8')))
console.log('STRESS Web recovered 620 arrivals and confirmed Flutter move after lost response')
