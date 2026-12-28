package ac.answer.mailisle

import java.util.concurrent.ConcurrentHashMap

private const val MINUTE_MS = 60_000L
private const val DAY_MS = 24 * 60 * MINUTE_MS

/**
 * Fixed one-minute and one-day windows per owner, for calls that spend the operator's paid provider quota.
 * A limit of 0 disables that window. Counts live in memory, so a restart clears them.
 */
internal class OwnerRateLimiter(private val perMinute: Int, private val perDay: Int,
    private val now: () -> Long = System::currentTimeMillis) {
    private data class Usage(val minuteStart: Long, val minute: Int, val dayStart: Long, val day: Int)

    private val usage = ConcurrentHashMap<String,Usage>()

    /** Counts the call when it is allowed. Refused calls do not extend or use up a window. */
    fun allow(ownerId: String): Boolean {
        val time = now()
        var allowed = false
        usage.compute(ownerId) { _, old ->
            val sameMinute = old != null && time - old.minuteStart < MINUTE_MS
            val sameDay = old != null && time - old.dayStart < DAY_MS
            val current = Usage(
                if (sameMinute) old!!.minuteStart else time, if (sameMinute) old!!.minute else 0,
                if (sameDay) old!!.dayStart else time, if (sameDay) old!!.day else 0,
            )
            allowed = (perMinute <= 0 || current.minute < perMinute) && (perDay <= 0 || current.day < perDay)
            if (allowed) current.copy(minute = current.minute + 1, day = current.day + 1) else current
        }
        if (usage.size > 10_000) usage.entries.removeIf { time - it.value.dayStart >= DAY_MS }
        return allowed
    }
}
