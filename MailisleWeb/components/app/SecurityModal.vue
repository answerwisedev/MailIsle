<script setup lang="ts">
import { useAuthStore } from '~/stores/auth'
import type { AccountSecurity } from '~/types/mailisle'

const emit = defineEmits<{ close: [] }>()
const auth = useAuthStore()
const { t } = useI18n()

const security = ref<AccountSecurity | null>(null)
const currentPassword = ref('')
const newPassword = ref('')
const confirmPassword = ref('')
const recoveryCode = ref('')
const deleteConfirmed = ref(false)
const verified = ref(false)
const busy = ref(false)
const waiting = ref<string | null>(null)
const errorMsg = ref('')
const notice = ref('')
let popup: Window | null = null
// Bumped on cancel or a new attempt, so an old poll loop stops itself.
let attempt = 0

const ready = computed(() => !busy.value && !waiting.value && security.value !== null &&
  (verified.value || (security.value.hasPassword && currentPassword.value !== '')))

function report(err: unknown) {
  errorMsg.value = err instanceof Error ? err.message : t('Request failed', '操作失败')
}

async function run(action: () => Promise<void>) {
  if (busy.value) return
  busy.value = true
  errorMsg.value = ''
  notice.value = ''
  try {
    await action()
    if (auth.isAuthenticated) security.value = await auth.api.accountSecurity()
  } catch (err) {
    report(err)
  } finally {
    busy.value = false
  }
}

function cancelVerification() {
  attempt++
  waiting.value = null
  popup?.close()
  popup = null
}

async function verify(provider: string) {
  cancelVerification()
  const current = attempt
  waiting.value = provider
  errorMsg.value = ''
  notice.value = ''
  // Open during the click; browsers block windows opened after an await.
  popup = window.open('', 'mailisle_reauth', 'width=520,height=680')
  try {
    if (!popup) throw new Error(t('Allow pop-ups for this site and try again.', '请允许本站弹出窗口后重试。'))
    const started = await auth.api.startReauthentication(provider)
    if (current !== attempt) return
    popup.location.href = started.authorizeUrl
    while (Date.now() < started.expiresAt) {
      await new Promise(resolve => setTimeout(resolve, 1500))
      if (current !== attempt) return
      const poll = await auth.api.pollSocialAuth(started.flowId)
      if (current !== attempt) return
      if (poll.status === 'COMPLETED') {
        verified.value = true
        return
      }
      if (poll.status !== 'PENDING') throw new Error(poll.error || t('Verification did not complete.', '身份验证未完成。'))
    }
    throw new Error(t('Verification timed out. Please try again.', '验证已超时，请重试。'))
  } catch (err) {
    if (current === attempt) report(err)
  } finally {
    if (current === attempt) cancelVerification()
  }
}

function changePassword() {
  if (newPassword.value.length < 8) {
    errorMsg.value = t('New password must be at least 8 characters.', '新密码至少 8 个字符。')
    return
  }
  if (newPassword.value !== confirmPassword.value) {
    errorMsg.value = t('Passwords do not match.', '两次输入的密码不一致。')
    return
  }
  return run(async () => {
    await auth.api.changePassword(currentPassword.value, newPassword.value)
    currentPassword.value = newPassword.value = confirmPassword.value = ''
    // The server accepts one password change per provider verification.
    verified.value = false
    notice.value = t('Password updated. Other devices must sign in again.', '密码已更新，其他设备需要重新登录。')
  })
}

const createRecoveryCode = () => run(async () => {
  recoveryCode.value = (await auth.api.createRecoveryCode(currentPassword.value)).recoveryCode
})

const deleteAccount = () => run(async () => {
  await auth.deleteOwnerAccount(currentPassword.value)
  emit('close')
})

onMounted(() => run(async () => {}))
onBeforeUnmount(cancelVerification)
</script>

