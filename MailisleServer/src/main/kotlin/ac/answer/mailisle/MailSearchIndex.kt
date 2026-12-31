package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.support.JdbcTransactionManager
import org.springframework.transaction.support.TransactionTemplate
import java.util.Locale

/** SQL postings are disposable. Always verify candidates against visible content, never JSON keys or locators. */
internal class MailSearchIndex(private val jdbc: JdbcTemplate, private val mapper: ObjectMapper) {
    private val tx = TransactionTemplate(JdbcTransactionManager(requireNotNull(jdbc.dataSource)))
    init {
        ensureColumn(jdbc,"mail_cache","search_ready","BOOLEAN NOT NULL DEFAULT FALSE")
        ensureColumn(jdbc,"mail_cache","body_cached_at","BIGINT")
        ensureIndexes(jdbc,"mail_cache",mapOf("mail_search_pending" to "search_ready,detached,id",
            "mail_body_age" to "owner_id,body_cached_at,id"))
        ensureIndexes(jdbc,"mail_search_gram",mapOf("mail_search_doc" to "doc_id"))
    }

    fun migrate() {
        // Old bodies have no reliable download time. Give them a full retention period.
        jdbc.update("UPDATE mail_cache SET body_cached_at=? WHERE detail_json IS NOT NULL AND body_cached_at IS NULL",
            System.currentTimeMillis())
        // Rebuild legacy 11-bit global grams (0..2047) into owner-scoped 32-bit grams.
        if (jdbc.queryForList("SELECT 1 FROM mail_search_gram WHERE gram BETWEEN 0 AND 2047 LIMIT 1",Int::class.java).isNotEmpty()) {
            jdbc.update("DELETE FROM mail_search_document")
        }
        jdbc.update("""UPDATE mail_cache SET search_ready=FALSE WHERE search_ready=TRUE AND NOT EXISTS
            (SELECT 1 FROM mail_search_document d WHERE d.cache_id=mail_cache.id)""")
    }

    fun content(summary: MessageSummary, detailJson: String?): String = buildString {
        appendLine(summary.subject)
        for (address in listOf(summary.from) + summary.to + summary.cc + summary.bcc + summary.replyTo) {
            appendLine(address.email)
            appendLine(address.name)
        }
        summary.attachmentNames?.forEach { appendLine(it) }
        appendLine(summary.snippet.orEmpty())
        if (!detailJson.isNullOrBlank()) {
            val detail = mapper.readTree(detailJson)
            appendLine(detail.path("bodyText").asText(""))
            val html = detail.path("bodyHtml").asText("")
            if (html.isNotEmpty()) appendLine(org.jsoup.Jsoup.parse(html).text())
            for (item in detail.path("attachments")) appendLine(item.path("name").asText(""))
        }
    }.lowercase(Locale.ROOT)

    private fun mix(value: Int): Int {
        var h = value
        h = (h xor (h ushr 16)) * -0x7a143595
        h = (h xor (h ushr 13)) * -0x3d4d51cb
        return h xor (h ushr 16)
    }

    // Reserve 0..2047 for legacy v1 detection and -2048..-1 for per-owner overflow sentinels.
    private fun overflowGram(owner: String): Int = -((mix(owner.hashCode() xor 0x517cc1b7) and 2047) + 1)

    private fun gramHash(ownerSeed: Int, left: Char, right: Char): Int {
        val pair = ((left.code and 0xFFFF) shl 16) or (right.code and 0xFFFF)
        val hashed = mix(ownerSeed xor pair)
        return if (hashed in -2048..2047) hashed xor 0x40000000 else hashed
    }

    // Owner-scoped 32-bit bigram hashes avoid cross-tenant bucket sharing and 11-bit saturation.
    // Documents exceeding MAX_DOC_GRAMS emit a single per-owner overflow sentinel so searches never miss them.
    fun grams(owner: String, text: String, cap: Int = MAX_DOC_GRAMS): Set<Int> {
        val seed = mix(owner.hashCode())
        val result = linkedSetOf<Int>()
        for (i in 1 until text.length) {
            val left = text[i-1]
            val right = text[i]
            if (left.isWhitespace() || right.isWhitespace()) continue
            result.add(gramHash(seed,left,right))
            if (cap > 0 && result.size > cap) return setOf(overflowGram(owner))
        }
        return result
    }

