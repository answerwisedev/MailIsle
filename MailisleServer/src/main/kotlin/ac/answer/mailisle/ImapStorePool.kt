package ac.answer.mailisle

import jakarta.mail.Store
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Keeps at most one idle authenticated IMAP connection per account for a short time, so consecutive
 * actions (reading a body, marking it read, the next sync) skip TCP, TLS and login.
 * A connection is used by one operation at a time: checkout removes it from the pool.
 */
internal class ImapStorePool(private val idleMs: Long = 60_000, private val now: () -> Long = System::currentTimeMillis,
    private val singleSharedSlot: Boolean = false) {
    private class Idle(val accountId: String, val store: Store, val fingerprint: String, val since: Long)

    private val idle = ConcurrentHashMap<String,Idle>()
    private val reaper = Executors.newSingleThreadScheduledExecutor { task ->
        Thread(task,"imap-idle-reaper").apply { isDaemon = true }
    }.also { it.scheduleWithFixedDelay(::closeExpired,15,15,TimeUnit.SECONDS) }

    /** A live idle connection for this account and credential, or null to connect again. */
    fun checkout(accountId: String, fingerprint: String): Store? {
        // The limited proxy has one shared slot: evict another account before opening a new tunnel.
        val entry = idle.remove(if (singleSharedSlot) "" else accountId) ?: return null
        // isConnected sends NOOP, so a connection the server already dropped is not handed out.
        val usable = entry.accountId == accountId && entry.fingerprint == fingerprint && now() - entry.since < idleMs &&
            runCatching { entry.store.isConnected }.getOrDefault(false)
        if (usable) return entry.store
        runCatching { entry.store.close() }
        return null
    }

    /** Returns true when the pool kept the connection; otherwise the caller closes it. */
    fun checkin(accountId: String, fingerprint: String, store: Store): Boolean =
        idle.putIfAbsent(if (singleSharedSlot) "" else accountId,Idle(accountId,store,fingerprint,now())) == null

    fun closeExpired() {
        val cutoff = now() - idleMs
        idle.entries.removeIf { (_,entry) ->
            (entry.since < cutoff).also { expired -> if (expired) runCatching { entry.store.close() } }
        }
    }

    fun close() {
        reaper.shutdownNow()
        idle.values.forEach { runCatching { it.store.close() } }
        idle.clear()
    }
}
