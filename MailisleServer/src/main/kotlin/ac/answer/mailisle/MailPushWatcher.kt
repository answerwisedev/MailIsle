package ac.answer.mailisle

import jakarta.annotation.PreDestroy
import org.springframework.stereotype.Component
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Maintain IDLE/SSE connections and reconcile periodically, including when clients are offline.
 */
@Component
class MailPushWatcher(private val accounts: AccountRepository, private val gateway: ImapSmtpGateway,
    private val conversations: ConversationService, private val route: GmailMailRoute, properties: MailProperties, private val jmap: JmapGateway? = null) {
    private val log = org.slf4j.LoggerFactory.getLogger(javaClass)
    private val interval = properties.backgroundSyncSeconds.takeIf { it > 0 }?.coerceAtLeast(15)
    private val proxyPollMs = properties.gmailProxyInboxPollMs.takeIf { it > 0 }?.coerceAtLeast(1_000)?.toLong()

    internal enum class Monitoring { FALLBACK, IDLE, FAST_POLL }

    private class Watch(val ownerId: String, val accountId: String, val updatedAt: Long, val pollMs: Long?) {
        @Volatile var stopped = false
        @Volatile var live = false
        @Volatile var lastPollAt = 0L
        @Volatile var lastEventAt = 0L
        @Volatile var close: () -> Unit = {}
        var pending = false
        var reconcileFlags = false
        var scheduled = false
        var position: InboxPosition? = null
        var retryMs = 0L
        fun stop() { stopped = true; close() }
    }

    private val listeners = ConcurrentHashMap<String,Long>()
    private val watches = ConcurrentHashMap<String,Watch>()
    private val inboxWorkers = Executors.newScheduledThreadPool(2) { task ->
        Thread(task,"imap-inbox-sync").apply { isDaemon = true }
    }
    private val scheduler = Executors.newSingleThreadScheduledExecutor { task ->
        Thread(task,"mail-push").apply { isDaemon = true }
    }.also {
        it.scheduleWithFixedDelay(::reconcile,30,30,TimeUnit.SECONDS)
        if (interval != null) it.scheduleWithFixedDelay({
            runCatching { syncOwners() }
                .onFailure { error -> log.warn("Background sync failed: {}",error.javaClass.simpleName) }
        },30,interval,TimeUnit.SECONDS)
    }

    internal fun syncOwners() {
        if (interval == null) return
        accounts.owners().forEach { owner -> conversations.startSync(owner) }
    }

    fun touch(ownerId: String) {
        val now = System.currentTimeMillis()
        val previous = listeners.put(ownerId,now)
        if (previous == null || now - previous >= POLL_LISTENER_TTL_MS) scheduler.execute(::reconcile)
    }

    /** Only lengthen client sync intervals when every current mailbox is being monitored. */
    internal fun monitoring(ownerId: String): Monitoring {
        val owned = accounts.list(ownerId)
        if (owned.isEmpty()) return Monitoring.FALLBACK
        val now = System.currentTimeMillis()
        var usesPolling = false
        for (account in owned) {
            val watch = watches[account.id] ?: return Monitoring.FALLBACK
            if (watch.ownerId != ownerId || watch.stopped || watch.updatedAt != account.updatedAt) return Monitoring.FALLBACK
            val pollMs = watch.pollMs
            if (pollMs != null) {
                if (watch.lastPollAt == 0L || now - watch.lastPollAt > maxOf(pollMs * 3,15_000L)) return Monitoring.FALLBACK
                usesPolling = true
            } else if (!watch.live) return Monitoring.FALLBACK
        }
        return if (usesPolling) Monitoring.FAST_POLL else Monitoring.IDLE
    }

    internal fun reconcile() {
        try {
            val cutoff = System.currentTimeMillis() - LISTENER_TTL_MS
            listeners.entries.removeIf { it.value < cutoff }
            val owners = if (interval == null) listeners.keys else listeners.keys + accounts.owners()
            val desired = owners.flatMap { ownerId -> accounts.list(ownerId).map { ownerId to it } }
                .filter { (_,account) -> account.protocol == MailProtocol.IMAP_SMTP || jmap != null }
                .associateBy { it.second.id }
            for ((id,watch) in watches) {
                val wanted = desired[id]
                // An open TCP connection alone is not proof that an SSE stream is healthy.
                if (watch.live && watch.lastEventAt > 0 && System.currentTimeMillis()-watch.lastEventAt > 90_000) {
                    watch.live = false
                    watch.close()
                }
                // An unsupported account keeps its inactive entry until its settings change.
                if (wanted == null || wanted.second.updatedAt != watch.updatedAt) {
                    watch.stop()
                    watches.remove(id,watch)
                }
            }
            for ((id,pair) in desired) {
                val (ownerId,view) = pair
                val existing = watches[id]
                if (existing != null) {
                    if (existing.pollMs != null && hasPollListener(ownerId)) synchronized(existing) {
                        if (!existing.scheduled && !existing.stopped) submitInbox(existing)
                    }
                    continue
                }
                val stored = runCatching { accounts.get(ownerId,id) }.getOrNull() ?: continue
                val pollMs = if (view.protocol == MailProtocol.IMAP_SMTP && route.proxies(stored)) proxyPollMs ?: continue else null
                if (pollMs != null && !hasPollListener(ownerId)) continue
                start(Watch(ownerId,id,view.updatedAt,pollMs))
            }
        } catch (error: Exception) {
            log.warn("Push watcher reconcile failed: {}",error.javaClass.simpleName)
        }
    }

    private fun start(watch: Watch) {
        watches[watch.accountId] = watch
        if (watch.pollMs == null) Thread({ run(watch) },"mail-events").apply { isDaemon = true; start() }
        else synchronized(watch) { submitInbox(watch) }
    }

    private fun run(watch: Watch) {
        var backoffMs = 30_000L
        while (!watch.stopped) {
            try {
                val account = accounts.get(watch.ownerId,watch.accountId)
                if (account.view.updatedAt != watch.updatedAt) return
                val supported = if (account.view.protocol == MailProtocol.JMAP) {
                    jmap?.listen(account,
                        ready = {
                            watch.lastEventAt = System.currentTimeMillis()
                            watch.live = true
                            backoffMs = 30_000L
                            scheduleInbox(watch)
                        },
                        heartbeat = { watch.lastEventAt = System.currentTimeMillis() },
                        changed = { scheduleInbox(watch) },active = { !watch.stopped },
                        register = { close -> watch.close = close }) ?: false
                } else if (route.proxies(account)) return else gateway.idleInbox(account,
                    ready = {
                        watch.live = true
                        backoffMs = 30_000L
                        // Mail can arrive while the connection is being set up or re-established.
                        scheduleInbox(watch)
                    },
                    changed = { scheduleInbox(watch) },
                    active = { !watch.stopped },
                    register = { close -> watch.close = close },
                    reconcile = { scheduleInbox(watch,reconcileFlags=true) })
                if (!supported) return
            } catch (_: Exception) {
                // Messages can contain mailbox data; record only that the connection will be retried.
                if (!watch.stopped) log.info("Mailbox stream ended; retrying in {} s",backoffMs / 1000)
            } finally {
                watch.live = false
            }
            if (watch.stopped) return
            try { Thread.sleep(backoffMs) } catch (_: InterruptedException) { return }
            backoffMs = (backoffMs * 2).coerceAtMost(600_000L)
        }
    }

    private fun scheduleInbox(watch: Watch, reconcileFlags: Boolean = false) = synchronized(watch) {
        if (watch.stopped || inboxWorkers.isShutdown) return@synchronized
        watch.pending = true
        watch.reconcileFlags = watch.reconcileFlags || reconcileFlags
        if (!watch.scheduled) submitInbox(watch)
    }

    // Call with the watch monitor held so a burst queues at most one job per mailbox.
    private fun submitInbox(watch: Watch, delayMs: Long = 0) {
        watch.scheduled = true
        try {
            inboxWorkers.schedule({
                val pollMs = watch.pollMs
                if (pollMs == null) syncInbox(watch) else pollInbox(watch,pollMs)
            },delayMs,TimeUnit.MILLISECONDS)
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            watch.scheduled = false
        }
    }

    private fun hasPollListener(ownerId: String): Boolean = listeners[ownerId]?.let {
        System.currentTimeMillis() - it < POLL_LISTENER_TTL_MS
    } == true

    private fun pollInbox(watch: Watch, pollMs: Long) {
        var nextDelay = pollMs
        try {
            if (watch.stopped || !hasPollListener(watch.ownerId)) return
            val result = route.tryBackgroundOperation {
                conversations.syncInbox(watch.ownerId,watch.accountId,watch.updatedAt,watch.position,reconcileFlags=false)
            }
            if (result == null) {
                nextDelay = minOf(pollMs,1_000L)
            } else {
                watch.position = result.position
                watch.lastPollAt = if (result.position != null) System.currentTimeMillis() else 0L
                watch.retryMs = 0
                // A provider without a usable UID cursor needs the slower full sync path.
                if (result.position == null) nextDelay = maxOf(pollMs,60_000L)
            }
        } catch (error: Exception) {
            watch.lastPollAt = 0
            watch.retryMs = if (watch.retryMs == 0L) pollMs else (watch.retryMs * 2).coerceAtMost(maxOf(pollMs,60_000L))
            nextDelay = watch.retryMs
            log.warn("Proxied inbox poll failed: {}",error.javaClass.simpleName)
        } finally {
            synchronized(watch) {
                watch.scheduled = false
                if (!watch.stopped && !inboxWorkers.isShutdown && hasPollListener(watch.ownerId)) submitInbox(watch,nextDelay)
            }
        }
    }

    private fun syncInbox(watch: Watch) {
        val reconcileFlags = synchronized(watch) {
            watch.pending = false
            watch.reconcileFlags.also { watch.reconcileFlags = false }
        }
        var mailboxBusy = false
        var positionAdvanced = false
        try {
            if (!watch.stopped) {
                val result = conversations.syncInbox(watch.ownerId,watch.accountId,watch.updatedAt,watch.position,reconcileFlags)
                mailboxBusy = result == null
                if (result != null) {
                    positionAdvanced = result.position != null && result.position != watch.position
                    watch.position = result.position
                }
            }
        } catch (error: Exception) {
            log.warn("Push-triggered inbox sync failed: {}",error.javaClass.simpleName)
        } finally {
            synchronized(watch) {
                watch.scheduled = false
                // An event during the read may be beyond its UIDNEXT. Queue a fresh pass behind other mailboxes.
                if ((watch.pending || mailboxBusy || positionAdvanced) && !watch.stopped && !inboxWorkers.isShutdown) {
                    if (mailboxBusy) watch.reconcileFlags = watch.reconcileFlags || reconcileFlags
                    // Keep workers free while a regular sync or mutation already holds this mailbox's lock.
                    val delayMs = when {
                        mailboxBusy -> 200L
                        watch.pending -> 0L
                        // Some servers merge EXISTS notifications during a burst. Verify that the UID range settled.
                        else -> 100L
                    }
                    submitInbox(watch,delayMs)
                }
            }
        }
    }

    @PreDestroy
    fun close() {
        scheduler.shutdownNow()
        watches.values.forEach(Watch::stop)
        watches.clear()
        inboxWorkers.shutdownNow()
    }

    companion object {
        const val LISTENER_TTL_MS = 10 * 60_000L
        private const val POLL_LISTENER_TTL_MS = 60_000L
    }
}
