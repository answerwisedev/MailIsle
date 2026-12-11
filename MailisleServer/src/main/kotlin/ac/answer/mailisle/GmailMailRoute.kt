package ac.answer.mailisle

import org.springframework.stereotype.Component
import java.net.URI
import java.util.Properties
import java.util.concurrent.locks.ReentrantLock
import java.util.concurrent.TimeUnit

internal fun isGmailMailEndpoint(endpoint: Endpoint) = endpoint.security == TransportSecurity.TLS &&
    ((endpoint.host == "imap.gmail.com" && endpoint.port == 993) ||
        (endpoint.host == "smtp.gmail.com" && endpoint.port == 465))

/** Disabled by default. Only Gmail's implicit-TLS IMAP/SMTP tuples may use this route. */
@Component
class GmailMailRoute(properties: MailProperties) {
    private val proxy = properties.gmailMailProxy.takeIf { it.isNotBlank() }?.let { value ->
        val uri=runCatching { URI(value) }.getOrNull()
        require(uri != null && uri.scheme == "http" && !uri.host.isNullOrBlank() && uri.port in 1..65535 &&
            uri.userInfo == null && uri.query == null && uri.fragment == null && uri.rawPath.orEmpty() in listOf("","/")) {
            "Gmail mail proxy requires an HTTP address with an explicit port and no credentials or path"
        }
        uri
    }
    // One mail operation may use two IMAP sockets; leave room for token exchange in the four-tunnel proxy.
    private val admission=ReentrantLock(true)
    private val available=admission.newCondition()
    private var active: Thread? = null
    private var depth=0
    private var foregroundWaiting=0
    private val waitMs=properties.connectionTimeoutMs.coerceAtLeast(1).toLong()
    fun configure(settings: Properties, endpoint: Endpoint, kind: String): Boolean {
        val uri=proxy ?: return false
        if (!isGmailMailEndpoint(endpoint)) return false
        settings.setProperty("mail.$kind.proxy.host",uri.host)
        settings.setProperty("mail.$kind.proxy.port",uri.port.toString())
        return true
    }
    /** True when this account uses the limited proxy; its idle connections share one bounded slot. */
    fun proxies(account: StoredAccount): Boolean =
        proxy != null && (isGmailMailEndpoint(account.view.imap) || isGmailMailEndpoint(account.view.smtp))

    fun <T> operation(account: StoredAccount, background: Boolean = false, block: () -> T): T {
        if (!proxies(account)) return block()
        try { acquire(background) }
        catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            throw ApiException(422,"操作已取消，本次操作尚未提交")
        }
        return whenAdmitted(block)
    }

    /** An opportunistic inbox poll yields to active and waiting mail operations. */
    internal fun <T> tryBackgroundOperation(block: () -> T): T? {
        if (!admission.tryLock()) return null
        try {
            if (active != null || foregroundWaiting > 0 || admission.hasQueuedThreads()) return null
            active = Thread.currentThread()
            depth = 1
        } finally { admission.unlock() }
        return whenAdmitted(block)
    }

    private fun <T> whenAdmitted(block: () -> T): T {
        try { return block() } finally {
            admission.lock()
            try {
                if (--depth == 0) { active=null; available.signalAll() }
            } finally { admission.unlock() }
        }
    }

    private fun acquire(background: Boolean) {
        admission.lockInterruptibly()
        try {
            val thread=Thread.currentThread()
            if (active === thread) { depth++; return }
            if (!background) foregroundWaiting++
            try {
                // Let an active snapshot finish, then serve readers before the next queued snapshot.
                var remaining=TimeUnit.MILLISECONDS.toNanos(waitMs * if (background) 1 else 3)
                while (active != null || (background && foregroundWaiting > 0)) {
                    if (remaining <= 0) throw ApiException(422,"邮箱正忙，请稍后重试；本次操作尚未提交")
                    remaining=available.awaitNanos(remaining)
                }
                active=thread
                depth=1
            } finally {
                if (!background) { foregroundWaiting--; available.signalAll() }
            }
        } finally { admission.unlock() }
    }
}