    // Prefer point reads to a full owner scan for selective searches. Read pending keys first:
    // a concurrently finished index job must not let its message slip between the two reads.
    fun candidates(owner: String, grams: List<Int>): Set<String>? {
        val pending = jdbc.queryForList("""SELECT id FROM mail_cache
            WHERE search_ready=FALSE AND detached=FALSE AND owner_id=? LIMIT 501""",String::class.java,owner)
        if (pending.size > 500) return null
        val overflow = jdbc.queryForList("SELECT doc_id FROM mail_search_gram WHERE gram=? LIMIT 501",
            Long::class.java,overflowGram(owner))
        if (overflow.size + pending.size > 500) return null
        // Every real match must contain every query gram (or be marked overflow). A single selective
        // gram is sufficient because the caller rechecks the full query and owner.
        for (gram in grams) {
            val docs = jdbc.queryForList("SELECT doc_id FROM mail_search_gram WHERE gram=? LIMIT 501",
                Long::class.java,gram)
            if (docs.size + overflow.size + pending.size > 500) continue
            val allDocs = if (overflow.isEmpty()) docs else (docs + overflow).distinct()
            if (allDocs.isEmpty()) return pending.toSet()
            val hits = jdbc.queryForList("""SELECT cache_id FROM mail_search_document
                WHERE doc_id IN (${allDocs.joinToString(",") { "?" }})""",String::class.java,*allDocs.toTypedArray())
            return (pending + hits).toSet()
        }
        return null
    }

    private var after = ""

    @Synchronized fun rebuildBatch(limit: Int = 50): Int {
        val keys = jdbc.query("""SELECT id FROM mail_cache WHERE search_ready=FALSE AND detached=FALSE
            AND id>? ORDER BY id LIMIT ?""",{ rs,_ -> rs.getString(1) },after,limit)
        after = if (keys.size == limit) keys.last() else ""
        // Keep row locks short and decode one body at a time. Publish the documents,
        // postings and readiness flags in one transaction per small group.
        for (group in keys.chunked(16)) tx.executeWithoutResult {
            val postings = mutableMapOf<String,Set<Int>>()
            for (key in group) {
                val row = jdbc.query("""SELECT owner_id,summary_json,detail_json FROM mail_cache
                    WHERE id=? AND search_ready=FALSE AND detached=FALSE FOR UPDATE""",
                    { rs,_ -> Triple(rs.getString(1),rs.getString(2),rs.getString(3)) },key).firstOrNull() ?: continue
                postings[key] = runCatching {
                    grams(row.first,content(mapper.readValue(row.second,MessageSummary::class.java),row.third))
                }.getOrNull() ?: continue
            }
            if (postings.isEmpty()) return@executeWithoutResult
            val params = postings.keys.toTypedArray()
            val placeholders = params.joinToString(",") { "?" }
            jdbc.update("DELETE FROM mail_search_document WHERE cache_id IN ($placeholders)",*params)
            jdbc.batchUpdate("INSERT INTO mail_search_document(cache_id) VALUES(?)",params.map { arrayOf<Any>(it) })
            val docs = jdbc.query("SELECT cache_id,doc_id FROM mail_search_document WHERE cache_id IN ($placeholders)",
                { rs,_ -> rs.getString(1) to rs.getLong(2) },*params).toMap()
            val entries = postings.asSequence().flatMap { (key,tokens) ->
                val doc = docs.getValue(key)
                tokens.asSequence().map { arrayOf<Any>(it,doc) }
            }
            for (batch in entries.chunked(500))
                jdbc.batchUpdate("INSERT INTO mail_search_gram(gram,doc_id) VALUES(?,?)",batch)
            jdbc.update("UPDATE mail_cache SET search_ready=TRUE WHERE id IN ($placeholders)",*params)
        }
        return keys.size
    }

    companion object {
        private const val MAX_DOC_GRAMS = 4096
    }
}

internal data class ParsedMailQuery(
    val folderRole: String? = null,
    val fromTerms: List<String> = emptyList(),
    val excludedFromTerms: List<String> = emptyList(),
    val toTerms: List<String> = emptyList(),
    val excludedToTerms: List<String> = emptyList(),
    val subjectTerms: List<String> = emptyList(),
    val excludedSubjectTerms: List<String> = emptyList(),
    val filenameTerms: List<String> = emptyList(),
    val excludedFilenameTerms: List<String> = emptyList(),
    val labelTerms: List<String> = emptyList(),
    val excludedLabelTerms: List<String> = emptyList(),
    val requireUnread: Boolean = false,
    val excludeUnread: Boolean = false,
    val requireStarred: Boolean = false,
    val excludeStarred: Boolean = false,
    val requireAttachment: Boolean = false,
    val excludeAttachment: Boolean = false,
    val afterMs: Long? = null,
    val beforeMs: Long? = null,
    val terms: List<String> = emptyList(),
    val excludedTerms: List<String> = emptyList(),
)