<template>
  <div class="fixed inset-0 z-50 flex items-center justify-center bg-black/45 p-3 sm:p-6" @click.self="emit('close')">
    <div role="dialog" aria-modal="true" aria-labelledby="security-title" class="flex max-h-[88vh] w-full max-w-lg flex-col overflow-hidden rounded-2xl border border-[#d4ded5] bg-white shadow-2xl">
      <div class="flex items-center justify-between border-b border-[#d4ded5] bg-[#f6f8f2] px-5 py-3.5">
        <h2 id="security-title" class="text-base font-bold text-[#142e2a]">{{ t('Account Security', '账户安全') }}</h2>
        <button
          type="button"
          class="rounded-lg border border-[#c3d3c6] bg-white px-2.5 py-1 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9]"
          @click="emit('close')"
        >
          {{ t('Close', '关闭') }}
        </button>
      </div>

      <div class="space-y-6 overflow-y-auto p-5 text-sm text-[#142e2a]">
        <p v-if="!security && busy" class="text-[#52635c]">{{ t('Loading…', '加载中…') }}</p>
        <p v-if="errorMsg" role="alert" class="rounded-lg border border-[#e3c4b8] bg-[#fdf5f2] px-3 py-2 text-xs text-[#8a3a26]">{{ errorMsg }}</p>
        <p v-if="notice" role="status" class="rounded-lg border border-[#d4ded5] bg-[#f6f8f2] px-3 py-2 text-xs text-[#145a46]">{{ notice }}</p>

        <template v-if="security">
          <section class="space-y-2">
            <h3 class="font-bold">{{ t('Confirm it is you', '确认是你本人') }}</h3>
            <p v-if="verified" class="text-[#145a46]">{{ t('Identity verified. Valid for 10 minutes.', '身份已验证，10 分钟内有效。') }}</p>
            <template v-else>
              <label v-if="security.hasPassword" class="block text-xs font-semibold">{{ t('Current MailIsle password', '当前信屿密码') }}
                <input v-model="currentPassword" type="password" autocomplete="current-password" :disabled="busy" class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm font-normal text-[#142e2a] focus:border-[#145a46] focus:outline-none">
              </label>
              <p v-else class="text-xs text-[#52635c]">{{ t('This account has no password. Verify with the account you sign in with.', '此账户没有设置密码，请用登录时使用的账号验证身份。') }}</p>
              <div class="flex flex-wrap gap-2">
                <button
                  v-for="provider in security.identityProviders"
                  :key="provider"
                  type="button"
                  class="rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9] disabled:opacity-60"
                  :disabled="busy || Boolean(waiting)"
                  @click="verify(provider)"
                >
                  {{ waiting === provider ? t('Waiting for the browser window…', '等待浏览器窗口验证…') : provider === 'apple' ? t('Verify with Apple', '通过 Apple 验证') : t('Verify with Google', '通过 Google 验证') }}
                </button>
                <button v-if="waiting" type="button" class="px-2 text-xs font-semibold text-[#145a46] hover:underline" @click="cancelVerification">{{ t('Cancel', '取消') }}</button>
              </div>
            </template>
          </section>

          <form v-if="security.supported" class="space-y-2 border-t border-[#d4ded5] pt-5" @submit.prevent="changePassword">
            <h3 class="font-bold">{{ security.hasPassword ? t('Change password', '修改密码') : t('Set a password', '设置密码') }}</h3>
            <label class="block text-xs font-semibold">{{ t('New password (8+ characters)', '新密码（至少 8 个字符）') }}
              <input v-model="newPassword" type="password" autocomplete="new-password" :disabled="busy" class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm font-normal text-[#142e2a] focus:border-[#145a46] focus:outline-none">
            </label>
            <label class="block text-xs font-semibold">{{ t('Confirm new password', '确认新密码') }}
              <input v-model="confirmPassword" type="password" autocomplete="new-password" :disabled="busy" class="mt-1 w-full rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-sm font-normal text-[#142e2a] focus:border-[#145a46] focus:outline-none">
            </label>
            <button type="submit" class="rounded-lg bg-[#145a46] px-4 py-2 text-xs font-semibold text-white hover:bg-[#104b3b] disabled:opacity-60" :disabled="!ready">{{ t('Save password', '保存新密码') }}</button>
          </form>

          <section v-if="security.supported" class="space-y-2 border-t border-[#d4ded5] pt-5">
            <h3 class="font-bold">{{ t('Recovery code', '恢复码') }}</h3>
            <p class="text-xs text-[#52635c]">{{ t('A recovery code resets a forgotten password once. Creating a new one invalidates the old one.', '忘记密码时，可用恢复码重设一次。生成新的恢复码后，旧的立即失效。') }}</p>
            <template v-if="recoveryCode">
              <code class="block select-all rounded-lg bg-[#f6f8f2] px-3 py-2 text-base font-bold text-[#142e2a]">{{ recoveryCode }}</code>
              <p class="text-xs text-[#52635c]">{{ t('Shown only once. Keep it somewhere safe.', '只显示这一次，请保存在安全的地方。') }}</p>
            </template>
            <button v-else type="button" class="rounded-lg border border-[#b9cabd] bg-white px-3 py-2 text-xs font-semibold text-[#142e2a] hover:bg-[#e9f1e9] disabled:opacity-60" :disabled="!ready" @click="createRecoveryCode">
              {{ security.hasRecoveryCode ? t('Replace recovery code', '重新生成恢复码') : t('Create recovery code', '生成恢复码') }}
            </button>
          </section>

          <section class="space-y-2 border-t border-[#d4ded5] pt-5">
            <h3 class="font-bold text-[#8a3a26]">{{ t('Delete account', '注销账户') }}</h3>
            <p class="text-xs text-[#52635c]">{{ t('This cannot be undone. Your MailIsle account, mailbox credentials, cached mail, drafts, labels, and rules are permanently deleted. Mail at your email providers is not affected.', '此操作不可撤销。你的信屿账号、邮箱凭据、邮件缓存、草稿、标签和规则都会被永久删除，原邮箱服务商中的邮件不受影响。') }}</p>
            <label class="flex items-center gap-2 text-xs">
              <input v-model="deleteConfirmed" type="checkbox" :disabled="busy">
              {{ t('I understand this is permanent', '我了解删除后无法恢复') }}
            </label>
            <button type="button" class="rounded-lg bg-[#b33a2b] px-4 py-2 text-xs font-semibold text-white disabled:opacity-60" :disabled="!ready || !deleteConfirmed" @click="deleteAccount">{{ t('Delete Permanently', '确认永久注销') }}</button>
          </section>
        </template>
      </div>
    </div>
  </div>
</template>
