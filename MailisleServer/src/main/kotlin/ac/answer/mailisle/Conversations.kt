package ac.answer.mailisle

import com.fasterxml.jackson.annotation.JsonIgnore
import com.fasterxml.jackson.annotation.JsonIgnoreProperties
import com.fasterxml.jackson.databind.ObjectMapper
import com.fasterxml.jackson.core.type.TypeReference
import org.springframework.boot.ApplicationArguments
import org.springframework.boot.ApplicationRunner
import org.springframework.boot.sql.init.dependency.DependsOnDatabaseInitialization
import org.springframework.dao.DuplicateKeyException
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.core.ResultSetExtractor
import org.springframework.stereotype.Component
import org.springframework.stereotype.Repository
import org.springframework.stereotype.Service
import java.sql.ResultSet
import java.util.concurrent.locks.ReentrantLock
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong
import jakarta.annotation.PreDestroy

private const val CONVERSATION_PREFETCH_BODIES = 16
private const val CONVERSATION_PREFETCH_BODY_BYTES = 64 * 1024
private const val SUMMARY_CACHE_CHAR_LIMIT = 4 * 1024 * 1024
// Keep several mailboxes' header snapshots under the same worst-case budget as two full ones.
private const val HEADER_SNAPSHOT_ACCOUNTS = 8
private const val HEADER_SNAPSHOT_TOTAL_CHARS = 2 * SUMMARY_CACHE_CHAR_LIMIT
private const val DETAIL_CACHE_CHAR_LIMIT = 512 * 1024

data class CachedMail(val id: String, val conversationId: String, val summary: MessageSummary,
    val outgoing: Boolean, val participants: List<MailAddress>, val blindCopy: Boolean, val detail: MessageDetail? = null,
    @get:JsonIgnore val hasStoredDetail: Boolean = detail != null)
data class ConversationView(val id: String, val accountId: String, val accountName: String, val accountEmail: String,
    val participants: List<MailAddress>, val title: String, val lastSubject: String, val lastAt: Long,
    val unreadCount: Int, val messageCount: Int, val blindCopy: Boolean, val lastOutgoing: Boolean,
    val accountIds: List<String> = listOf(accountId), val legacyConversationIds: Map<String,List<String>> = emptyMap(),
    val category: String = ContactClassifier.PEOPLE,
    val snoozedUntil: Long? = null,
    val muted: Boolean = false)

object ContactClassifier {
    const val PEOPLE = "PEOPLE"
    const val NOTIFICATIONS = "NOTIFICATIONS"

    private val automatedLocalTokens = setOf(
        "noreply", "no-reply", "no_reply", "donotreply", "do-not-reply", "do_not_reply",
        "mailer-daemon", "postmaster", "notifications", "notification", "notify",
        "newsletter", "newsletters", "digest", "updates", "update", "alerts", "alert",
        "billing", "receipt", "receipts", "invoice", "invoices", "verify", "verification",
        "security", "account", "accounts", "system", "automated", "auto", "bot", "daemon",
        "bounce", "bounces", "support", "helpdesk", "service", "services", "marketing",
        "promo", "promotions", "news", "events", "orders", "order", "shipping", "delivery",
        "calendar-notification", "feedback", "survey", "mailer", "subscriptions",
    )
    private val automatedSubdomains = setOf(
        "mail", "notify", "notifications", "news", "newsletter", "updates", "bounce", "bounces",
        "em", "email", "e", "send", "mg", "sg", "transactional", "alerts", "mailer", "post",
        "reply", "noreply",
    )
    private val automatedSubjectKeywords = listOf(
        "验证码", "校验码", "动态码", "一次性密码", "登录验证", "安全验证", "密码重置",
        "电子发票", "账单", "消费提醒", "订阅", "退订", "每周精选", "每日精选",
        "verification code", "security code", "one-time password", "otp", "confirm your email",
        "reset your password", "receipt for", "your invoice", "order confirmation",
        "weekly digest", "daily digest", "unsubscribe",
    )

    fun classify(email: String, subject: String = "", hasOutgoing: Boolean = false): String {
        if (hasOutgoing) return PEOPLE
        val normalized = email.trim().lowercase(java.util.Locale.ROOT)
        val at = normalized.indexOf('@')
        if (at > 0) {
            val local = normalized.substring(0, at)
            val domain = normalized.substring(at + 1)
            val baseLocal = local.substringBefore('+')
            if (baseLocal in automatedLocalTokens ||
                baseLocal.startsWith("noreply") ||
                baseLocal.startsWith("no-reply") ||
                baseLocal.startsWith("no_reply") ||
                baseLocal.startsWith("donotreply") ||
                baseLocal.startsWith("do-not-reply") ||
                baseLocal.endsWith("-bot") ||
                baseLocal.endsWith("_bot") ||
                local.startsWith("reply+") ||
                local.startsWith("notifications+")
            ) {
                return NOTIFICATIONS
            }
            val labels = domain.split('.')
            if (labels.size >= 3 && labels.first() in automatedSubdomains) {
                return NOTIFICATIONS
            }
        }
        val lowerSubject = subject.trim().lowercase(java.util.Locale.ROOT)
        if (lowerSubject.isNotEmpty() && automatedSubjectKeywords.any { lowerSubject.contains(it) }) {
            return NOTIFICATIONS
        }
        return PEOPLE
    }
}
data class ConversationSync(val failures: List<MailboxFailure>, val warnings: List<MailboxFailure>, val syncing: Boolean = false,
    val revision: Long? = null)
data class MarkReadInput(val accountId: String? = null)
data class MarkReadResult(val marked: Int, val remaining: Int, val failures: List<MailboxFailure>)

/** Legacy cache keys remain stable so old drafts and cached bodies are retained. */
object ConversationKeys {
    fun normalize(email: String): String = email.trim().lowercase(java.util.Locale.ROOT)
    fun contact(email: String): String = sha256("contact|" + normalize(email))
    /** Incoming mail belongs to its sender; outgoing mail appears under each actual recipient. */
    fun contacts(own: Set<String>, summary: MessageSummary): List<MailAddress> {
        if (!summary.outgoing) {
            val sender = summary.from
            val email = normalize(sender.email)
            if (email.isEmpty()) return emptyList()
            return listOf(if (email == sender.email) sender else sender.copy(email = email))
        }
        val recipients = (summary.to + summary.cc + summary.bcc).map { person ->
            val address = normalize(person.email)
            if (address == person.email) person else person.copy(email=address)
        }
        val source = normalize(summary.accountEmail)
        val people = recipients.filter { it.email != source && it.email !in own }.ifEmpty {
            recipients.ifEmpty { listOf(MailAddress("发给自己",source)) }
        }
        return people.filter { it.email.isNotEmpty() }.distinctBy(MailAddress::email)
    }

    /**
     * Every address [contacts] can return for this message, whatever the owner's own addresses are.
     * The contact index stores this superset, so account or alias changes never hide indexed mail.
     */
    fun candidates(summary: MessageSummary): Set<String> = candidateContacts(summary).mapTo(linkedSetOf()) { it.email }

    /** [candidates] with display names; [Candidate.accountAddress] marks the receiving account's own address. */
    fun candidateContacts(summary: MessageSummary): List<Candidate> {
        val source = normalize(summary.accountEmail)
        if (!summary.outgoing) {
            val email = normalize(summary.from.email)
            return if (email.isEmpty()) emptyList() else listOf(Candidate(email,summary.from.name,email == source))
        }
        val recipients = summary.to + summary.cc + summary.bcc
        if (recipients.isEmpty()) return if (source.isEmpty()) emptyList() else listOf(Candidate(source,"发给自己",true))
        return recipients.map { Candidate(normalize(it.email),it.name,normalize(it.email) == source) }
            .filter { it.email.isNotEmpty() }.distinctBy { it.email }
    }

    /** The exact [contacts] result rebuilt from indexed candidates, for the given own addresses. */
    fun contacts(own: Set<String>, outgoing: Boolean, candidates: List<Candidate>): List<Candidate> {
        if (!outgoing) return candidates
        return candidates.filter { !it.accountAddress && it.email !in own }.ifEmpty { candidates }
    }

    data class Candidate(val email: String, val name: String, val accountAddress: Boolean)

    fun participants(account: AccountView, summary: MessageSummary): List<MailAddress> {
        val own = (account.identities.map { it.email } + account.email).map { it.lowercase() }.toSet()
        val people = (listOf(summary.from) + summary.to + summary.cc + summary.bcc)
            .filter { it.email.isNotBlank() && it.email.lowercase() !in own }.distinctBy { it.email.lowercase() }
            .sortedBy { it.email.lowercase() }
        return people.ifEmpty { listOf(MailAddress("发给自己", account.email)) }
    }
    fun conversation(accountId: String, people: List<MailAddress>, blind: Boolean): String =
        sha256(accountId + "|" + (if (blind) "bcc|" else "") + people.map { it.email.lowercase() }.sorted().joinToString("|"))
}

