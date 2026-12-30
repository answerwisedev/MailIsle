package ac.answer.mailisle

import org.springframework.stereotype.Component
import java.security.SecureRandom
import java.util.concurrent.CopyOnWriteArrayList
import org.springframework.transaction.support.TransactionSynchronization
import org.springframework.transaction.support.TransactionSynchronizationManager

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

    private data class Event(val revision: Long, val contacts: Set<String>?)
    private val journal = HashMap<String,ArrayDeque<Event>>()
    private val listeners = HashMap<String,CopyOnWriteArrayList<(Long) -> Unit>>()

    /** Registers a non-blocking revision listener (used by SSE streams) and returns an unsubscribe handle. */
    fun subscribe(ownerId: String, listener: (Long) -> Unit): () -> Unit {
        synchronized(monitor) {
            listeners.getOrPut(ownerId) { CopyOnWriteArrayList() }.add(listener)
        }
        return {
            synchronized(monitor) {
                val list = listeners[ownerId]
                list?.remove(listener)
                if (list != null && list.isEmpty()) listeners.remove(ownerId)
            }
        }
    }

    fun subscriberCount(): Int = synchronized(monitor) { listeners.values.sumOf { it.size } }

    fun mail(owner: String, vararg summaries: MessageSummary) =
        bump(owner,summaries.flatMap { ConversationKeys.candidates(it) }.mapTo(linkedSetOf(),ConversationKeys::contact))

    fun bump(ownerId: String, contacts: Set<String>? = null) {
        if (TransactionSynchronizationManager.isSynchronizationActive()) {
            TransactionSynchronizationManager.registerSynchronization(object : TransactionSynchronization {
                override fun afterCommit() = publish(ownerId,contacts)
            })
        } else publish(ownerId,contacts)
    }

    // Missing history, an account edit, or a large burst requires a full client refresh.
    fun contacts(owner: String, after: Long, through: Long): Set<String>? = synchronized(monitor) {
        if (after >= through) return null
        val events = journal[owner]?.filter { it.revision in (after+1)..through } ?: return null
        if (events.firstOrNull()?.revision != after+1 || events.lastOrNull()?.revision != through) return null
        val ids = linkedSetOf<String>()
        for (event in events) {
            ids.addAll(event.contacts ?: return null)
            if (ids.size > 100) return null
        }
        ids
    }

    private fun publish(ownerId: String, contacts: Set<String>?) {
        val (rev, snapshot) = synchronized(monitor) {
            val next = (revisions[ownerId] ?: base) + 1
            revisions[ownerId] = next
            val events = journal.getOrPut(ownerId) { ArrayDeque() }
            events.addLast(Event(next, contacts?.takeIf { it.size <= 100 }))
            while (events.size > 512) events.removeFirst()
            changedAt[ownerId] = System.currentTimeMillis()
            monitor.notifyAll()
            next to listeners[ownerId]?.toList().orEmpty()
        }
        snapshot.forEach { listener -> runCatching { listener(rev) } }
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
