import { execFileSync } from 'node:child_process'

const { COOLIFY_URL, COOLIFY_DEPLOY_TOKEN, MAILISLE_COOLIFY_SERVER_UUID, MAILISLE_COOLIFY_WEB_UUID } = process.env
if (!COOLIFY_URL || !COOLIFY_DEPLOY_TOKEN || !MAILISLE_COOLIFY_SERVER_UUID || !MAILISLE_COOLIFY_WEB_UUID) {
  console.log('Coolify deployment variables are not configured; skipping automatic deployment.')
  process.exit(0)
}

const revision = (process.env.DEPLOY_REVISION || execFileSync('git', ['rev-parse', 'HEAD'], { encoding: 'utf8' })).trim()
const branch = process.env.CNB_BRANCH || 'main'
const headRevision = (
  process.env.DEPLOY_HEAD_REVISION ||
  execFileSync('git', ['ls-remote', '--exit-code', 'origin', `refs/heads/${branch}`], {
    encoding: 'utf8'
  }).split('\t')[0]
).trim()
if (revision !== headRevision) {
  console.log(`A newer ${branch} revision will deploy.`)
  process.exit(0)
}

const applications = [MAILISLE_COOLIFY_SERVER_UUID, MAILISLE_COOLIFY_WEB_UUID]
if (applications.some(uuid => !/^[A-Za-z0-9_-]{10,80}$/.test(uuid)) || new Set(applications).size !== 2) {
  throw new Error('MAILISLE_COOLIFY_SERVER_UUID and MAILISLE_COOLIFY_WEB_UUID must be distinct valid Coolify UUIDs')
}

let coolifyOrigin
try {
  const parsed = new URL(COOLIFY_URL)
  if (parsed.protocol !== 'https:') throw new Error('COOLIFY_URL must use https://')
  coolifyOrigin = parsed.origin
} catch (err) {
  throw new Error(`Invalid COOLIFY_URL: ${err instanceof Error ? err.message : String(err)}`)
}

const response = await fetch(`${coolifyOrigin}/api/v1/deploy`, {
  method: 'POST',
  headers: {
    Accept: 'application/json',
    Authorization: `Bearer ${COOLIFY_DEPLOY_TOKEN}`,
    'Content-Type': 'application/json'
  },
  body: JSON.stringify({ uuid: applications.join(','), force: true }),
  redirect: 'error',
  signal: AbortSignal.timeout(60000)
})
if (!response.ok) throw new Error(`Coolify deployment request failed (HTTP ${response.status})`)

const { deployments } = await response.json()
if (!Array.isArray(deployments) || deployments.length !== applications.length ||
    applications.some(uuid => deployments.filter(deployment =>
      deployment.resource_uuid === uuid && /^[A-Za-z0-9_-]{10,80}$/.test(deployment.deployment_uuid || '')
    ).length !== 1)) {
  throw new Error('Coolify did not confirm a queued deployment for both MailIsle applications')
}
for (const { deployment_uuid } of deployments) console.log(`Coolify queued deployment ${deployment_uuid}`)