@Repository
@DependsOnDatabaseInitialization
class MailCache(private val jdbc: JdbcTemplate, private val mapper: ObjectMapper, private val changes: ChangeFeed? = null,
    private val mobilePush: MobilePush? = null, private val webhookPush: WebhookPushService? = null) {
    @JsonIgnoreProperties(ignoreUnknown = true)
    private data class StoredLocator(val id: String)
    private data class ParsedDetail(val json: String, val detail: MessageDetail)
    private data class RecentDetail(val ownerId: String, val id: String, val parsed: ParsedDetail)
    private class HeaderSnapshot(val summaries: Map<String,MessageSummary>, val chars: Int)

    private val locatorReader = mapper.readerFor(StoredLocator::class.java)
    private val headerSnapshots = LinkedHashMap<Pair<String,String>,HeaderSnapshot>(16,0.75f,true)
    private var headerSnapshotChars = 0
    @Volatile private var conversationSummaries: Pair<String,Map<String,MessageSummary>>? = null
    @Volatile private var prefetchedBodies: Pair<String,Map<String,ParsedDetail>>? = null
    @Volatile private var recentDetail: RecentDetail? = null

    init {
        ensureIndexes(jdbc,"mail_cache",mapOf(
            "mail_cache_owner_recent" to "owner_id,received_at DESC,id",
            "mail_cache_account_recent" to "owner_id,account_id,received_at DESC",
        ))
        ensureIndexes(jdbc,"mail_contact",mapOf(
            "mail_contact_recent" to "owner_id,contact_id,received_at DESC,cache_id",
            "mail_contact_unread_recent" to "owner_id,contact_id,unread,received_at DESC,cache_id",
            "mail_contact_owner_recent" to "owner_id,received_at DESC,cache_id",
        ))
    }

    /** Rewrite one cached row's contact index, taking received_at from the stored row. */
    private fun indexContacts(ownerId: String, id: String, summary: MessageSummary) {
        jdbc.batchUpdate("DELETE FROM mail_contact WHERE cache_id=?",listOf(arrayOf<Any>(id)))
        val contacts = ConversationKeys.candidateContacts(summary).map {
            arrayOf<Any>(ConversationKeys.contact(it.email),summary.unread,summary.inTrash,it.accountAddress,
                it.email.take(254),it.name.take(200),id,ownerId)
        }
        if (contacts.isNotEmpty()) jdbc.batchUpdate("""INSERT INTO mail_contact(cache_id,contact_id,owner_id,account_id,
            conversation_id,received_at,outgoing,unread,in_trash,own_account,contact_email,contact_name)
            SELECT id,?,owner_id,account_id,conversation_id,received_at,outgoing,?,?,?,?,? FROM mail_cache WHERE id=? AND owner_id=?""",
            contacts)
    }
    private fun indexFlags(entries: List<Pair<String,MessageSummary>>) {
        if (entries.isNotEmpty()) jdbc.batchUpdate("UPDATE mail_contact SET unread=?,in_trash=? WHERE cache_id=?",
            entries.map { (id,summary) -> arrayOf<Any>(summary.unread,summary.inTrash,id) })
    }

    /** One cached message's indexed candidates, in conversation-list order. */
    internal class ContactGroup(val cacheId: String, val accountId: String, val conversationId: String, val receivedAt: Long,
        val outgoing: Boolean, val unread: Boolean, val inTrash: Boolean, val candidates: List<ConversationKeys.Candidate>)

    /** Stream every indexed message for one owner, newest first, without decoding cached JSON. */
    internal fun forEachContactGroup(ownerId: String, action: (ContactGroup) -> Unit) {
        jdbc.query("""SELECT cache_id,account_id,conversation_id,received_at,outgoing,unread,in_trash,own_account,
            contact_email,contact_name FROM mail_contact WHERE owner_id=? ORDER BY owner_id,received_at DESC,cache_id""",
            ResultSetExtractor { rows ->
                var current: ContactGroup? = null
                var candidates = mutableListOf<ConversationKeys.Candidate>()
                while (rows.next()) {
                    val cacheId = rows.getString(1)
                    if (current?.cacheId != cacheId) {
                        current?.let(action)
                        candidates = mutableListOf()
                        current = ContactGroup(cacheId,rows.getString(2),rows.getString(3),rows.getLong(4),
                            rows.getBoolean(5),rows.getBoolean(6),rows.getBoolean(7),candidates)
                    }
                    candidates.add(ConversationKeys.Candidate(rows.getString(9),rows.getString(10),rows.getBoolean(8)))
                }
                current?.let(action)
            },ownerId)
    }

    /**
     * Summaries for selected cached rows, reusing already decoded headers. The conversation list reads only
     * each contact's newest rows; they are remembered so an unchanged list decodes nothing again.
     */
    fun summaries(ownerId: String, ids: Collection<String>): Map<String,MessageSummary> {
        val headers = cachedHeaders(ownerId)
        val previous = rememberedSummaries(ownerId)
        val next = HashMap<String,MessageSummary>()
        var remainingChars = SUMMARY_CACHE_CHAR_LIMIT
        val result = ids.distinct().chunked(500).flatMap { batch ->
            jdbc.query("SELECT id,account_id,conversation_id,summary_json,outgoing FROM mail_cache WHERE owner_id=? AND id IN (${batch.joinToString(",") { "?" }})",
                ResultSetExtractor { rows ->
                    buildList {
                        while (rows.next()) {
                            val json = rows.getString("summary_json")
                            val summary = read(rows,headers,previous,includeParticipantMetadata=false).summary
                            if (json.length <= remainingChars) {
                                next[json] = summary
                                remainingChars -= json.length
                            }
                            add(rows.getString(1) to summary)
                        }
                    }
                },ownerId,*batch.toTypedArray()).orEmpty()
        }.toMap()
        conversationSummaries = if (next.isEmpty()) null else ownerId to next
        return result
    }

    /** Index rows cached before the contact index existed. Returns how many rows were indexed. */
    @Synchronized
    fun indexMissingContacts(): Int {
        var indexed = 0
        var after = ""
        while (true) {
            // Page by id so rows without any contact address are read once, not on every page.
            val rows = jdbc.query("""SELECT c.id,c.owner_id,c.summary_json FROM mail_cache c
                WHERE c.id>? AND NOT EXISTS (SELECT 1 FROM mail_contact x WHERE x.cache_id=c.id) ORDER BY c.id LIMIT 500""",
                ResultSetExtractor { result ->
                    buildList { while (result.next()) add(Triple(result.getString(1),result.getString(2),result.getString(3))) }
                },after).orEmpty()
            for ((id,ownerId,json) in rows) {
                val summary = runCatching { mapper.readValue(json,MessageSummary::class.java) }.getOrNull() ?: continue
                if (ConversationKeys.candidates(summary).isEmpty()) continue
                indexContacts(ownerId,id,summary)
                indexed++
            }
            if (rows.size < 500) return indexed
            after = rows.last().first
        }
    }

    /** The newest cached rows that may belong to one contact, in timeline order, read through the index. */
    fun collectContact(ownerId: String, contactId: String, limit: Int, unreadOnly: Boolean = false,
        before: TimelineCursor? = null, accountId: String? = null, match: (CachedMail) -> CachedMail?): List<CachedMail> {
        val headers = cachedHeaders(ownerId)
        val previous = rememberedSummaries(ownerId)
        val result = mutableListOf<CachedMail>()
        var offset = 0
        val page = limit + 20
        val filters = buildString {
            append(" AND in_trash=FALSE")
            if (unreadOnly) append(" AND unread=TRUE AND outgoing=FALSE")
            if (before != null) append(" AND (received_at<? OR (received_at=? AND cache_id>?))")
            if (accountId != null) append(" AND account_id=?")
        }
        val cursorArgs = before?.let { listOf(it.at,it.at,it.id) }.orEmpty()
        while (result.size < limit) {
            // Page within the index first so the contact's rows come back index-sorted, then join one page.
            val fetched = jdbc.query("""SELECT c.id,c.account_id,c.conversation_id,c.summary_json,c.outgoing
                FROM (SELECT cache_id,received_at FROM mail_contact WHERE owner_id=? AND contact_id=?$filters
                    ORDER BY owner_id,contact_id,received_at DESC,cache_id LIMIT ? OFFSET ?) x
                JOIN mail_cache c ON c.id=x.cache_id AND c.owner_id=? ORDER BY x.received_at DESC,x.cache_id""",
                ResultSetExtractor { rows ->
                    var count = 0
                    while (rows.next()) {
                        count++
                        if (result.size < limit)
                            match(read(rows,headers,previous,includeParticipantMetadata=false))?.let(result::add)
                    }
                    count
                },*(listOf(ownerId,contactId) + cursorArgs + listOfNotNull(accountId) + listOf(page,offset,ownerId)).toTypedArray<Any>()) ?: 0
            // Trashed or reassigned candidates are filtered by match; keep paging until enough remain.
            if (fetched < page) break
            offset += page
        }
        return result
    }

    private fun cachedHeaders(ownerId: String) = synchronized(headerSnapshots) {
        buildMap {
            for ((key,snapshot) in headerSnapshots) {
                if (key.first == ownerId) put(key.second,snapshot.summaries)
            }
        }
    }

    private fun cachedSummary(rs: ResultSet, headers: Map<String,Map<String,MessageSummary>>, json: String) =
        if (headers.isEmpty()) null else headers[rs.getString("account_id")]?.get(json)

    private fun rememberedSummaries(ownerId: String): Map<String,MessageSummary> =
        conversationSummaries?.takeIf { it.first == ownerId }?.second.orEmpty()

    private fun read(rs: ResultSet, headers: Map<String,Map<String,MessageSummary>>,
        previous: Map<String,MessageSummary>, includeParticipantMetadata: Boolean = true,
        detail: MessageDetail? = null): CachedMail {
        val json = rs.getString("summary_json")
        val summary = cachedSummary(rs,headers,json) ?: previous[json] ?: mapper.readValue(json,MessageSummary::class.java)
        return read(rs,summary,includeParticipantMetadata,detail)
    }

    private fun read(rs: ResultSet, summary: MessageSummary, includeParticipantMetadata: Boolean,
        detail: MessageDetail? = null): CachedMail {
        val participants = if (includeParticipantMetadata)
            mapper.readValue(rs.getString("participants_json"),object : TypeReference<List<MailAddress>>() {}) else emptyList()
        return CachedMail(rs.getString("id"),rs.getString("conversation_id"),summary,rs.getBoolean("outgoing"),
            participants,includeParticipantMetadata && rs.getBoolean("blind_copy"),
            detail?.copy(summary=summary,messageId=summary.messageId))
    }

    private fun parseDetail(json: String, previous: ParsedDetail?): ParsedDetail =
        previous?.takeIf { it.json == json } ?: ParsedDetail(json,mapper.readValue(json,MessageDetail::class.java))

    fun list(ownerId: String, includeParticipantMetadata: Boolean = true): List<CachedMail> =
        collectRecent(ownerId,5000,includeParticipantMetadata,rememberSummaries=true) { it }

    fun collectRecent(ownerId: String, limit: Int, includeParticipantMetadata: Boolean, rememberSummaries: Boolean = false,
        match: (CachedMail) -> CachedMail?): List<CachedMail> {
        val participantColumns = if (includeParticipantMetadata) ",participants_json,blind_copy" else ""
        val headers = cachedHeaders(ownerId)
        val previous = rememberedSummaries(ownerId)
        // Keep one bounded list snapshot for rows that were not already in the mailbox header cache.
        val next = if (rememberSummaries) HashMap<String,MessageSummary>() else null
        var remainingChars = SUMMARY_CACHE_CHAR_LIMIT
        val result = jdbc.query("""SELECT id,account_id,conversation_id,summary_json,outgoing$participantColumns
            FROM mail_cache WHERE owner_id=? ORDER BY owner_id,received_at DESC,id LIMIT 5000""",
            ResultSetExtractor { rows ->
                buildList {
                    while (size < limit && rows.next()) {
                        val json = rows.getString("summary_json")
                        val cached = cachedSummary(rows,headers,json)
                        val summary = cached ?: previous[json] ?: mapper.readValue(json,MessageSummary::class.java)
                        if (cached == null && next != null && json.length <= remainingChars) {
                            next[json] = summary
                            remainingChars -= json.length
                        }
                        match(read(rows,summary,includeParticipantMetadata))?.let(::add)
                    }
                }
            },ownerId).orEmpty()
        if (next != null) conversationSummaries = if (next.isEmpty()) null else ownerId to next
        return result
    }
    fun prefetchDetails(ownerId: String, ids: List<String>): Map<String,MessageDetail> {
        if (ids.isEmpty()) return emptyMap()
        val previous = prefetchedBodies?.takeIf { it.first == ownerId }?.second.orEmpty()
        val rows = jdbc.query("SELECT id,detail_json FROM mail_cache WHERE owner_id=? AND OCTET_LENGTH(detail_json)<=? " +
            "AND id IN (${ids.joinToString(",") { "?" }})",
            { rs,_ ->
                val id = rs.getString(1)
                val json = rs.getString(2)
                id to parseDetail(json,previous[id])
            },ownerId,CONVERSATION_PREFETCH_BODY_BYTES,*ids.toTypedArray()).toMap()
        prefetchedBodies = ownerId to rows
        return rows.mapValues { it.value.detail }
    }
    fun get(ownerId: String, id: String, includeDetail: Boolean = true, includeParticipantMetadata: Boolean = true): CachedMail {
        val detailColumn = if (includeDetail) ",detail_json" else ",detail_json IS NOT NULL AS has_stored_detail"
        val participantColumns = if (includeParticipantMetadata) ",participants_json,blind_copy" else ""
        val headers = cachedHeaders(ownerId)
        val previous = rememberedSummaries(ownerId)
        val prefetched = if (includeDetail) prefetchedBodies?.takeIf { it.first == ownerId }?.second?.get(id) else null
        return jdbc.query("""SELECT id,account_id,conversation_id,summary_json,outgoing$participantColumns$detailColumn
            FROM mail_cache WHERE owner_id=? AND id=?""",
            { rs,_ ->
                val detail = if (includeDetail) rs.getString("detail_json")?.let { json ->
                    readDetail(ownerId,id,json,prefetched)
                } else null
                val row = read(rs,headers,previous,includeParticipantMetadata,detail)
                if (!includeDetail && rs.getBoolean("has_stored_detail")) row.copy(hasStoredDetail=true) else row
            },ownerId,id).firstOrNull()
            ?: throw ApiException(404,"消息不存在，请刷新对话")
    }
    private fun readDetail(ownerId: String, id: String, json: String, prefetched: ParsedDetail?): MessageDetail {
        val recent = recentDetail?.takeIf { it.ownerId == ownerId && it.id == id }?.parsed
        val parsed = recent?.takeIf { it.json == json } ?: parseDetail(json,prefetched)
        // Keep one body read outside the timeline prefetch, scoped to its exact stored JSON.
        if (parsed !== recent && parsed !== prefetched && json.length <= DETAIL_CACHE_CHAR_LIMIT) {
            recentDetail = RecentDetail(ownerId,id,parsed)
        }
        return parsed.detail
    }
    fun headers(ownerId: String, accountId: String): Map<String,MessageSummary> {
        val key = ownerId to accountId
        val previous = synchronized(headerSnapshots) { headerSnapshots[key]?.summaries.orEmpty() }
        val fromConversationList = rememberedSummaries(ownerId)
        val next = HashMap<String,MessageSummary>()
        var remainingChars = SUMMARY_CACHE_CHAR_LIMIT
        // Read the current rows on every request and reuse only exactly matching JSON.
        val headers = jdbc.query("SELECT summary_json FROM mail_cache WHERE owner_id=? AND account_id=? ORDER BY owner_id,account_id,received_at DESC LIMIT 5000",
            ResultSetExtractor { rows ->
                buildMap {
                    while (rows.next()) {
                        val json = rows.getString(1)
                        val summary = previous[json] ?: fromConversationList[json] ?: mapper.readValue(json,MessageSummary::class.java)
                        if (json.length <= remainingChars) {
                            next[json] = summary
                            remainingChars -= json.length
                        }
                        put(summary.id,summary)
                    }
                }
            },ownerId,accountId).orEmpty()
        synchronized(headerSnapshots) {
            headerSnapshots.remove(key)?.let { headerSnapshotChars -= it.chars }
            if (next.isNotEmpty()) {
                val chars = SUMMARY_CACHE_CHAR_LIMIT - remainingChars
                headerSnapshots[key] = HeaderSnapshot(next,chars)
                headerSnapshotChars += chars
                // Evict least recently used mailboxes, never the snapshot just stored.
                val entries = headerSnapshots.entries.iterator()
                while ((headerSnapshots.size > HEADER_SNAPSHOT_ACCOUNTS || headerSnapshotChars > HEADER_SNAPSHOT_TOTAL_CHARS) &&
                    headerSnapshots.size > 1) {
                    headerSnapshotChars -= entries.next().value.chars
                    entries.remove()
                }
            }
        }
        return headers
    }
    @Synchronized
    fun removeMissing(ownerId: String, accountId: String, locators: Set<String>, exhaustive: Boolean = false) {
        if (locators.isEmpty()) return
        val headers = synchronized(headerSnapshots) { headerSnapshots[ownerId to accountId]?.summaries.orEmpty() }
        val window = if (exhaustive) "" else " ORDER BY received_at DESC LIMIT 5000"
        val missingIds = jdbc.query("SELECT id,summary_json FROM mail_cache WHERE owner_id=? AND account_id=?$window",
            ResultSetExtractor { rows ->
                buildList {
                    while (rows.next()) {
                        val json = rows.getString("summary_json")
                        // The snapshot has already parsed these headers. Match the current JSON
                        // so a row updated since that snapshot still uses its current locator.
                        val locator = headers[json]?.id ?: locatorReader.readValue<StoredLocator>(json).id
                        if (locator in locators && !locator.startsWith("local:")) add(rows.getString("id"))
                    }
                }
            },ownerId,accountId).orEmpty()
        for (batch in missingIds.chunked(500)) {
            val placeholders = batch.joinToString(",") { "?" }
            jdbc.update("DELETE FROM mail_cache WHERE owner_id=? AND account_id=? AND id IN ($placeholders)",
                ownerId,accountId,*batch.toTypedArray())
        }
        if (missingIds.isNotEmpty()) changes?.bump(ownerId)
    }

    @org.springframework.transaction.annotation.Transactional
    fun removeMissing(ownerId: String, entry: CachedMail) {
        val locator = entry.summary.id
        if (locator.startsWith("local:")) return
        val accountId = entry.summary.accountId
        val current = jdbc.query(
            "SELECT summary_json FROM mail_cache WHERE owner_id=? AND account_id=? AND id=? FOR UPDATE",
            { rs,_ -> locatorReader.readValue<StoredLocator>(rs.getString(1)).id },
            ownerId,accountId,entry.id,
        ).firstOrNull() ?: return
        if (current == locator) {
            jdbc.update("DELETE FROM mail_cache WHERE owner_id=? AND account_id=? AND id=?",ownerId,accountId,entry.id)
            changes?.bump(ownerId)
        }
    }
    private data class CacheKeys(val id: String, val sourceId: String)
    private data class PreviousMail(val row: CachedMail, val receivedAt: Long)

    private fun recordedMessageIds(account: StoredAccount, inputs: List<MessageSummary>): Map<String, String?> {
        val requestIds = inputs.mapNotNull { it.clientRequestId }.distinct()
        if (requestIds.isEmpty()) return emptyMap()
        // Tencent and other providers can replace Message-ID during SMTP acceptance.
        // Only correlate a request with a send recorded for this exact owner and mailbox.
        val recorded = jdbc.query("""SELECT id,message_id FROM send_attempt WHERE owner_id=? AND account_id=?
            AND id IN (${requestIds.joinToString(",") { "?" }})""",
            { rs,_ -> rs.getString(1) to rs.getString(2) }, account.ownerId, account.view.id, *requestIds.toTypedArray())
            .toMap(mutableMapOf<String, String?>())
        if (recorded.isEmpty()) return recorded
        for (requestId in requestIds) {
            // A database collation can match a request ID that differs from the stored string.
            if (requestId !in recorded) {
                recorded[requestId] = jdbc.queryForList("SELECT message_id FROM send_attempt WHERE id=? AND owner_id=? AND account_id=?",
                    requestId,account.ownerId,account.view.id).firstOrNull()?.get("message_id") as String?
            }
        }
        return recorded
    }

    private fun cacheKeys(accountId: String, input: MessageSummary, recorded: Map<String, String?>): CacheKeys {
        val sentId = input.clientRequestId?.let(recorded::get)
        val sourceId = sha256(accountId + "|" + (input.messageId?.takeIf { it.isNotBlank() } ?: input.id))
        val id = sentId?.let { sha256(accountId + "|" + it) } ?: sourceId
        return CacheKeys(id,sourceId)
    }

    private fun previousRows(ownerId: String, keys: List<CacheKeys>): Map<String,PreviousMail> {
        val ids = buildSet {
            for (key in keys) {
                add(key.id)
                add(key.sourceId)
            }
        }
        val headers = cachedHeaders(ownerId)
        val previous = rememberedSummaries(ownerId)
        return jdbc.query("""SELECT id,account_id,conversation_id,received_at,summary_json,outgoing,participants_json,
            blind_copy FROM mail_cache WHERE owner_id=?
            AND id IN (${ids.joinToString(",") { "?" }})""",
            { rs,_ -> PreviousMail(read(rs,headers,previous),rs.getLong("received_at")) },ownerId,*ids.toTypedArray())
            .associateBy { it.row.id }
    }

    @Synchronized
    fun upsert(account: StoredAccount, input: MessageSummary, detail: MessageDetail? = null): CachedMail {
        val keys = cacheKeys(account.view.id,input,recordedMessageIds(account,listOf(input)))
        val previous = previousRows(account.ownerId,listOf(keys))
        return writeSummary(account,input,keys,previous,detail)
    }

    @org.springframework.transaction.annotation.Transactional
    fun upsertSummaries(account: StoredAccount, inputs: List<MessageSummary>, notifyNewMail: Boolean = false, onStored: ((CachedMail) -> Unit)? = null) {
        // Older unread messages can extend a snapshot beyond the recent-message limit.
        for (batch in inputs.chunked(500)) {
            synchronized(this) {
                val recorded = recordedMessageIds(account,batch)
                val entries = batch.map { it to cacheKeys(account.view.id,it,recorded) }
                val previous = previousRows(account.ownerId,entries.map { it.second }).toMutableMap()
                for ((input,keys) in entries) {
                    val row = writeSummary(account,input,keys,previous,notifyNewMail=notifyNewMail)
                    previous[keys.id] = PreviousMail(row,row.summary.receivedAt)
                    if (keys.sourceId != keys.id) previous.remove(keys.sourceId)
                    onStored?.invoke(row)
                }
            }
        }
    }

    private fun extractMailSnippet(bodyText: String?, bodyHtml: String?): String? {
        val raw = bodyText?.takeIf { it.isNotBlank() }
            ?: bodyHtml?.takeIf { it.isNotBlank() }?.let { org.jsoup.Jsoup.parse(it).text() }
            ?: return null
        val cleaned = raw
            .replace(Regex("[\u034F\u200B-\u200F\uFEFF\u00AD\u061C]"), "")
            .lines()
            .map { it.trim() }
            .filter { it.isNotEmpty() && !it.startsWith(">") }
            .joinToString(" ")
            .replace(Regex("\\s+"), " ")
            .trim()
        if (cleaned.isEmpty()) return null
        return if (cleaned.length <= 160) cleaned else cleaned.take(159).trimEnd() + "…"
    }

    private fun writeSummary(account: StoredAccount, input: MessageSummary, keys: CacheKeys,
        previous: Map<String,PreviousMail>, detail: MessageDetail? = null, notifyNewMail: Boolean = false): CachedMail {
        val (id,sourceId) = keys
        val existing = previous[id]
        val previousSummary = existing?.row?.summary
        // Providers may omit Bcc from their Sent copy. Never turn that private conversation into reply-all.
        val summary = input.copy(
            bcc=if (input.outgoing && previousSummary?.outgoing == true && input.bcc.isEmpty()) previousSummary.bcc else input.bcc,
            attachmentNames=input.attachmentNames ?: previousSummary?.attachmentNames,
            snippet=input.snippet ?: previousSummary?.snippet,
        )
        val people = ConversationKeys.participants(account.view,summary)
        val blind = summary.bcc.isNotEmpty()
        val conversation = ConversationKeys.conversation(account.view.id,people,blind)
        val row = CachedMail(id,conversation,summary,summary.outgoing,people,blind,detail)
        if (existing == null || existing.row != row || existing.receivedAt != summary.receivedAt) {
            val args = arrayOf<Any?>(conversation,summary.receivedAt,mapper.writeValueAsString(summary),detail?.let(mapper::writeValueAsString),
                summary.outgoing,mapper.writeValueAsString(people),blind)
            fun update() = jdbc.update("UPDATE mail_cache SET conversation_id=?,received_at=?,summary_json=?,detail_json=COALESCE(?,detail_json),outgoing=?,participants_json=?,blind_copy=? WHERE owner_id=? AND id=?",
                *args,account.ownerId,id)
            fun insert() = jdbc.update("INSERT INTO mail_cache(conversation_id,received_at,summary_json,detail_json,outgoing,participants_json,blind_copy,owner_id,id,account_id) VALUES(?,?,?,?,?,?,?,?,?,?)",
                *args,account.ownerId,id,account.view.id)
            if (existing == null) {
                try {
                    insert()
                    if (notifyNewMail && sourceId !in previous &&
                        (account.view.protocol == MailProtocol.JMAP || summary.folder.equals("INBOX", true))) {
                        mobilePush?.enqueue(account.ownerId,row)
                        webhookPush?.enqueue(account.ownerId,row)
                    }
                } catch (conflict: DuplicateKeyException) {
                    // Another server can insert this row after the batch lookup.
                    if (update() == 0) throw conflict
                }
            } else if (update() == 0) {
                insert()
            }
            // Flag-only changes keep the same index rows and update their flags.
            if (existing == null || existing.receivedAt != summary.receivedAt || existing.row.conversationId != conversation ||
                existing.row.outgoing != summary.outgoing ||
                ConversationKeys.candidateContacts(existing.row.summary) != ConversationKeys.candidateContacts(summary))
                indexContacts(account.ownerId,id,summary)
            else indexFlags(listOf(id to summary))
            changes?.bump(account.ownerId)
        }
        if (sourceId != id && sourceId in previous) {
            jdbc.update("DELETE FROM mail_cache WHERE id=? AND owner_id=? AND account_id=?",sourceId,account.ownerId,account.view.id)
        }
        return row
    }
    @org.springframework.transaction.annotation.Transactional
    fun outgoing(account: StoredAccount, input: SendInput, result: TransportSendResult, attachments: List<OutboundAttachment>) {
        val summary = MessageSummary("local:${input.requestId}",account.view.id,account.view.name,account.view.email,"Sent",
            input.subject,MailAddress(account.view.identities.first { it.email.equals(input.from,true) }.name,input.from),
            System.currentTimeMillis(),false,input.to.map { MailAddress("",it) },input.cc.map { MailAddress("",it) },
            result.messageId,input.inReplyTo,bcc=input.bcc.map { MailAddress("",it) },outgoing=true,clientRequestId=input.requestId,
            attachmentNames=attachments.map { it.name })
        val views = attachments.mapIndexed { index, file ->
            AttachmentView(index.toString(),file.name,file.contentType,file.bytes.size,downloadMessageId=summary.id)
        }
        val safeBodyHtml = input.bodyHtml?.takeIf { it.isNotBlank() }?.let(::mailHtml)
        val row = upsert(account,summary,MessageDetail(summary,summary.to,summary.cc,input.bodyText,safeBodyHtml,views,result.messageId,contentVersion=MAIL_CONTENT_VERSION))
        if (attachments.isNotEmpty()) {
            val attachmentRows = attachments.mapIndexed { index, file ->
                arrayOf<Any>(input.requestId,index,row.id,file.name,file.bytes)
            }
            jdbc.batchUpdate("INSERT INTO sent_attachment(request_id,part_index,cache_id,file_name,file_content) VALUES(?,?,?,?,?)",
                attachmentRows)
        }
    }
    fun sentAttachment(ownerId: String, requestId: String, part: String): AttachmentDownload {
        val index = part.toIntOrNull()?.takeIf { it in 0 until MAX_SEND_ATTACHMENTS }
        if (index == null || requestId.length !in 1..36) throw ApiException(404,"附件不存在")
        return jdbc.query("""SELECT f.file_name,f.file_content FROM sent_attachment f
            JOIN mail_cache c ON c.id=f.cache_id JOIN mail_account a ON a.id=c.account_id AND a.owner_id=c.owner_id
            WHERE c.owner_id=? AND f.request_id=? AND f.part_index=?""",
            { rs,_ -> AttachmentDownload(rs.getString(1),rs.getBytes(2)) },ownerId,requestId,index).firstOrNull()
            ?: throw ApiException(404,"附件不存在")
    }
    @Synchronized
    fun cacheDetail(ownerId: String, id: String, detail: MessageDetail, updateSummary: Boolean = true) {
        if (!updateSummary) {
            val updated = jdbc.update("UPDATE mail_cache SET detail_json=? WHERE owner_id=? AND id=?",
                mapper.writeValueAsString(detail),ownerId,id)
            // A driver can report zero changed rows for an identical body.
            if (updated == 0) get(ownerId,id,includeDetail=false,includeParticipantMetadata=false)
            return
        }
        val current=get(ownerId,id,includeDetail=false,includeParticipantMetadata=false).summary
        val merged=detail.copy(summary=detail.summary.copy(starred=current.starred,inTrash=current.inTrash))
        jdbc.update("UPDATE mail_cache SET detail_json=?,summary_json=? WHERE owner_id=? AND id=?",
            mapper.writeValueAsString(merged),mapper.writeValueAsString(merged.summary),ownerId,id)
        // A fetched body can carry fuller recipient headers than the stored summary.
        if (ConversationKeys.candidateContacts(current) != ConversationKeys.candidateContacts(merged.summary))
            indexContacts(ownerId,id,merged.summary)
        else indexFlags(listOf(id to merged.summary))
        changes?.bump(ownerId)
    }
    @Synchronized
    fun flags(ownerId: String, id: String, starred: Boolean? = null, inTrash: Boolean? = null, unread: Boolean? = null): MessageSummary {
        val old=get(ownerId,id,includeDetail=false,includeParticipantMetadata=false).summary
        val summary=old.copy(starred=starred ?: old.starred,inTrash=inTrash ?: old.inTrash,unread=unread ?: old.unread)
        jdbc.update("UPDATE mail_cache SET summary_json=? WHERE owner_id=? AND id=?",mapper.writeValueAsString(summary),ownerId,id)
        indexFlags(listOf(id to summary))
        changes?.bump(ownerId)
        return summary
    }

    /** Enrich summaries with clean body preview snippets from cached detail_json when missing. */
    fun hydrateSnippets(ownerId: String, summaries: List<MessageSummary>): List<MessageSummary> {
        if (summaries.isEmpty()) return summaries
        val missing = summaries.filter { it.snippet.isNullOrBlank() }
        if (missing.isEmpty()) return summaries
        val byCacheId = missing.associateBy { s ->
            sha256(s.accountId + "|" + (s.messageId?.takeIf { it.isNotBlank() } ?: s.id))
        }
        val byRawId = missing.associateBy { s -> sha256(s.accountId + "|" + s.id) }
        val queryIds = (byCacheId.keys + byRawId.keys).distinct()
        val found = mutableMapOf<String, String>()
        for (batch in queryIds.chunked(200)) {
            val placeholders = batch.joinToString(",") { "?" }
            jdbc.query(
                "SELECT id, detail_json FROM mail_cache WHERE owner_id=? AND detail_json IS NOT NULL AND id IN ($placeholders)",
                { rs ->
                    val cid = rs.getString(1)
                    val node = runCatching { mapper.readTree(rs.getString(2)) }.getOrNull()
                    val snippet = extractMailSnippet(
                        node?.path("bodyText")?.takeIf { it.isTextual }?.asText(),
                        node?.path("bodyHtml")?.takeIf { it.isTextual }?.asText(),
                    )
                    if (!snippet.isNullOrBlank()) {
                        val target = byCacheId[cid] ?: byRawId[cid]
                        if (target != null) found[target.id] = snippet
                    }
                },
                ownerId,
                *batch.toTypedArray(),
            )
        }
        if (found.isEmpty()) return summaries
        return summaries.map { s ->
            if (!s.snippet.isNullOrBlank()) s else found[s.id]?.let { s.copy(snippet = it) } ?: s
        }
    }

    /** Fast PostgreSQL/MySQL/H2 cache read for INBOX listings without blocking on remote IMAP. */
    fun cachedInbox(
        ownerId: String,
        activeAccountIds: Set<String>,
        accountId: String?,
        folder: String,
        limit: Int,
    ): List<MessageSummary> {
        if (activeAccountIds.isEmpty() || limit <= 0) return emptyList()
        val rows = collectRecent(ownerId, limit, includeParticipantMetadata = false) { row ->
            val summary = row.summary
            val matches = summary.accountId in activeAccountIds &&
                (accountId == null || summary.accountId == accountId) &&
                !summary.inTrash &&
                summary.folder.equals(folder, ignoreCase = true)
            if (matches) row else null
        }
        val missingIds = rows.filter { it.summary.snippet.isNullOrBlank() }.map { it.id }
        val hydrated = if (missingIds.isEmpty()) emptyMap() else {
            val placeholders = missingIds.joinToString(",") { "?" }
            val result = mutableMapOf<String, String>()
            jdbc.query(
                "SELECT id, detail_json FROM mail_cache WHERE owner_id=? AND detail_json IS NOT NULL AND id IN ($placeholders)",
                { rs ->
                    val id = rs.getString(1)
                    val json = rs.getString(2)
                    val node = runCatching { mapper.readTree(json) }.getOrNull()
                    val snippet = extractMailSnippet(
                        node?.path("bodyText")?.takeIf { it.isTextual }?.asText(),
                        node?.path("bodyHtml")?.takeIf { it.isTextual }?.asText(),
                    )
                    if (!snippet.isNullOrBlank()) result[id] = snippet
                },
                ownerId,
                *missingIds.toTypedArray(),
            )
            result
        }
        return rows.map { row ->
            val s = row.summary
            if (!s.snippet.isNullOrBlank()) s
            else hydrated[row.id]?.let { s.copy(snippet = it) } ?: s
        }
    }

    /** O(1) lookup of a cached body by encoded message summary ID, preserving latest summary flags. */
    fun cachedDetailBySummaryId(ownerId: String, accountId: String, summaryId: String): MessageDetail? {
        val summary = headers(ownerId, accountId)[summaryId] ?: return null
        val cacheId = sha256(accountId + "|" + (summary.messageId?.takeIf { it.isNotBlank() } ?: summary.id))
        val json = jdbc.query(
            "SELECT detail_json FROM mail_cache WHERE owner_id=? AND id=? AND detail_json IS NOT NULL",
            { rs, _ -> rs.getString(1) }, ownerId, cacheId
        ).firstOrNull() ?: return null
        val detail = runCatching { readDetail(ownerId, cacheId, json, null) }.getOrNull() ?: return null
        if (detail.contentVersion < MAIL_CONTENT_VERSION) return null
        return detail.copy(summary = summary, messageId = summary.messageId)
    }

    /** Synchronize read/starred flags in mail_cache after a classic /messages/{id} flag mutation. */
    fun updateFlagsBySummaryId(
        ownerId: String,
        accountId: String,
        summaryId: String,
        unread: Boolean? = null,
        starred: Boolean? = null,
    ) {
        val summary = headers(ownerId, accountId)[summaryId] ?: return
        val cacheId = sha256(accountId + "|" + (summary.messageId?.takeIf { it.isNotBlank() } ?: summary.id))
        runCatching { flags(ownerId, cacheId, starred = starred, unread = unread) }
    }

    @Synchronized
    fun markRead(ownerId: String, entries: List<CachedMail>) {
        if (entries.isEmpty()) return
        jdbc.batchUpdate("UPDATE mail_cache SET summary_json=? WHERE owner_id=? AND account_id=? AND id=?",
            entries.map { arrayOf<Any>(mapper.writeValueAsString(it.summary.copy(unread=false)),ownerId,it.summary.accountId,it.id) })
        indexFlags(entries.map { it.id to it.summary.copy(unread=false) })
        changes?.bump(ownerId)
    }

    fun readCandidates(ownerId: String, accountId: String, ids: List<String>): List<CachedMail> {
        val headers = cachedHeaders(ownerId)
        val previous = rememberedSummaries(ownerId)
        return ids.chunked(500).flatMap { batch ->
            val placeholders = batch.joinToString(",") { "?" }
            jdbc.query("SELECT id,account_id,conversation_id,summary_json,outgoing FROM mail_cache " +
                "WHERE owner_id=? AND account_id=? AND id IN ($placeholders)",
                { row,_ -> read(row,headers,previous,includeParticipantMetadata=false) },
                ownerId,accountId,*batch.toTypedArray())
        }
    }

    /** Fast local full-text search across cached summaries and cached bodies (supports from:, to:, subject:, has:attachment, is:unread, is:starred). */
    fun search(
        ownerId: String,
        rawQuery: String,
        accountId: String? = null,
        hasAttachment: Boolean = false,
        unreadOnly: Boolean = false,
        limit: Int = 50,
    ): List<MessageSummary> {
        val capped = limit.coerceIn(1, 100)
        var fromFilter: String? = null
        var toFilter: String? = null
        var subjectFilter: String? = null
        var requireAttachment = hasAttachment
        var requireUnread = unreadOnly
        var requireStarred = false
        val terms = mutableListOf<String>()
        for (token in rawQuery.trim().split(Regex("\\s+")).filter { it.isNotBlank() }) {
            val lower = token.lowercase(java.util.Locale.ROOT)
            when {
                lower.startsWith("from:") -> fromFilter = lower.removePrefix("from:").takeIf { it.isNotBlank() }
                lower.startsWith("to:") -> toFilter = lower.removePrefix("to:").takeIf { it.isNotBlank() }
                lower.startsWith("subject:") -> subjectFilter = lower.removePrefix("subject:").takeIf { it.isNotBlank() }
                lower == "has:attachment" || lower == "has:attachments" -> requireAttachment = true
                lower == "is:unread" -> requireUnread = true
                lower == "is:starred" -> requireStarred = true
                else -> terms += lower
            }
        }
        val sql = buildString {
            append("SELECT summary_json, detail_json FROM mail_cache WHERE owner_id=?")
            if (!accountId.isNullOrBlank()) append(" AND account_id=?")
            append(" ORDER BY received_at DESC LIMIT 5000")
        }
        val args = if (!accountId.isNullOrBlank()) arrayOf<Any>(ownerId, accountId) else arrayOf<Any>(ownerId)
        val matches = mutableListOf<MessageSummary>()
        jdbc.query(sql, ResultSetExtractor { rs ->
            while (rs.next() && matches.size < capped) {
                val summaryJson = rs.getString(1)
                val summary = mapper.readValue(summaryJson, MessageSummary::class.java)
                if (summary.inTrash) continue
                if (requireUnread && !summary.unread) continue
                if (requireStarred && !summary.starred) continue
                if (requireAttachment && summary.attachmentNames.isNullOrEmpty()) continue
                if (fromFilter != null &&
                    !summary.from.email.contains(fromFilter, true) &&
                    !summary.from.name.contains(fromFilter, true)) continue
                if (toFilter != null &&
                    (summary.to + summary.cc).none { it.email.contains(toFilter, true) || it.name.contains(toFilter, true) }) continue
                if (subjectFilter != null && !summary.subject.contains(subjectFilter, true)) continue
                if (terms.isNotEmpty()) {
                    val detailJson = rs.getString(2).orEmpty()
                    val haystack = (summaryJson + "\n" + detailJson).lowercase(java.util.Locale.ROOT)
                    if (terms.any { it !in haystack }) continue
                }
                matches += summary
            }
        }, *args)
        return matches
    }
}

