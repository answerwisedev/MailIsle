package ac.answer.mailisle

import com.fasterxml.jackson.annotation.JsonIgnoreProperties
import com.fasterxml.jackson.core.type.TypeReference
import com.fasterxml.jackson.databind.ObjectMapper
import org.springframework.boot.ApplicationArguments
import org.springframework.boot.ApplicationRunner
import org.springframework.boot.sql.init.dependency.DependsOnDatabaseInitialization
import org.springframework.dao.DuplicateKeyException
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.core.ResultSetExtractor
import org.springframework.jdbc.support.JdbcTransactionManager
import org.springframework.stereotype.Component
import org.springframework.stereotype.Repository
import org.springframework.transaction.support.TransactionTemplate
import java.sql.ResultSet

private const val CONVERSATION_PREFETCH_BODY_BYTES = 64 * 1024
private const val SUMMARY_CACHE_CHAR_LIMIT = 4 * 1024 * 1024
// Keep several mailboxes' header snapshots under the same worst-case budget as two full ones.
private const val HEADER_SNAPSHOT_ACCOUNTS = 8
private const val HEADER_SNAPSHOT_TOTAL_CHARS = 2 * SUMMARY_CACHE_CHAR_LIMIT
private const val DETAIL_CACHE_CHAR_LIMIT = 512 * 1024