/**
 * Gmail-style structured search query parser supporting quoted phrases, negation (`-`),
 * address/subject/filename/label/folder/status filters, and date bounds (`after:`, `before:`,
 * `newer_than:`, `older_than:`). Invalid or ambiguous tokens degrade cleanly to plain text terms.
 */
internal object MailQueryParser {
    private val relativeDurationPattern = Regex("^(\\d{1,5})([dwmy])$")
    private val fullDatePattern = Regex("^(\\d{4})[-/](\\d{1,2})[-/](\\d{1,2})$")
    private val yearMonthPattern = Regex("^(\\d{4})[-/](\\d{1,2})$")
    private val folderRoles = setOf("inbox", "sent", "archive", "trash", "junk", "anywhere")

    fun parse(
        rawQuery: String,
        hasAttachment: Boolean = false,
        unreadOnly: Boolean = false,
        nowMs: Long = System.currentTimeMillis(),
    ): ParsedMailQuery {
        var folderRole: String? = null
        val fromTerms = mutableListOf<String>()
        val excludedFromTerms = mutableListOf<String>()
        val toTerms = mutableListOf<String>()
        val excludedToTerms = mutableListOf<String>()
        val subjectTerms = mutableListOf<String>()
        val excludedSubjectTerms = mutableListOf<String>()
        val filenameTerms = mutableListOf<String>()
        val excludedFilenameTerms = mutableListOf<String>()
        val labelTerms = mutableListOf<String>()
        val excludedLabelTerms = mutableListOf<String>()
        var requireUnread = unreadOnly
        var excludeUnread = false
        var requireStarred = false
        var excludeStarred = false
        var requireAttachment = hasAttachment
        var excludeAttachment = false
        var afterMs: Long? = null
        var beforeMs: Long? = null
        val terms = mutableListOf<String>()
        val excludedTerms = mutableListOf<String>()

        for (rawToken in tokenize(rawQuery)) {
            val negated = rawToken.startsWith("-") && rawToken.length > 1
            val body = if (negated) rawToken.substring(1) else rawToken
            val colonIdx = body.indexOf(':')
            if (colonIdx > 0 && !body.startsWith("\"")) {
                val key = body.substring(0, colonIdx).lowercase(Locale.ROOT)
                val value = unquote(body.substring(colonIdx + 1)).trim().lowercase(Locale.ROOT)
                if (value.isNotEmpty()) {
                    var handled = true
                    when (key) {
                        "from" -> (if (negated) excludedFromTerms else fromTerms) += value
                        "to" -> (if (negated) excludedToTerms else toTerms) += value
                        "subject" -> (if (negated) excludedSubjectTerms else subjectTerms) += value
                        "filename", "file" -> {
                            if (negated) {
                                excludedFilenameTerms += value
                            } else {
                                filenameTerms += value
                                requireAttachment = true
                            }
                        }
                        "label" -> (if (negated) excludedLabelTerms else labelTerms) += value
                        "has" -> when (value) {
                            "attachment", "attachments" -> if (negated) excludeAttachment = true else requireAttachment = true
                            else -> handled = false
                        }
                        "is" -> when (value) {
                            "unread" -> if (negated) excludeUnread = true else requireUnread = true
                            "read" -> if (negated) requireUnread = true else excludeUnread = true
                            "starred" -> if (negated) excludeStarred = true else requireStarred = true
                            else -> handled = false
                        }
                        "in" -> if (!negated && value in folderRoles) {
                            folderRole = value
                        } else {
                            handled = false
                        }
                        "after" -> {
                            val bound = parseDateStartMs(value)
                            if (bound != null && !negated) {
                                afterMs = maxOfNullable(afterMs, bound)
                            } else if (bound != null && negated) {
                                beforeMs = minOfNullable(beforeMs, bound)
                            } else {
                                handled = false
                            }
                        }
                        "before" -> {
                            val bound = parseDateStartMs(value)
                            if (bound != null && !negated) {
                                beforeMs = minOfNullable(beforeMs, bound)
                            } else if (bound != null && negated) {
                                afterMs = maxOfNullable(afterMs, bound)
                            } else {
                                handled = false
                            }
                        }
                        "newer_than" -> {
                            val delta = parseRelativeDurationMs(value)
                            if (delta != null && !negated) {
                                afterMs = maxOfNullable(afterMs, nowMs - delta)
                            } else {
                                handled = false
                            }
                        }
                        "older_than" -> {
                            val delta = parseRelativeDurationMs(value)
                            if (delta != null && !negated) {
                                beforeMs = minOfNullable(beforeMs, nowMs - delta)
                            } else {
                                handled = false
                            }
                        }
                        else -> handled = false
                    }
                    if (handled) continue
                }
            }
            val cleaned = unquote(body).trim().lowercase(Locale.ROOT)
            if (cleaned.isNotEmpty()) {
                (if (negated) excludedTerms else terms) += cleaned
            }
        }

        return ParsedMailQuery(
            folderRole = folderRole,
            fromTerms = fromTerms,
            excludedFromTerms = excludedFromTerms,
            toTerms = toTerms,
            excludedToTerms = excludedToTerms,
            subjectTerms = subjectTerms,
            excludedSubjectTerms = excludedSubjectTerms,
            filenameTerms = filenameTerms,
            excludedFilenameTerms = excludedFilenameTerms,
            labelTerms = labelTerms,
            excludedLabelTerms = excludedLabelTerms,
            requireUnread = requireUnread,
            excludeUnread = excludeUnread,
            requireStarred = requireStarred,
            excludeStarred = excludeStarred,
            requireAttachment = requireAttachment,
            excludeAttachment = excludeAttachment,
            afterMs = afterMs,
            beforeMs = beforeMs,
            terms = terms,
            excludedTerms = excludedTerms,
        )
    }

