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

    // Chinese and Latin substring search share the same bigram index. Cap posting count by
    // hashing into buckets. Collisions only produce extra candidates, never unverified hits.
    fun grams(text: String): Set<Int> {
        val result = linkedSetOf<Int>()
        for (i in 1 until text.length) {
            val left = text[i-1]
            val right = text[i]
            if (left.isWhitespace() || right.isWhitespace()) continue
            result.add((left.code * 1009 + right.code) and 2047)
            if (result.size == 2048) break
        }
        return result
    }

    // Prefer point reads to a full owner scan for selective searches. Read pending keys first:
    // a concurrently finished index job must not let its message slip between the two reads.
    fun candidates(owner: String, grams: List<Int>): Set<String>? {
        val pending = jdbc.queryForList("""SELECT id FROM mail_cache
            WHERE search_ready=FALSE AND detached=FALSE AND owner_id=? LIMIT 501""",String::class.java,owner)
        if (pending.size > 500) return null
        // Every real match must contain every query gram. A single selective gram is
        // sufficient because the caller rechecks the full query and owner. Never materialize
        // all postings for a common term or repeat an unbounded GROUP BY on each page.
        for (gram in grams) {
            val docs = jdbc.queryForList("SELECT doc_id FROM mail_search_gram WHERE gram=? LIMIT 501",
                Long::class.java,gram)
            if (docs.isEmpty()) return pending.toSet()
            if (docs.size + pending.size > 500) continue
            val hits = jdbc.queryForList("""SELECT cache_id FROM mail_search_document
                WHERE doc_id IN (${docs.joinToString(",") { "?" }})""",String::class.java,*docs.toTypedArray())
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
                val row = jdbc.query("""SELECT summary_json,detail_json FROM mail_cache
                    WHERE id=? AND search_ready=FALSE AND detached=FALSE FOR UPDATE""",
                    { rs,_ -> rs.getString(1) to rs.getString(2) },key).firstOrNull() ?: continue
                postings[key] = runCatching {
                    grams(content(mapper.readValue(row.first,MessageSummary::class.java),row.second))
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
}