/** Index rows cached by servers that predate the contact index, once at startup. */
@Component
class ContactIndexBackfill(private val cache: MailCache) : ApplicationRunner {
    private val log = org.slf4j.LoggerFactory.getLogger(javaClass)
    override fun run(args: ApplicationArguments) {
        val indexed = cache.indexMissingContacts()
        if (indexed > 0) log.info("Indexed contacts for {} cached messages",indexed)
    }
}

@Service
class ConversationService(private val accounts: AccountRepository, private val gateways: GatewayRegistry,
    private val cache: MailCache, private val mail: MailService, private val mailboxLocks: MailboxLocks = MailboxLocks(),
    private val mailboxReads: MailboxReads = MailboxReads(),
    private val preferences: ConversationPreferenceRepository? = null) {
    private val syncLock = ReentrantLock()
    private val syncWorkers = Executors.newFixedThreadPool(2)
    private val syncReports = ConcurrentHashMap<String,ConversationSync>()
    private val syncRevision = AtomicLong()

    internal data class InboxSync(val position: InboxPosition?)

    @PreDestroy
    fun stopSyncWorkers() { syncWorkers.shutdownNow() }

    fun syncStatus(ownerId: String): ConversationSync = syncReports[ownerId]
        ?: ConversationSync(emptyList(),emptyList(),revision=syncRevision.get())

    fun startSync(ownerId: String): ConversationSync = synchronized(syncReports) {
        val previous = syncReports[ownerId]
        if (previous?.syncing == true) return@synchronized previous
        val started = ConversationSync(emptyList(),emptyList(),syncing=true,revision=syncRevision.incrementAndGet())
        syncReports[ownerId] = started
        syncWorkers.execute {
            // A background job joins legacy syncs without launching duplicate provider work.
            syncLock.lock()
            try {
                val result = sync(ownerId) {
                    publishSyncProgress(ownerId)
                }
                syncReports[ownerId] = result.copy(revision=syncRevision.incrementAndGet())
            } catch (_: Exception) {
                syncReports[ownerId] = ConversationSync(
                    listOf(MailboxFailure("","同步","同步未完成，请重试")),emptyList(),revision=syncRevision.incrementAndGet())
            } finally { syncLock.unlock() }
        }
        started
    }

    fun sync(ownerId: String, onProgress: () -> Unit = {}): ConversationSync {
        if (!syncLock.tryLock()) return ConversationSync(emptyList(),emptyList(),syncing=true)
        try {
            val reports = mailboxReads.read(accounts.list(ownerId)) { syncAccount(ownerId,it,onProgress) }
            return ConversationSync(reports.flatMap { it.failures },reports.flatMap { it.warnings })
        } finally { syncLock.unlock() }
    }

    private fun publishSyncProgress(ownerId: String) {
        syncReports.computeIfPresent(ownerId) { _,report ->
            if (report.syncing) report.copy(revision=syncRevision.incrementAndGet()) else report
        }
    }

    internal fun syncInbox(ownerId: String, accountId: String, updatedAt: Long, position: InboxPosition?,
        reconcileFlags: Boolean): InboxSync? = mailboxLocks.tryWithAccount(accountId) {
        val account = accounts.get(ownerId,accountId)
        if (account.view.updatedAt != updatedAt) return@tryWithAccount InboxSync(null)
        val gateway = gateways.forAccount(account)
        val next = gateway.inboxChanges(account,position) { messages ->
            if (messages.isNotEmpty()) {
                cache.upsertSummaries(account,messages,notifyNewMail=true)
                publishSyncProgress(ownerId)
            }
        }
        // A flag change or expunge needs the normal reconciliation for this mailbox.
        if (reconcileFlags) syncSnapshot(account) { publishSyncProgress(ownerId) }
        InboxSync(next)
    }

    private fun syncAccount(ownerId: String, account: AccountView, onProgress: () -> Unit): ConversationSync = try {
        mailboxLocks.withAccount(account.id) {
            syncSnapshot(accounts.get(ownerId,account.id),onProgress)
        }
    } catch (e: ApiException) {
        ConversationSync(listOf(MailboxFailure(account.id,account.name,e.message)),emptyList())
    }

    private fun syncSnapshot(account: StoredAccount, onProgress: () -> Unit): ConversationSync {
        val snapshot = gateways.forAccount(account).snapshot(account,100) { messages ->
            cache.upsertSummaries(account,messages,notifyNewMail=true)
            onProgress()
        }
        cache.removeMissing(account.ownerId,account.view.id,snapshot.missingLocators)
        return ConversationSync(emptyList(),snapshot.warnings.map { MailboxFailure(account.view.id,account.view.name,it) })
    }

    private fun ownAddresses(ownerId: String): Set<String> =
        accounts.addresses(ownerId).map(ConversationKeys::normalize).toSet()
    private fun project(entry: CachedMail, own: Set<String>, contactId: String?,
        contactIds: MutableMap<String,String>? = null, keyword: String? = null): CachedMail? {
        if (entry.summary.inTrash) return null
        val contacts = ConversationKeys.contacts(own,entry.summary)
        fun keyFor(person: MailAddress) = contactIds?.getOrPut(person.email) { ConversationKeys.contact(person.email) }
            ?: ConversationKeys.contact(person.email)
        val person = if (contactId != null) {
            contacts.firstOrNull { keyFor(it) == contactId }
        } else {
            keyword?.let { value ->
                contacts.firstOrNull { it.email.contains(value,true) || it.name.contains(value,true) }
            } ?: contacts.firstOrNull()
        } ?: return null
        return entry.copy(conversationId=contactId ?: keyFor(person),participants=listOf(person),
            blindCopy=entry.outgoing && entry.summary.bcc.any { ConversationKeys.normalize(it.email) == person.email })
    }
    fun list(ownerId: String): List<ConversationView> {
        val own by lazy(LazyThreadSafetyMode.NONE) { ownAddresses(ownerId) }
        val contacts = linkedMapOf<String,ContactPreview>()
        // Read narrow index rows for all cached mail, so contacts older than the recent window still appear.
        cache.forEachContactGroup(ownerId) { entry ->
            if (entry.inTrash) return@forEachContactGroup
            for (person in ConversationKeys.contacts(if (entry.outgoing) own else emptySet(),entry.outgoing,entry.candidates)) {
                contacts.getOrPut(person.email) { ContactPreview() }.add(entry,MailAddress(person.name,person.email))
            }
        }
        val summaries = cache.summaries(ownerId,contacts.values.flatMap { it.summaryIds() })
        val prefs = preferences?.forOwner(ownerId).orEmpty()
        return contacts.values.mapNotNull { preview ->
            val base = preview.view(summaries) ?: return@mapNotNull null
            val pref = prefs[base.id]
            if (pref == null) base else base.copy(snoozedUntil = pref.snoozedUntil, muted = pref.muted)
        }.sortedByDescending { it.lastAt }
    }

    fun setSnooze(ownerId: String, conversationId: String, until: Long?) {
        val repo = preferences ?: throw ApiException(501, "稍后处理功能尚未启用")
        repo.setSnooze(ownerId, conversationId, until)
    }

    fun setMuted(ownerId: String, conversationId: String, muted: Boolean) {
        val repo = preferences ?: throw ApiException(501, "静音功能尚未启用")
        repo.setMuted(ownerId, conversationId, muted)
    }

    private fun normalizeSubjectKey(subject: String?): String =
        subject.orEmpty().trim()
            .replace(Regex("^((re|fwd?|fw|回复|转发)\\s*[:：]\\s*)+", RegexOption.IGNORE_CASE), "")
            .trim()
            .lowercase(java.util.Locale.ROOT)

    fun contactHistory(ownerId: String, email: String, subject: String? = null, limit: Int = 50): ContactHistoryResponse {
        val normalized = ConversationKeys.normalize(email)
        if (normalized.isEmpty() || !normalized.contains("@")) {
            throw ApiException(400, "请输入有效的联系人邮箱地址")
        }
        val capped = limit.coerceIn(1, 100)
        val contactId = ConversationKeys.contact(normalized)
        val own = ownAddresses(ownerId)
        val subjectKey = normalizeSubjectKey(subject)
        val entries = cache.collectContact(ownerId, contactId, capped) { entry ->
            project(entry, own, contactId)
        }
        val items = entries.map { entry ->
            val matchedSubject = subjectKey.isNotEmpty() && normalizeSubjectKey(entry.summary.subject) == subjectKey
            ContactHistoryItem(
                id = entry.id,
                summary = entry.summary,
                outgoing = entry.outgoing,
                sameSubject = matchedSubject
            )
        }
        val accountIds = items.map { it.summary.accountId }.distinct()
        return ContactHistoryResponse(
            email = normalized,
            conversationId = contactId,
            totalCount = items.size,
            entries = items,
            accountIds = accountIds
        )
    }

    fun contacts(ownerId: String, query: String? = null, limit: Int = 20): List<ContactSuggestion> {
        val capped = limit.coerceIn(1, 50)
        val filter = query?.trim()?.lowercase(java.util.Locale.ROOT).orEmpty()
        val own by lazy(LazyThreadSafetyMode.NONE) { ownAddresses(ownerId) }
        val map = linkedMapOf<String, ContactPreview>()
        cache.forEachContactGroup(ownerId) { entry ->
            if (entry.inTrash) return@forEachContactGroup
            for (person in ConversationKeys.contacts(if (entry.outgoing) own else emptySet(), entry.outgoing, entry.candidates)) {
                map.getOrPut(person.email) { ContactPreview() }.add(entry, MailAddress(person.name, person.email))
            }
        }
        return map.values
            .map { it.suggestion() }
            .filter { item ->
                filter.isEmpty() ||
                    item.email.lowercase(java.util.Locale.ROOT).contains(filter) ||
                    item.name.lowercase(java.util.Locale.ROOT).contains(filter)
            }
            .sortedWith(
                compareByDescending<ContactSuggestion> { it.category == ContactClassifier.PEOPLE }
                    .thenByDescending { it.messageCount }
                    .thenByDescending { it.lastAt }
            )
            .take(capped)
    }

    private class ContactPreview {
        private var latest: MailCache.ContactGroup? = null
        private var latestPerson: MailAddress? = null
        private var namedPerson: MailAddress? = null
        private var latestIncoming: MailCache.ContactGroup? = null
        private var unreadCount = 0
        private var messageCount = 0
        private var hasOutgoing = false
        private var legacyIds: MutableMap<String,MutableSet<String>>? = null

        fun add(entry: MailCache.ContactGroup, person: MailAddress) {
            val newest = latest
            if (newest == null || entry.receivedAt > newest.receivedAt) {
                latest = entry
                latestPerson = person
            }
            if (namedPerson == null && person.name.isNotBlank()) namedPerson = person
            if (entry.outgoing) {
                hasOutgoing = true
            } else {
                val incoming = latestIncoming
                if (incoming == null || entry.receivedAt > incoming.receivedAt) latestIncoming = entry
                if (entry.unread) unreadCount++
            }
            messageCount++
            // One account and legacy ID can be read directly from the latest entry.
            if (legacyIds == null && newest != null &&
                (newest.accountId != entry.accountId || newest.conversationId != entry.conversationId)) {
                legacyIds = linkedMapOf(newest.accountId to linkedSetOf(newest.conversationId))
            }
            legacyIds?.getOrPut(entry.accountId) { linkedSetOf() }?.add(entry.conversationId)
        }

        fun summaryIds(): List<String> = listOfNotNull(latest?.cacheId,latestIncoming?.cacheId)

        fun suggestion(): ContactSuggestion {
            val newest = checkNotNull(latest)
            val person = namedPerson ?: checkNotNull(latestPerson)
            val category = ContactClassifier.classify(person.email, "", hasOutgoing)
            return ContactSuggestion(person.email, person.name, newest.receivedAt, messageCount, category)
        }

        fun view(summaries: Map<String,MessageSummary>): ConversationView? {
            val newest = checkNotNull(latest)
            // A row removed between the index scan and the summary read drops out until the next list.
            val newestSummary = summaries[newest.cacheId] ?: return null
            val preferred = latestIncoming?.let { summaries[it.cacheId] ?: return null } ?: newestSummary
            val person = namedPerson ?: checkNotNull(latestPerson)
            val ids = legacyIds
            val category = ContactClassifier.classify(person.email, newestSummary.subject, hasOutgoing)
            return ConversationView(ConversationKeys.contact(person.email),preferred.accountId,preferred.accountName,
                preferred.accountEmail,listOf(person),person.name.ifBlank { person.email },newestSummary.subject,
                newest.receivedAt,unreadCount,messageCount,false,newest.outgoing,
                ids?.keys?.toList() ?: listOf(newest.accountId),
                ids?.mapValues { (_,values) -> values.toList() }
                    ?: mapOf(newest.accountId to listOf(newest.conversationId)),
                category)
        }
    }

    fun messages(ownerId: String, conversationId: String): List<CachedMail> =
        timeline(ownerId,conversationId,100,paginated=false).entries

    fun timeline(ownerId: String, conversationId: String, limit: Int, unreadOnly: Boolean = false,
        before: TimelineCursor? = null, sentAccount: String? = null, sentMessageId: String? = null,
        replyAccount: String? = null, paginated: Boolean = true): ConversationTimeline {
        val own by lazy(LazyThreadSafetyMode.NONE) { ownAddresses(ownerId) }
        val contactIds = HashMap<String,String>()
        // The contact index reaches this contact's mail beyond the recent-cache window.
        fun match(entry: CachedMail): CachedMail? {
            val addresses = if (entry.summary.outgoing && !entry.summary.inTrash) own else emptySet()
            return project(entry,addresses,conversationId,contactIds)
        }
        val fetched = cache.collectContact(ownerId,conversationId,if (paginated) limit + 1 else limit,unreadOnly,before,match=::match)
        val page = fetched.take(limit)
        val next = if (fetched.size > limit) page.last().let { TimelineCursor(it.summary.receivedAt,it.id) } else null
        val sent = if (sentAccount != null && sentMessageId != null) try {
            member(ownerId,conversationId,sha256("$sentAccount|$sentMessageId")).takeIf { it.outgoing }
        } catch (error: ApiException) {
            if (error.status == 404) null else throw error
        } else null
        val messages = page.asReversed() + listOfNotNull(sent)
        val details = cache.prefetchDetails(ownerId,messages.takeLast(CONVERSATION_PREFETCH_BODIES).map { it.id })
        val entries = messages.map { entry ->
            val detail = details[entry.id] ?: return@map entry
            entry.copy(detail=detail.copy(summary=entry.summary,messageId=entry.summary.messageId))
        }
        val replyTo = replyAccount?.let {
            cache.collectContact(ownerId,conversationId,1,accountId=it,match=::match).firstOrNull()?.summary?.messageId
        }
        return ConversationTimeline(entries,next,replyTo)
    }
    fun history(ownerId: String, input: HistoryQuery): HistoryResult {
        val query = input.copy(keyword=input.keyword.trim(),contact=input.contact?.let(ConversationKeys::normalize))
        if (query.keyword.length > 200 || query.keyword.any(Char::isISOControl) ||
            (query.contact == null && query.keyword.isEmpty()) ||
            (query.contact != null && (query.keyword.isNotEmpty() || query.attachmentName)) ||
            query.since?.let { it !in 0..253402300799000L || (query.before != null && it >= query.before) } == true ||
            query.before?.let { it !in 1..253402300799000L } == true ||
            query.cursor.keys.any { it !in setOf("inbox","sent") } || query.cursor.values.any { it.length > 512 || it.any(Char::isISOControl) })
            throw ApiException(400,"历史搜索条件无效")
        val contactId = query.contact?.let { ConversationKeys.contact(validAddress(it)) }
        val (batch,stored) = mailboxLocks.withAccount(query.accountId) {
            val account = accounts.get(ownerId,query.accountId)
            val batch = gateways.forAccount(account).history(account,query)
            val stored = buildList<CachedMail> {
                cache.upsertSummaries(account,batch.messages.filter(query::matches)) { add(it) }
            }
            batch to stored
        }
        val own by lazy(LazyThreadSafetyMode.NONE) { ownAddresses(ownerId) }
        val contactIds = HashMap<String,String>()
        val matches = stored.mapNotNull { entry ->
            project(entry,if (entry.summary.outgoing) own else emptySet(),contactId,contactIds,keyword=query.keyword)
        }.distinctBy { it.id }.sortedByDescending { it.summary.receivedAt }
        return HistoryResult(matches,batch.cursor,batch.cursor.values.any(String::isNotEmpty),batch.warnings)
    }
    private fun member(ownerId: String, conversationId: String, id: String, includeDetail: Boolean = false): CachedMail {
        val entry = cache.get(ownerId,id,includeDetail,includeParticipantMetadata=false)
        val own = if (entry.summary.outgoing) ownAddresses(ownerId) else emptySet()
        return project(entry,own,conversationId)
            ?: throw ApiException(404,"消息不属于此联系人或已移入垃圾箱")
    }
    fun starred(ownerId: String, conversationId: String, id: String, value: Boolean): MessageSummary {
        val initial=member(ownerId,conversationId,id)
        return mailboxLocks.withAccount(initial.summary.accountId) {
            val entry=member(ownerId,conversationId,id)
            mail.starred(ownerId,entry.summary.id,value)
            cache.flags(ownerId,id,starred=value)
        }
    }
    fun trash(ownerId: String, conversationId: String, id: String) {
        val initial=member(ownerId,conversationId,id)
        mailboxLocks.withAccount(initial.summary.accountId) {
            val entry=member(ownerId,conversationId,id)
            mail.trash(ownerId,entry.summary.id,evictCache=false)
            cache.flags(ownerId,id,inTrash=true)
        }
    }
    fun archive(ownerId: String, conversationId: String, id: String) {
        val initial=member(ownerId,conversationId,id)
        mailboxLocks.withAccount(initial.summary.accountId) {
            val entry=member(ownerId,conversationId,id)
            mail.archive(ownerId,entry.summary.id,evictCache=false)
            cache.removeMissing(ownerId,entry)
        }
    }
    fun markSpam(ownerId: String, conversationId: String, id: String) {
        val initial=member(ownerId,conversationId,id)
        mailboxLocks.withAccount(initial.summary.accountId) {
            val entry=member(ownerId,conversationId,id)
            mail.markSpam(ownerId,entry.summary.id,evictCache=false)
            cache.removeMissing(ownerId,entry)
        }
    }
    fun move(ownerId: String, conversationId: String, id: String, targetFolder: String) {
        val initial=member(ownerId,conversationId,id)
        mailboxLocks.withAccount(initial.summary.accountId) {
            val entry=member(ownerId,conversationId,id)
            mail.move(ownerId,entry.summary.id,targetFolder,evictCache=false)
            cache.removeMissing(ownerId,entry)
        }
    }
    private fun availableDetail(entry: CachedMail) =
        entry.detail?.takeIf { entry.outgoing || it.contentVersion >= MAIL_CONTENT_VERSION }

    private fun discardMissing(ownerId: String, entry: CachedMail): Nothing {
        cache.removeMissing(ownerId,entry)
        throw ApiException(410,"邮件位置已失效，旧缓存已清理")
    }

    fun markRead(ownerId: String, conversationId: String, id: String) {
        val initial = member(ownerId,conversationId,id)
        if (!initial.summary.unread || initial.outgoing) return
        mailboxLocks.withAccount(initial.summary.accountId) {
            val entry = member(ownerId,conversationId,id)
            if (!entry.summary.unread || entry.outgoing) return@withAccount
            try {
                mail.seen(ownerId,entry.summary.id,true)
                cache.flags(ownerId,id,unread=false)
            } catch (_: RemoteMessageMissing) {
                discardMissing(ownerId,entry)
            }
        }
    }

    fun markAllRead(ownerId: String, accountId: String?, conversationId: String? = null): MarkReadResult {
        val selected = accounts.list(ownerId).filter { accountId == null || it.id == accountId }
        if (accountId != null && selected.isEmpty()) throw ApiException(404,"邮箱不存在")
        fun unread(entry: CachedMail) = entry.summary.unread && !entry.outgoing && !entry.summary.inTrash &&
            entry.summary.from.email.isNotBlank() &&
            (conversationId == null || project(entry,emptySet(),conversationId) != null)
        val candidates = (if (conversationId == null)
            cache.collectRecent(ownerId,5000,includeParticipantMetadata=false) { it.takeIf(::unread) }
        else cache.collectContact(ownerId,conversationId,5000) { it.takeIf(::unread) })
            .groupBy { it.summary.accountId }
        val results = mailboxReads.interactive(selected.filter { it.id in candidates }) { view ->
            mailboxLocks.withAccount(view.id) {
                val original = candidates.getValue(view.id).associateBy { it.id }
                var marked = 0
                var remaining = original.size
                val pending = mutableMapOf<MessageLocator,MutableList<CachedMail>>()
                var failure: MailboxFailure? = null
                try {
                    val account = accounts.get(ownerId,view.id)
                    val current = cache.readCandidates(ownerId,view.id,original.keys.toList()).filter {
                        unread(it) && it.summary.id == original.getValue(it.id).summary.id
                    }
                    remaining = current.size
                    for (entry in current) {
                        val locator = mail.locator(entry.summary.id)
                        if (locator.accountId == view.id) pending.getOrPut(locator) { mutableListOf() }.add(entry)
                    }
                    if (pending.isNotEmpty()) gateways.forAccount(account).markRead(account,pending.keys.toList()) { batch ->
                        val confirmed = batch.marked.flatMap { pending[it].orEmpty() }
                        cache.markRead(ownerId,confirmed)
                        marked += confirmed.size
                        batch.marked.forEach(pending::remove)
                        val missing = batch.missing.flatMap { pending.remove(it).orEmpty() }
                        missing.forEach { cache.removeMissing(ownerId,it) }
                        remaining -= confirmed.size + missing.size
                    }
                } catch (e: ApiException) {
                    failure = MailboxFailure(view.id,view.name,e.message)
                }
                MarkReadResult(marked,remaining,listOfNotNull(failure))
            }
        }
        return MarkReadResult(results.sumOf { it.marked },results.sumOf { it.remaining },results.flatMap { it.failures })
    }

    fun detail(ownerId: String, conversationId: String, id: String, markSeen: Boolean = true): MessageDetail {
        val initial=member(ownerId,conversationId,id,includeDetail=!markSeen)
        // A cached read needs no mailbox lock unless it must confirm Seen.
        if (!markSeen) {
            availableDetail(initial)?.let { return it }
            val result = try {
                // Reading a body does not need to wait for an unrelated mailbox snapshot.
                mail.detail(ownerId,initial.summary.id)
            } catch (_: RemoteMessageMissing) {
                discardMissing(ownerId,initial)
            } catch (error: Exception) {
                initial.detail ?: throw error
            }
            val current = member(ownerId,conversationId,id)
            if (current.summary.id != initial.summary.id)
                throw ApiException(409,"邮件位置已变化，请刷新后重试")
            val detail = result.copy(summary=current.summary,messageId=current.summary.messageId)
            cache.cacheDetail(ownerId,id,detail,updateSummary=false)
            return detail
        } else if (!initial.summary.unread && initial.hasStoredDetail) {
            val current = member(ownerId,conversationId,id,includeDetail=true)
            if (!current.summary.unread) availableDetail(current)?.let { return it }
        }
        // Keep a snapshot fetched before Seen from restoring the old unread flag.
        return mailboxLocks.withAccount(initial.summary.accountId) {
            val entry=member(ownerId,conversationId,id,includeDetail=true)
            val cached = availableDetail(entry)
            if (cached != null && (!markSeen || !entry.summary.unread)) return@withAccount cached
            try {
                // Return stored outgoing bodies even before the provider exposes its Sent copy.
                val result = cached
                    ?: try { mail.detail(ownerId,entry.summary.id) }
                    catch (error: RemoteMessageMissing) { throw error }
                    catch (error: Exception) { entry.detail ?: throw error }
                if (markSeen && entry.summary.unread && !entry.outgoing) mail.seen(ownerId,entry.summary.id,true)
                // Cached bodies are returned with flags from the stored summary.
                val summary = if (cached != null) cache.flags(ownerId,id,unread=false)
                    else entry.summary.copy(unread=!markSeen && entry.summary.unread)
                val detail = result.copy(summary=summary,messageId=summary.messageId)
                if (cached == null) cache.cacheDetail(ownerId,id,detail,updateSummary=markSeen)
                detail
            } catch (_: RemoteMessageMissing) {
                discardMissing(ownerId,entry)
            }
        }
    }
}
