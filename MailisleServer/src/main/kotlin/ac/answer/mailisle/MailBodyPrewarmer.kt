package ac.answer.mailisle

import jakarta.annotation.PreDestroy
import org.slf4j.LoggerFactory
import org.springframework.stereotype.Component
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

private const val PREWARM_FAILURE_COOLDOWN_MS = 15 * 60 * 1000L
private const val PREWARM_MAX_COOLDOWN_ENTRIES = 2000

/**
 * Background pre-warmer that fetches and caches the bodies of the newest uncached INBOX
 * messages after sync/IDLE events so a user's very first open hits MySQL/H2 in milliseconds
 * instead of waiting on a remote IMAP/JMAP round-trip.
 *
 * Strictly read-only (never sets \Seen), never holds [MailboxLocks], and yields to foreground
 * traffic on proxied Gmail routes via [GmailMailRoute.tryBackgroundOperation].
 */
@Component
class MailBodyPrewarmer(
    private val accounts: AccountRepository,
    private val gateways: GatewayRegistry,
    private val ids: MessageIds,
    private val cache: MailCache,
    private val route: GmailMailRoute,
    properties: MailProperties,
) {
    private val log = LoggerFactory.getLogger(javaClass)
    private val limit = properties.bodyPrewarmCount.coerceIn(0, 50)
    private val queueLock = Any()
    private val pending = LinkedHashSet<Pair<String, String>>()
    private val active = HashSet<Pair<String, String>>()
    private val failedUntil = ConcurrentHashMap<Pair<String, String>, Long>()
    @Volatile private var closed = false

    private val workers = Executors.newFixedThreadPool(2) { task ->
        Thread(task, "mail-body-prewarm").apply {
            isDaemon = true
            priority = Thread.NORM_PRIORITY - 1
        }
    }

    fun enqueue(ownerId: String, accountId: String) {
        if (limit <= 0 || closed || workers.isShutdown) return
        val key = ownerId to accountId
        val shouldStart = synchronized(queueLock) {
            pending.add(key)
            active.add(key)
        }
        if (shouldStart) {
            try {
                workers.execute { drain(key) }
            } catch (_: java.util.concurrent.RejectedExecutionException) {
                synchronized(queueLock) {
                    active.remove(key)
                    pending.remove(key)
                }
            }
        }
    }

    private fun drain(key: Pair<String, String>) {
        try {
            while (!closed && !Thread.currentThread().isInterrupted) {
                val hasWork = synchronized(queueLock) { pending.remove(key) }
                if (!hasWork) return
                runCatching { prewarmAccount(key.first, key.second) }
                    .onFailure { error ->
                        log.debug("Background body prewarm failed: {}", error.javaClass.simpleName)
                    }
            }
        } finally {
            synchronized(queueLock) {
                active.remove(key)
                if (!closed && !workers.isShutdown && pending.contains(key)) {
                    active.add(key)
                    runCatching { workers.execute { drain(key) } }
                        .onFailure { active.remove(key) }
                }
            }
        }
    }

    internal fun prewarmAccount(ownerId: String, accountId: String): Int {
        if (limit <= 0 || closed) return 0
        val account = runCatching { accounts.get(ownerId, accountId) }.getOrNull() ?: return 0
        val now = System.currentTimeMillis()
        val candidates = cache.uncachedRecentInbox(ownerId, accountId, limit)
            .filter { (cacheId, _) -> (failedUntil[ownerId to cacheId] ?: 0L) <= now }
        if (candidates.isEmpty()) return 0

        val gateway = gateways.forAccount(account)
        val proxied = route.proxies(account)
        var warmed = 0

        for ((cacheId, summary) in candidates) {
            if (closed || Thread.currentThread().isInterrupted) break
            // Stop if account credentials/config changed mid-pass.
            val currentAccount = runCatching { accounts.get(ownerId, accountId) }.getOrNull() ?: break
            if (currentAccount.view.updatedAt != account.view.updatedAt) break

            val locator = runCatching { ids.decode(summary.id) }.getOrNull() ?: continue
            try {
                val detail = if (proxied) {
                    route.tryBackgroundOperation { gateway.detail(currentAccount, locator) }
                        ?: break // Yield immediately when foreground traffic is active.
                } else {
                    gateway.detail(currentAccount, locator)
                }
                cache.storeFetchedDetail(currentAccount, cacheId, detail)
                failedUntil.remove(ownerId to cacheId)
                warmed++
            } catch (error: ApiException) {
                recordFailure(ownerId, cacheId)
                // Stop hammering this mailbox on auth/transport outages; keep going for single-message 404/413.
                if (error.status in setOf(401, 403, 502, 503, 504)) break
            } catch (_: Exception) {
                recordFailure(ownerId, cacheId)
                break
            }
        }
        return warmed
    }

    private fun recordFailure(ownerId: String, cacheId: String) {
        val now = System.currentTimeMillis()
        if (failedUntil.size >= PREWARM_MAX_COOLDOWN_ENTRIES) {
            failedUntil.entries.removeIf { it.value <= now }
            if (failedUntil.size >= PREWARM_MAX_COOLDOWN_ENTRIES) failedUntil.clear()
        }
        failedUntil[ownerId to cacheId] = now + PREWARM_FAILURE_COOLDOWN_MS
    }

    @PreDestroy
    fun shutdown() {
        closed = true
        workers.shutdownNow()
    }
}