    internal fun tokenize(input: String): List<String> {
        val tokens = mutableListOf<String>()
        val current = StringBuilder()
        var inQuotes = false
        for (ch in input.trim()) {
            when {
                ch == '"' -> {
                    inQuotes = !inQuotes
                    current.append(ch)
                }
                ch.isWhitespace() && !inQuotes -> {
                    if (current.isNotEmpty()) {
                        tokens += current.toString()
                        current.setLength(0)
                    }
                }
                else -> current.append(ch)
            }
        }
        if (current.isNotEmpty()) tokens += current.toString()
        return tokens
    }

    private fun unquote(value: String): String =
        if (value.length >= 2 && value.startsWith("\"") && value.endsWith("\"")) {
            value.substring(1, value.length - 1)
        } else {
            value.replace("\"", "")
        }

    private fun parseDateStartMs(value: String): Long? {
        fullDatePattern.matchEntire(value)?.let { m ->
            val y = m.groupValues[1].toIntOrNull() ?: return null
            val mo = m.groupValues[2].toIntOrNull() ?: return null
            val d = m.groupValues[3].toIntOrNull() ?: return null
            return runCatching {
                java.time.LocalDate.of(y, mo, d)
                    .atStartOfDay(java.time.ZoneOffset.UTC)
                    .toInstant()
                    .toEpochMilli()
            }.getOrNull()
        }
        yearMonthPattern.matchEntire(value)?.let { m ->
            val y = m.groupValues[1].toIntOrNull() ?: return null
            val mo = m.groupValues[2].toIntOrNull() ?: return null
            return runCatching {
                java.time.LocalDate.of(y, mo, 1)
                    .atStartOfDay(java.time.ZoneOffset.UTC)
                    .toInstant()
                    .toEpochMilli()
            }.getOrNull()
        }
        return null
    }

    private fun parseRelativeDurationMs(value: String): Long? {
        val m = relativeDurationPattern.matchEntire(value) ?: return null
        val amount = m.groupValues[1].toLongOrNull()?.coerceIn(1L, 36500L) ?: return null
        val days = when (m.groupValues[2]) {
            "d" -> amount
            "w" -> amount * 7L
            "m" -> amount * 30L
            "y" -> amount * 365L
            else -> return null
        }
        return days * 86_400_000L
    }

    private fun maxOfNullable(a: Long?, b: Long): Long = if (a == null) b else maxOf(a, b)
    private fun minOfNullable(a: Long?, b: Long): Long = if (a == null) b else minOf(a, b)
}