@Repository
@DependsOnDatabaseInitialization
class MailCache(private val jdbc: JdbcTemplate, private val mapper: ObjectMapper, private val changes: ChangeFeed? = null,
    private val mobilePush: MobilePush? = null, private val webhookPush: WebhookPushService? = null) {
    @JsonIgnoreProperties(ignoreUnknown = true)
    private data class StoredLocator(val id: String)
    private data class ParsedDetail(val json: String, val detail: MessageDetail)
    private data class RecentDetail(val ownerId: String, val id: String, val parsed: ParsedDetail)
    private class HeaderSnapshot(val summaries: Map<String,MessageSummary>, val chars: Int)

    private val messageIds = MessageIds(mapper)
    internal val locations = MailLocations(jdbc,mapper)
    internal val searchIndex = MailSearchIndex(jdbc,mapper)
    internal val undo = MoveUndo(jdbc,mapper)

    @org.springframework.scheduling.annotation.Scheduled(fixedDelay=60000,initialDelay=60000)
    fun expireUndo() = undo.cleanup()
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
            arrayOf<Any>(ConversationKeys.contact(it.email),summary.unread,summary.hiddenFromContacts,it.accountAddress,
                it.email.take(254),it.name.take(200),id,ownerId)
        }
        if (contacts.isNotEmpty()) jdbc.batchUpdate("""INSERT INTO mail_contact(cache_id,contact_id,owner_id,account_id,
            conversation_id,received_at,outgoing,unread,in_trash,own_account,contact_email,contact_name)
            SELECT id,?,owner_id,account_id,conversation_id,received_at,outgoing,?,?,?,?,? FROM mail_cache WHERE id=? AND owner_id=?""",
            contacts)
    }
    private fun indexFlags(entries: List<Pair<String,MessageSummary>>) {
        if (entries.isNotEmpty()) jdbc.batchUpdate("UPDATE mail_contact SET unread=?,in_trash=? WHERE cache_id=?",
            entries.map { (id,summary) -> arrayOf<Any>(summary.unread,summary.hiddenFromContacts,id) })
        if (entries.isNotEmpty()) jdbc.batchUpdate("UPDATE mail_membership SET unread=?,starred=? WHERE cache_id=?",
            entries.map { (id,summary) -> arrayOf<Any>(summary.unread,summary.starred,id) })
    }

    /** One cached message's indexed candidates, in conversation-list order. */
    internal class ContactGroup(val cacheId: String, val accountId: String, val conversationId: String, val receivedAt: Long,
        val outgoing: Boolean, val unread: Boolean, val inTrash: Boolean, val candidates: List<ConversationKeys.Candidate>)

    /** Stream every indexed message for one owner, newest first, without decoding cached JSON. */
    internal fun forEachContactGroup(ownerId: String, only: Set<String>? = null, action: (ContactGroup) -> Unit) {
        if (only?.isEmpty() == true) return
        // Include the other participants of a matched message so reply and Bcc attribution stays identical.
        val filter = if (only == null) "" else """AND cache_id IN (SELECT cache_id FROM mail_contact
            WHERE owner_id=? AND contact_id IN (${only.joinToString(",") { "?" }}))"""
        val parameters = if (only == null) arrayOf(ownerId) else arrayOf(ownerId,ownerId,*only.toTypedArray())
        // The provider's unread flag survives archive. Only inbox mail contributes to actionable counts.
        jdbc.query("""SELECT cache_id,account_id,conversation_id,received_at,outgoing,
            CASE WHEN unread AND EXISTS (SELECT 1 FROM mail_membership m
                WHERE m.cache_id=mail_contact.cache_id AND m.folder_role='inbox') THEN TRUE ELSE FALSE END,
            in_trash,own_account,contact_email,contact_name FROM mail_contact WHERE owner_id=? $filter
            AND NOT EXISTS (SELECT 1 FROM mail_rule_job j WHERE j.cache_id=mail_contact.cache_id)
            ORDER BY owner_id,received_at DESC,cache_id""",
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
            },*parameters)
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
        val tx = TransactionTemplate(JdbcTransactionManager(requireNotNull(jdbc.dataSource)))
        var indexed = 0
        var after = ""
        while (true) {
            // Lock one page until its contact rows commit. Avoid a DELETE and a separate
            // autocommit for each old message, including rows with no contact address.
            val count = tx.execute {
                val contacts = mutableListOf<Array<Any>>()
                val size = jdbc.query("""SELECT c.id,c.owner_id,c.account_id,c.conversation_id,c.received_at,
                    c.outgoing,c.summary_json FROM mail_cache c WHERE c.id>? AND c.detached=FALSE
                    AND NOT EXISTS (SELECT 1 FROM mail_contact x WHERE x.cache_id=c.id)
                    ORDER BY c.id LIMIT 500 FOR UPDATE""",ResultSetExtractor { rs ->
                    var rows = 0
                    while (rs.next()) {
                        rows++
                        after = rs.getString(1)
                        val json = rs.getString(7)
                        val summary = runCatching { mapper.readValue(json,MessageSummary::class.java) }.getOrNull() ?: continue
                        val candidates = ConversationKeys.candidateContacts(summary)
                        if (candidates.isEmpty()) continue
                        for (person in candidates) contacts.add(arrayOf(after,ConversationKeys.contact(person.email),
                            rs.getString(2),rs.getString(3),rs.getString(4),rs.getLong(5),rs.getBoolean(6),
                            summary.unread,summary.hiddenFromContacts,person.accountAddress,
                            person.email.take(254),person.name.take(200)))
                        indexed++
                    }
                    rows
                },after)
                for (batch in contacts.chunked(500)) jdbc.batchUpdate("""INSERT INTO mail_contact(cache_id,contact_id,
                    owner_id,account_id,conversation_id,received_at,outgoing,unread,in_trash,own_account,contact_email,
                    contact_name) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)""",batch)
                size
            }
            if (count != 500) return indexed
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
            if (unreadOnly) append(""" AND unread=TRUE AND outgoing=FALSE
                AND EXISTS (SELECT 1 FROM mail_membership m WHERE m.cache_id=mail_contact.cache_id AND m.folder_role='inbox')
                AND NOT EXISTS (SELECT 1 FROM mail_rule_job j WHERE j.cache_id=mail_contact.cache_id)""")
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
            FROM mail_cache WHERE owner_id=? AND detached=FALSE ORDER BY owner_id,received_at DESC,id LIMIT 5000""",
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
            FROM mail_cache WHERE owner_id=? AND detached=FALSE AND id=?""",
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
        val headers = jdbc.query("SELECT summary_json FROM mail_cache WHERE owner_id=? AND detached=FALSE AND account_id=? ORDER BY owner_id,account_id,received_at DESC LIMIT 5000",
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
    /** A vanished IMAP UID establishes loss of that position only. Keep the body and
     * identity out of live views until a subsequent provider read can locate it. */
    @org.springframework.transaction.annotation.Transactional
    @Synchronized
    fun detach(owner: String, account: String, locators: Set<String>) {
        val keys = locations.find(owner,account,locators).values.distinct()
        for (batch in keys.chunked(500)) {
            val params = batch.joinToString(",") { "?" }
            jdbc.update("UPDATE mail_cache SET detached=TRUE WHERE owner_id=? AND account_id=? AND id IN ($params)",
                owner,account,*batch.toTypedArray())
            for (table in listOf("mail_contact","mail_membership"))
                jdbc.update("DELETE FROM $table WHERE owner_id=? AND account_id=? AND cache_id IN ($params)",
                    owner,account,*batch.toTypedArray())
        }
        if (keys.isNotEmpty()) changes?.bump(owner)
    }

    fun detachFolderGeneration(owner: String, account: String, folder: String, uidValidity: Long) {
        if (uidValidity <= 0 || folder.isBlank()) return
        val stale = locations.locatorsForGeneration(owner,account,folder,uidValidity)
        if (stale.isNotEmpty()) detach(owner,account,stale)
    }

    @org.springframework.transaction.annotation.Transactional
    @Synchronized
    fun removeMissing(ownerId: String, accountId: String, locators: Set<String>) {
        if (locators.isEmpty()) return
        val missingIds = locations.find(ownerId,accountId,locators.filterNot { it.startsWith("local:") }).values.distinct()
        for (batch in missingIds.chunked(500)) {
            val placeholders = batch.joinToString(",") { "?" }
            for (table in listOf("mail_message_label","mail_message_triage"))
                jdbc.update("DELETE FROM $table WHERE owner_id=? AND message_key IN ($placeholders)",ownerId,*batch.toTypedArray())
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
            for (table in listOf("mail_message_label","mail_message_triage"))
                jdbc.update("DELETE FROM $table WHERE owner_id=? AND message_key IN (?,?)",ownerId,entry.id,locator)
            jdbc.update("DELETE FROM mail_cache WHERE owner_id=? AND account_id=? AND id=?",ownerId,accountId,entry.id)
            changes?.bump(ownerId)
        }
    }
    @org.springframework.transaction.annotation.Transactional
    @Synchronized
    fun relocated(account: StoredAccount, requested: String, moved: MailMove, canonical: String = requested,
                  token: String? = null): MoveReceipt {
        val owner = account.ownerId
        val known = locations.find(owner,account.view.id,listOf(requested,canonical))
        val oldId = if (requested in known) requested else canonical
        val id = known[oldId] ?: return MoveReceipt(null)
        val old = get(owner,id,false,false).summary
        if (old.id != oldId) return MoveReceipt(null)
        // MOVE without COPYUID has no trustworthy new UID. Never reuse the source UID for a write.
        val newId = moved.locator?.let(messageIds::encode) ?: "pending:$id"
        val updated = old.copy(id=newId,folder=moved.folder,folderRoles=moved.roles,inTrash="trash" in moved.roles.values)
        jdbc.update("UPDATE mail_cache SET summary_json=? WHERE owner_id=? AND id=?",mapper.writeValueAsString(updated),owner,id)
        locations.replace(owner,id,updated)
        indexFlags(listOf(id to updated))
        if (newId != oldId) locations.bindMetadata(owner,id,oldId)
        undo.invalidate(id)
        val confirmed = token?.takeIf { moved.locator != null }
        if (confirmed != null) undo.record(account,id,confirmed,newId,moved.previous ?: old.locations(),moved.roles)
        changes?.mail(owner,old,updated)
        return MoveReceipt(updated,confirmed)
    }

    @org.springframework.transaction.annotation.Transactional
    fun purge(owner: String, account: String, locator: String, canonical: String = locator) {
        for (table in listOf("mail_message_label","mail_message_triage")) {
            jdbc.update("DELETE FROM $table WHERE owner_id=? AND message_key IN (?,?)",owner,locator,canonical)
        }
        removeMissing(owner,account,setOf(locator,canonical))
    }

    @org.springframework.transaction.annotation.Transactional
    @Synchronized
    fun purgeConfirmed(owner: String, account: String, locators: List<String>) {
        if (locators.isEmpty()) return
        for (table in listOf("mail_message_label","mail_message_triage"))
            jdbc.update("DELETE FROM $table WHERE owner_id=? AND message_key IN (${locators.joinToString(",") { "?" }})",
                owner,*locators.toTypedArray())
        removeMissing(owner,account,locators.toSet())
    }

    private data class CacheKeys(val id: String, val sourceId: String)
    private data class PreviousMail(val row: CachedMail, val receivedAt: Long, val detached: Boolean = false)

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

    private fun previousRows(ownerId: String, keys: List<CacheKeys>, inputs: List<MessageSummary>): Map<String,PreviousMail> {
        val ids = buildSet<String> {
            for (key in keys) {
                add(key.id)
                add(key.sourceId)
            }
        }
        val headers = cachedHeaders(ownerId)
        val previous = rememberedSummaries(ownerId)
        // Union only indexed keys, then load each header once. An OR between these lookups
        // makes H2 scan every cached message for each incoming batch.
        val hashes = inputs.map { sha256(it.id) }.distinct()
        return jdbc.query("""SELECT c.id,c.account_id,c.conversation_id,c.received_at,c.summary_json,c.outgoing,
            c.participants_json,c.blind_copy,c.detached FROM (
                SELECT id AS cache_id FROM mail_cache WHERE owner_id=? AND id IN (${ids.joinToString(",") { "?" }})
                UNION
                SELECT cache_id FROM mail_membership USE INDEX (membership_hash)
                WHERE owner_id=? AND account_id=? AND locator_hash IN (${hashes.joinToString(",") { "?" }})
            ) matched JOIN mail_cache c ON c.id=matched.cache_id WHERE c.owner_id=?""",
            { rs,_ -> PreviousMail(read(rs,headers,previous),rs.getLong("received_at"),rs.getBoolean("detached")) },
            ownerId,*ids.toTypedArray(),ownerId,inputs.first().accountId,*hashes.toTypedArray(),ownerId)
            .associateBy { it.row.id }
    }

    // Resolve the provider location first. The old hash remains an initial key for compatibility,
    // never proof that two distinct remote objects with the same Message-ID are identical.
    private fun resolveKeys(input: MessageSummary, proposed: CacheKeys, known: Map<String,String>,
        previous: Map<String,PreviousMail>): CacheKeys {
        // Legacy opaque IDs and local sends retain the original sent-copy correlation.
        if (proposed.id != proposed.sourceId || runCatching { messageIds.decode(input.id) }.isFailure) return proposed
        known[input.id]?.let { id ->
            val current = previous[id]?.row?.summary
            if (current?.messageId == input.messageId || current?.messageId == null || input.messageId == null)
                return CacheKeys(id,id)
        }
        val old = previous[proposed.id]?.row?.summary ?: return proposed
        if ((previous[proposed.id]?.detached == true || (old.id.startsWith("pending:") && old.folder == input.folder)) &&
            old.messageId != null && old.from.email == input.from.email && old.subject == input.subject &&
            old.receivedAt == input.receivedAt && old.to == input.to) return proposed
        if (old.id == input.id || old.id.startsWith("local:") || input.id.startsWith("local:") ||
            (old.outgoing && input.outgoing && old.clientRequestId != null && old.clientRequestId == input.clientRequestId))
            return proposed
        val distinct = sha256(input.accountId + "|location|" + input.id)
        return CacheKeys(distinct,distinct)
    }

    @org.springframework.transaction.annotation.Transactional
    @Synchronized
    fun upsert(account: StoredAccount, input: MessageSummary, detail: MessageDetail? = null): CachedMail {
        val candidate = cacheKeys(account.view.id,input,recordedMessageIds(account,listOf(input)))
        val previous = previousRows(account.ownerId,listOf(candidate),listOf(input))
        val known = previous.values.associate { it.row.summary.id to it.row.id }
        val keys = resolveKeys(input,candidate,known,previous)
        return writeSummary(account,input,keys,previous,detail)
    }

    @org.springframework.transaction.annotation.Transactional
    fun upsertSummaries(account: StoredAccount, inputs: List<MessageSummary>, notifyNewMail: Boolean = false,
                        processRules: Boolean = notifyNewMail, onStored: ((CachedMail) -> Unit)? = null) {
        // Older unread messages can extend a snapshot beyond the recent-message limit.
        for (batch in inputs.chunked(500)) {
            synchronized(this) {
                val recorded = recordedMessageIds(account,batch)
                val entries = batch.map { it to cacheKeys(account.view.id,it,recorded) }
                val previous = previousRows(account.ownerId,entries.map { it.second },batch).toMutableMap()
                val known = previous.values.associate { it.row.summary.id to it.row.id }.toMutableMap()
                for ((input,candidate) in entries) {
                    val keys = resolveKeys(input,candidate,known,previous)
                    known[input.id] = keys.id
                    val row = writeSummary(account,input,keys,previous,notifyNewMail=notifyNewMail,processRules=processRules)
                    previous[keys.id] = PreviousMail(row,row.summary.receivedAt)
                    if (keys.sourceId != keys.id) previous.remove(keys.sourceId)
                    onStored?.invoke(row)
                }
            }
        }
    }

    private fun reopenForArrival(owner: String, summary: MessageSummary) {
        if (summary.outgoing || summary.hiddenFromContacts || "inbox" !in summary.locations().values) return
        val contacts = ConversationKeys.candidates(summary).map(ConversationKeys::contact)
        if (contacts.isNotEmpty()) jdbc.batchUpdate("""UPDATE conversation_preference SET archived_at=NULL
            WHERE owner_id=? AND conversation_id=? AND archived_at IS NOT NULL AND archived_at<?""",
            contacts.map { arrayOf<Any>(owner,it,summary.receivedAt) })
    }

    // Releasing a job must itself change the revision, even if no rule matched.
    @org.springframework.transaction.annotation.Transactional
    fun finishRules(owner: String, key: String, deliver: Boolean, notify: Boolean) {
        if (jdbc.update("DELETE FROM mail_rule_job WHERE cache_id=? AND owner_id=?",key,owner) == 0) return
        val entry = try { get(owner,key,false,false) } catch (_: ApiException) { null }
        if (entry == null) { changes?.bump(owner); return }
        if (deliver) {
            reopenForArrival(owner,entry.summary)
            if (notify) notifyIncoming(owner,entry)
        }
        changes?.mail(owner,entry.summary)
    }

    fun settledInbox(owner: String, account: String, messages: List<MessageSummary>): List<MessageSummary> {
        if (messages.isEmpty()) return messages
        val pending = jdbc.queryForList("""SELECT m.locator_id FROM mail_rule_job j
            JOIN mail_membership m ON m.cache_id=j.cache_id WHERE j.owner_id=? AND j.account_id=?""",
            String::class.java,owner,account).toHashSet()
        return messages.filterNot { it.hiddenFromContacts || it.id in pending }
    }

    private fun notifyIncoming(owner: String, entry: CachedMail) {
        val summary = entry.summary
        if (summary.unread && !summary.outgoing && !summary.hiddenFromContacts && "inbox" in summary.locations().values) {
            mobilePush?.enqueue(owner,entry)
            webhookPush?.enqueue(owner,entry)
        }
    }

    private fun extractMailSnippet(bodyText: String?, bodyHtml: String?): String? =
        extractCleanMailSnippet(bodyText, bodyHtml)

    private fun writeSummary(account: StoredAccount, input: MessageSummary, keys: CacheKeys,
        previous: Map<String,PreviousMail>, detail: MessageDetail? = null, notifyNewMail: Boolean = false, processRules: Boolean = false): CachedMail {
        val (id,sourceId) = keys
        val existing = previous[id]
        val previousSummary = existing?.row?.summary
        // Providers may omit Bcc from their Sent copy. Never turn that private conversation into reply-all.
        // A Sent message remains outgoing when its Archive folder is refreshed.
        val sent = input.outgoing || (previousSummary?.outgoing == true &&
            (previousSummary.id == input.id || previousSummary.id.startsWith("pending:")) &&
            "inbox" !in input.locations().values)
        val summary = input.copy(
            outgoing=sent,
            bcc=if (sent && previousSummary?.outgoing == true && input.bcc.isEmpty()) previousSummary.bcc else input.bcc,
            attachmentNames=input.attachmentNames ?: previousSummary?.attachmentNames,
            snippet=input.snippet ?: previousSummary?.snippet,
        )
        val people = ConversationKeys.participants(account.view,summary)
        val blind = summary.bcc.isNotEmpty()
        val conversation = ConversationKeys.conversation(account.view.id,people,blind)
        val row = CachedMail(id,conversation,summary,summary.outgoing,people,blind,detail)
        if (existing == null || existing.detached || existing.row != row || existing.receivedAt != summary.receivedAt) {
            val reindex = existing == null || existing.detached || detail != null ||
                searchableChanged(existing.row.summary,summary)
            val args = arrayOf<Any?>(conversation,summary.receivedAt,mapper.writeValueAsString(summary),detail?.let(mapper::writeValueAsString),
                summary.outgoing,mapper.writeValueAsString(people),blind)
            val bodyStamp = if (detail == null) "" else "body_cached_at=" + System.currentTimeMillis() + ","
            val indexReset = if (reindex) "search_ready=FALSE," else ""
            fun update() = jdbc.update("UPDATE mail_cache SET detached=FALSE," + indexReset + bodyStamp + "conversation_id=?,received_at=?,summary_json=?,detail_json=COALESCE(?,detail_json),outgoing=?,participants_json=?,blind_copy=? WHERE owner_id=? AND id=?",
                *args,account.ownerId,id)
            fun insert() = jdbc.update("INSERT INTO mail_cache(conversation_id,received_at,summary_json,detail_json,outgoing,participants_json,blind_copy,owner_id,id,account_id) VALUES(?,?,?,?,?,?,?,?,?,?)",
                *args,account.ownerId,id,account.view.id)
            var inserted = false
            if (existing == null) {
                try {
                    insert()
                    inserted = true
                } catch (conflict: DuplicateKeyException) {
                    // Another server can insert this row after the batch lookup.
                    if (update() == 0) throw conflict
                }
            } else if (update() == 0) {
                insert()
            }
            if (inserted && detail != null)
                jdbc.update("UPDATE mail_cache SET body_cached_at=? WHERE id=?",System.currentTimeMillis(),id)
            if (previousSummary != null && previousSummary.id != summary.id)
                locations.bindMetadata(account.ownerId,id,previousSummary.id)
            locations.replace(account.ownerId,id,summary,inserted)
            var queued = 0
            if (inserted && sourceId !in previous && (notifyNewMail || processRules) &&
                "inbox" in summary.locations().values && !summary.hiddenFromContacts && !summary.outgoing) {
                // Enqueue atomically with the first insertion. Never apply new rules to history backfills.
                queued = jdbc.update("""INSERT INTO mail_rule_job(cache_id,owner_id,account_id,account_version,queued_at,notify_new)
                    SELECT ?,?,?,?,?,? WHERE EXISTS(SELECT 1 FROM mail_rule WHERE owner_id=? AND enabled=TRUE AND created_at<=?)""",
                    id,account.ownerId,account.view.id,account.view.updatedAt,System.currentTimeMillis(),notifyNewMail,
                    account.ownerId,summary.receivedAt)
                if (queued == 0 && notifyNewMail) notifyIncoming(account.ownerId,row)
            }
            if (inserted && queued == 0 && sourceId !in previous) reopenForArrival(account.ownerId,summary)
            // Flag-only changes keep the same index rows and update their flags.
            if (existing == null || existing.detached || existing.receivedAt != summary.receivedAt || existing.row.conversationId != conversation ||
                existing.row.outgoing != summary.outgoing ||
                ConversationKeys.candidateContacts(existing.row.summary) != ConversationKeys.candidateContacts(summary))
                indexContacts(account.ownerId,id,summary)
            else indexFlags(listOf(id to summary))
            changes?.mail(account.ownerId,previousSummary ?: summary,summary)
        }
        if (sourceId != id && sourceId in previous) {
            jdbc.update("DELETE FROM mail_cache WHERE id=? AND owner_id=? AND account_id=?",sourceId,account.ownerId,account.view.id)
        }
        return row
    }
    private fun searchableChanged(previous: MessageSummary, current: MessageSummary): Boolean =
        previous.subject != current.subject ||
            previous.from != current.from ||
            previous.to != current.to ||
            previous.cc != current.cc ||
            previous.bcc != current.bcc ||
            previous.replyTo != current.replyTo ||
            previous.attachmentNames != current.attachmentNames ||
            previous.snippet != current.snippet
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
    // A body read runs outside the mailbox lock. Never recreate a position that moved or
    // disappeared during the remote fetch, or restore stale JMAP memberships and flags.
    @org.springframework.transaction.annotation.Transactional
    @Synchronized
    fun storeFetchedDetail(account: StoredAccount, expectedKey: String?, detail: MessageDetail) {
        if (expectedKey == null) {
            upsert(account,detail.summary,detail)
            return
        }
        val current = get(account.ownerId,expectedKey,false,false).summary
        if (current.id != detail.summary.id || current.accountId != account.view.id) return
        cacheDetail(account.ownerId,expectedKey,detail.copy(summary=current),updateSummary=false)
    }

    @Synchronized
    fun cacheDetail(ownerId: String, id: String, detail: MessageDetail, updateSummary: Boolean = true) {
        if (!updateSummary) {
            val updated = jdbc.update("UPDATE mail_cache SET search_ready=FALSE,body_cached_at=?,detail_json=? WHERE owner_id=? AND id=?",
                System.currentTimeMillis(),mapper.writeValueAsString(detail),ownerId,id)
            // A driver can report zero changed rows for an identical body.
            if (updated == 0) get(ownerId,id,includeDetail=false,includeParticipantMetadata=false)
            return
        }
        val current=get(ownerId,id,includeDetail=false,includeParticipantMetadata=false).summary
        if (current.id != detail.summary.id) return
        val merged=detail.copy(summary=detail.summary.copy(starred=current.starred,inTrash=current.inTrash,
            folder=current.folder,folderRoles=current.folderRoles))
        jdbc.update("UPDATE mail_cache SET search_ready=FALSE,body_cached_at=?,detail_json=?,summary_json=? WHERE owner_id=? AND id=?",
            System.currentTimeMillis(),mapper.writeValueAsString(merged),mapper.writeValueAsString(merged.summary),ownerId,id)
        // A fetched body can carry fuller recipient headers than the stored summary.
        if (ConversationKeys.candidateContacts(current) != ConversationKeys.candidateContacts(merged.summary))
            indexContacts(ownerId,id,merged.summary)
        else indexFlags(listOf(id to merged.summary))
        changes?.mail(ownerId,current,merged.summary)
    }
    @Synchronized
    fun flags(ownerId: String, id: String, starred: Boolean? = null, inTrash: Boolean? = null, unread: Boolean? = null): MessageSummary {
        val old=get(ownerId,id,includeDetail=false,includeParticipantMetadata=false).summary
        val summary=old.copy(starred=starred ?: old.starred,inTrash=inTrash ?: old.inTrash,unread=unread ?: old.unread)
        jdbc.update("UPDATE mail_cache SET summary_json=? WHERE owner_id=? AND id=?",mapper.writeValueAsString(summary),ownerId,id)
        indexFlags(listOf(id to summary))
        changes?.mail(ownerId,old,summary)
        return summary
    }

    /** Enrich summaries with clean body preview snippets from cached detail_json when missing. */
    fun hydrateSnippets(ownerId: String, summaries: List<MessageSummary>): List<MessageSummary> {
        if (summaries.isEmpty()) return summaries
        val missing = summaries.filter { it.snippet.isNullOrBlank() }
        if (missing.isEmpty()) return summaries
        val byCacheId = missing.groupBy { it.accountId }.flatMap { (account,items) ->
            val keys = locations.find(ownerId,account,items.map { it.id })
            items.mapNotNull { item -> keys[item.id]?.let { it to item } }
        }.toMap()
        val queryIds = byCacheId.keys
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
                        val target = byCacheId[cid]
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

    /** Fast MySQL/H2 cache read for INBOX listings without blocking on remote IMAP. */
    fun cachedInbox(
        ownerId: String,
        activeAccountIds: Set<String>,
        accountId: String?,
        folder: String,
        limit: Int,
    ): List<MessageSummary> {
        if (!folder.equals("INBOX",true) || activeAccountIds.isEmpty() || limit <= 0) return emptyList()
        val accounts = activeAccountIds.filter { accountId == null || it == accountId }
        if (accounts.isEmpty()) return emptyList()
        val rows = jdbc.query("""SELECT c.id,c.account_id,c.conversation_id,c.summary_json,c.outgoing
            FROM mail_membership m JOIN mail_cache c ON m.cache_id=c.id
            WHERE m.owner_id=? AND m.folder_role='inbox' AND c.detached=FALSE
              AND NOT EXISTS (SELECT 1 FROM mail_rule_job j WHERE j.cache_id=c.id)
              AND NOT EXISTS (SELECT 1 FROM mail_membership h WHERE h.cache_id=c.id AND h.folder_role IN ('trash','junk'))
              AND m.account_id IN (${accounts.joinToString(",") { "?" }})
            ORDER BY m.owner_id,m.folder_role,m.received_at DESC,m.cache_id LIMIT ?""",
            { rs,_ -> read(rs,mapper.readValue(rs.getString("summary_json"),MessageSummary::class.java),false) },
            ownerId,*accounts.toTypedArray(),limit).filterNot { it.summary.hiddenFromContacts }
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

    /** Return the newest INBOX rows for one account that do not have a cached body yet. */
    fun uncachedRecentInbox(ownerId: String, accountId: String, limit: Int): List<Pair<String, MessageSummary>> {
        if (limit <= 0) return emptyList()
        return jdbc.query(
            """SELECT c.id, c.summary_json
            FROM mail_membership m JOIN mail_cache c ON m.cache_id=c.id
            WHERE m.owner_id=? AND m.account_id=? AND m.folder_role='inbox'
              AND c.detached=FALSE AND c.detail_json IS NULL
              AND NOT EXISTS (SELECT 1 FROM mail_rule_job j WHERE j.cache_id=c.id)
              AND NOT EXISTS (SELECT 1 FROM mail_membership h WHERE h.cache_id=c.id AND h.folder_role IN ('trash','junk'))
            ORDER BY m.owner_id,m.folder_role,m.received_at DESC,m.cache_id LIMIT ?""",
            { rs, _ ->
                val id = rs.getString(1)
                val summary = runCatching { mapper.readValue(rs.getString(2), MessageSummary::class.java) }.getOrNull()
                if (summary == null || summary.hiddenFromContacts ||
                    summary.id.startsWith("local:") || summary.id.startsWith("pending:")
                ) null else id to summary
            },
            ownerId,
            accountId,
            limit,
        ).filterNotNull()
    }

    /** O(1) lookup of a cached body by encoded message summary ID, preserving latest summary flags. */
    fun pendingDetail(owner: String, id: String): MessageDetail {
        val entry = get(owner,id.removePrefix("pending:"),true,false)
        if (entry.summary.id != id || entry.summary.hiddenFromContacts || entry.detail == null)
            throw ApiException(409,"请刷新目标文件夹，等待原邮箱确认邮件位置")
        return entry.detail
    }

    fun cachedDetailBySummaryId(ownerId: String, accountId: String, summaryId: String): MessageDetail? {
        val cacheId = locations.find(ownerId,accountId,listOf(summaryId))[summaryId] ?: return null
        val summary = get(ownerId,cacheId,false,false).summary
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
        val cacheId = locations.find(ownerId,accountId,listOf(summaryId))[summaryId] ?: return
        runCatching { flags(ownerId, cacheId, starred = starred, unread = unread) }
    }

    @Synchronized
    fun markRead(ownerId: String, entries: List<CachedMail>) {
        if (entries.isEmpty()) return
        jdbc.batchUpdate("UPDATE mail_cache SET summary_json=? WHERE owner_id=? AND account_id=? AND id=?",
            entries.map { arrayOf<Any>(mapper.writeValueAsString(it.summary.copy(unread=false)),ownerId,it.summary.accountId,it.id) })
        indexFlags(entries.map { it.id to it.summary.copy(unread=false) })
        changes?.mail(ownerId,*entries.map { it.summary }.toTypedArray())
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

    /** Fast local full-text search across cached summaries and cached bodies (supports quoted phrases, -negation, from:, to:, subject:, filename:, label:, has:attachment, is:unread/read/starred, in:..., after:, before:, newer_than:, older_than:). */
    fun search(
        ownerId: String,
        rawQuery: String,
        accountId: String? = null,
        hasAttachment: Boolean = false,
        unreadOnly: Boolean = false,
        limit: Int = 50,
    ): List<MessageSummary> {
        if (rawQuery.length > 500) throw ApiException(400,"搜索条件最多 500 字")
        val capped = limit.coerceIn(1, 100)
        val parsed = MailQueryParser.parse(rawQuery, hasAttachment = hasAttachment, unreadOnly = unreadOnly)
        if ((parsed.requireUnread && parsed.excludeUnread) ||
            (parsed.requireStarred && parsed.excludeStarred) ||
            (parsed.requireAttachment && parsed.excludeAttachment) ||
            (parsed.afterMs != null && parsed.beforeMs != null && parsed.afterMs >= parsed.beforeMs)
        ) {
            return emptyList()
        }

        val requiredLabelKeySets = mutableListOf<Set<String>>()
        val excludedLabelKeys = mutableSetOf<String>()
        if (parsed.labelTerms.isNotEmpty() || parsed.excludedLabelTerms.isNotEmpty()) {
            val labels = jdbc.query(
                "SELECT id,name FROM mail_label WHERE owner_id=?",
                { rs, _ -> rs.getString(1) to rs.getString(2) },
                ownerId,
            )
            fun keysForLabelTerm(term: String): Set<String> {
                val ids = labels.filter { (id, name) ->
                    id.equals(term, true) || name.equals(term, true)
                }.map { it.first }
                if (ids.isEmpty()) return emptySet()
                val placeholders = ids.joinToString(",") { "?" }
                return jdbc.queryForList(
                    "SELECT message_key FROM mail_message_label WHERE owner_id=? AND label_id IN ($placeholders)",
                    String::class.java,
                    ownerId,
                    *ids.toTypedArray(),
                ).toSet()
            }
            for (lt in parsed.labelTerms) {
                val keys = keysForLabelTerm(lt)
                if (keys.isEmpty()) return emptyList()
                requiredLabelKeySets += keys
            }
            for (elt in parsed.excludedLabelTerms) {
                excludedLabelKeys += keysForLabelTerm(elt)
            }
        }

        val folderRole = parsed.folderRole
        val grams = (parsed.terms + parsed.fromTerms + parsed.toTerms + parsed.subjectTerms + parsed.filenameTerms)
            .flatMap { searchIndex.grams(ownerId, it, cap = 0) }.distinct().take(12)
        // A small folder or unread subset can narrow a query even while the search index is rebuilding.
        val scope = folderRole?.takeUnless { it == "anywhere" }
        val folderKeys = scope?.let {
            val keySql = buildString {
                append("SELECT cache_id FROM mail_membership WHERE owner_id=? AND folder_role=?")
                if (!accountId.isNullOrBlank()) append(" AND account_id=?")
                if (parsed.requireUnread) append(" AND unread=TRUE")
                if (parsed.requireStarred) append(" AND starred=TRUE")
                append(" LIMIT 501")
            }
            val keyParams = listOfNotNull(ownerId, it, accountId?.takeIf { a -> a.isNotBlank() })
            jdbc.queryForList(keySql, String::class.java, *keyParams.toTypedArray())
                .takeIf { keys -> keys.size <= 500 }?.toSet()
        }
        val candidates = folderKeys ?: if (grams.isEmpty()) null else searchIndex.candidates(ownerId, grams)
        if (candidates != null && candidates.isEmpty()) return emptyList()
        val needsDetail = parsed.terms.isNotEmpty() ||
            parsed.excludedTerms.isNotEmpty() ||
            parsed.requireAttachment ||
            parsed.excludeAttachment ||
            parsed.filenameTerms.isNotEmpty() ||
            parsed.excludedFilenameTerms.isNotEmpty()
        val args = mutableListOf<Any>(ownerId)
        val sql = buildString {
            append("SELECT id,received_at,summary_json, ")
            append(if (!needsDetail) "NULL" else "detail_json")
            append(" FROM mail_cache WHERE owner_id=? AND detached=FALSE")
            if (!accountId.isNullOrBlank()) {
                append(" AND account_id=?")
                args.add(accountId)
            }
            if (parsed.afterMs != null) {
                append(" AND received_at>=?")
                args.add(parsed.afterMs)
            }
            if (parsed.beforeMs != null) {
                append(" AND received_at<?")
                args.add(parsed.beforeMs)
            }
            if (candidates != null) {
                append(" AND id IN (${candidates.joinToString(",") { "?" }})")
                args.addAll(candidates)
            }
            if (scope != null) {
                append(" AND EXISTS (SELECT 1 FROM mail_membership m WHERE m.cache_id=mail_cache.id AND m.folder_role=?)")
                args.add(scope)
                if (scope == "inbox") {
                    append(" AND NOT EXISTS (SELECT 1 FROM mail_rule_job j WHERE j.cache_id=mail_cache.id)")
                }
            }
            if (parsed.requireUnread || parsed.requireStarred) {
                append(" AND EXISTS (SELECT 1 FROM mail_membership m WHERE m.cache_id=mail_cache.id")
                if (parsed.requireUnread) append(" AND m.unread=TRUE")
                if (parsed.requireStarred) append(" AND m.starred=TRUE")
                append(")")
            }
        }
        // Seek past the previous page while old mail is still waiting for indexing. Include the
        // owner prefix so the order exactly matches mail_cache_owner_recent on H2.
        val order = " ORDER BY owner_id,received_at DESC,id LIMIT 100"
        val next = " AND received_at<=? AND (received_at<? OR id>?)"
        val matches = mutableListOf<MessageSummary>()
        var lastAt = 0L
        var lastId: String? = null
        do {
            var count = 0
            val page = if (lastId == null) sql else sql + next
            val params = if (lastId == null) args else args + listOf(lastAt, lastAt, lastId)
            jdbc.query(page + order, ResultSetExtractor { rs ->
                while (rs.next() && matches.size < capped) {
                    count++
                    val cacheId = rs.getString(1)
                    lastId = cacheId
                    lastAt = rs.getLong(2)
                    val summaryJson = rs.getString(3)
                    val summary = runCatching { mapper.readValue(summaryJson, MessageSummary::class.java) }.getOrNull() ?: continue
                    if (summary.hiddenFromContacts && folderRole !in setOf("trash", "junk", "anywhere")) continue
                    if (parsed.afterMs != null && summary.receivedAt < parsed.afterMs) continue
                    if (parsed.beforeMs != null && summary.receivedAt >= parsed.beforeMs) continue
                    if (requiredLabelKeySets.isNotEmpty() || excludedLabelKeys.isNotEmpty()) {
                        val msgKeys = listOfNotNull(cacheId, summary.id, summary.messageId)
                        if (requiredLabelKeySets.any { set -> msgKeys.none { it in set } }) continue
                        if (excludedLabelKeys.isNotEmpty() && msgKeys.any { it in excludedLabelKeys }) continue
                    }
                    val needsAttachmentNames = parsed.requireAttachment ||
                        parsed.excludeAttachment ||
                        parsed.filenameTerms.isNotEmpty() ||
                        parsed.excludedFilenameTerms.isNotEmpty()
                    val detailJson = if (needsDetail) rs.getString(4) else null
                    val result = if (needsAttachmentNames && summary.attachmentNames == null) {
                        val names = runCatching {
                            detailJson?.let { json ->
                                mapper.readTree(json).path("attachments").filterNot { it.path("inline").asBoolean() }
                                    .map { it.path("name").asText("") }
                            }
                        }.getOrNull()
                        summary.copy(attachmentNames = names)
                    } else summary
                    val attachNames = result.attachmentNames.orEmpty()
                    if (parsed.requireUnread && (!summary.unread || summary.outgoing)) continue
                    if (parsed.excludeUnread && summary.unread && !summary.outgoing) continue
                    if (parsed.requireStarred && !summary.starred) continue
                    if (parsed.excludeStarred && summary.starred) continue
                    if (parsed.requireAttachment && attachNames.isEmpty()) continue
                    if (parsed.excludeAttachment && attachNames.isNotEmpty()) continue
                    if (parsed.filenameTerms.any { ft -> attachNames.none { it.contains(ft, true) } }) continue
                    if (parsed.excludedFilenameTerms.any { ft -> attachNames.any { it.contains(ft, true) } }) continue
                    if (parsed.fromTerms.any { ft ->
                            !summary.from.email.contains(ft, true) && !summary.from.name.contains(ft, true)
                        }) continue
                    if (parsed.excludedFromTerms.any { ft ->
                            summary.from.email.contains(ft, true) || summary.from.name.contains(ft, true)
                        }) continue
                    val recipients = summary.to + summary.cc
                    if (parsed.toTerms.any { tt ->
                            recipients.none { it.email.contains(tt, true) || it.name.contains(tt, true) }
                        }) continue
                    if (parsed.excludedToTerms.any { tt ->
                            recipients.any { it.email.contains(tt, true) || it.name.contains(tt, true) }
                        }) continue
                    if (parsed.subjectTerms.any { st -> !summary.subject.contains(st, true) }) continue
                    if (parsed.excludedSubjectTerms.any { st -> summary.subject.contains(st, true) }) continue
                    if (parsed.terms.isNotEmpty() || parsed.excludedTerms.isNotEmpty()) {
                        val haystack = runCatching { searchIndex.content(summary, detailJson) }
                            .getOrElse { searchIndex.content(summary, null) }
                        if (parsed.terms.any { it !in haystack }) continue
                        if (parsed.excludedTerms.any { it in haystack }) continue
                    }
                    matches += result
                }
            }, *params.toTypedArray())
        } while (count == 100 && matches.size < capped)
        return hydrateSnippets(ownerId, matches)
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

private val SNIPPET_INVISIBLE_CHARS = Regex("[\u034F\u200B-\u200F\uFEFF\u00AD\u061C]")
private val SNIPPET_DIVIDER_LINE = Regex("^[=\\-_~*•·━─═+|:#]{3,}$")
private val SNIPPET_INLINE_DIVIDERS = Regex("[=\\-_~*━─═]{4,}")
private val SNIPPET_BRACKET_IMAGE = Regex("\\[(?:image|cid|logo|icon|img)[^\\]]*\\]", RegexOption.IGNORE_CASE)
private val SNIPPET_BARE_URL = Regex("<?https?://[^\\s>]+>?", RegexOption.IGNORE_CASE)
private val SNIPPET_LOGO_ALT_LINE = Regex("^[\\w\\s.&-]{1,40}\\b(?:horizontal\\s+)?(?:logo|wordmark|banner|header\\s+image|brand\\s+icon)\\.?$", RegexOption.IGNORE_CASE)
private val SNIPPET_HIDDEN_STYLE = Regex("(?:display\\s*:\\s*none|visibility\\s*:\\s*hidden|opacity\\s*:\\s*0(?:\\D|$)|max-height\\s*:\\s*0(?:px|em|rem|%)?(?:;|\\s|$)|font-size\\s*:\\s*0(?:px|pt|em|rem)?(?:;|\\s|$))", RegexOption.IGNORE_CASE)

internal fun extractCleanMailSnippet(bodyText: String?, bodyHtml: String?): String? {
    val raw = bodyText?.takeIf { it.isNotBlank() }
        ?: bodyHtml?.takeIf { it.isNotBlank() }?.let { html ->
            val doc = org.jsoup.Jsoup.parse(html)
            doc.select("style,script,head,title,noscript,img,svg").remove()
            doc.select("[style]").filter { el -> SNIPPET_HIDDEN_STYLE.containsMatchIn(el.attr("style")) }.forEach { it.remove() }
            doc.body()?.text() ?: doc.text()
        }
        ?: return null
    val cleaned = raw
        .replace(SNIPPET_INVISIBLE_CHARS, "")
        .lines()
        .map { it.trim() }
        .filter { line ->
            line.isNotEmpty() &&
                !line.startsWith(">") &&
                !SNIPPET_DIVIDER_LINE.matches(line) &&
                !SNIPPET_LOGO_ALT_LINE.matches(line)
        }
        .joinToString(" ")
        .replace(SNIPPET_BRACKET_IMAGE, " ")
        .replace(SNIPPET_BARE_URL, " ")
        .replace(SNIPPET_INLINE_DIVIDERS, " ")
        .replace(Regex("\\s+"), " ")
        .trim()
    if (cleaned.isEmpty()) return null
    return if (cleaned.length <= 160) cleaned else cleaned.take(159).trimEnd() + "…"
}

