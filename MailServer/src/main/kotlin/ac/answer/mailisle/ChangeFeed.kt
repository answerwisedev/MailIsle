package ac.answer.mailisle

import org.springframework.stereotype.Component
import java.security.SecureRandom

/**
 * A per-owner revision of the cached mail and account state. Clients long-poll it and re-read their lists
 * when it moves, instead of waiting for the next periodic sync.
 */
@Component
class ChangeFeed {
    internal var settleMs = 300L
    internal var maxSettleMs = 1_500L
    // A random base keeps a restarted server from repeating a revision a client already saw.
    private val base = SecureRandom().nextLong(1L shl 40,1L shl 52)
    private val revisions = HashMap<String,Long>()
    private val changedAt = HashMap<String,Long>()
    private val monitor = Object()

    fun current(ownerId: String): Long = synchronized(monitor) { revisions[ownerId] ?: base }

    fun bump(ownerId: String) = synchronized(monitor) {
        revisions[ownerId] = (revisions[ownerId] ?: base) + 1
        changedAt[ownerId] = System.currentTimeMillis()
        monitor.notifyAll()
    }

    /**
     * Waits until the revision differs from [after] or [timeoutMs] passes, then returns the current revision.
     * A sync publishes in batches, so a change waits briefly for the rest of its burst before returning.
     */
    fun await(ownerId: String, after: Long?, timeoutMs: Long): Long = synchronized(monitor) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (after != null && current(ownerId) == after) {
            val remaining = deadline - System.currentTimeMillis()
            if (remaining <= 0) return current(ownerId)
            monitor.wait(remaining)
        }
        val settleUntil = minOf(System.currentTimeMillis() + maxSettleMs,deadline)
        while (after != null) {
            val quietFor = System.currentTimeMillis() - (changedAt[ownerId] ?: 0)
            val wait = minOf(settleMs - quietFor,settleUntil - System.currentTimeMillis())
            if (wait <= 0) break
            monitor.wait(wait)
        }
        current(ownerId)
    }
}
