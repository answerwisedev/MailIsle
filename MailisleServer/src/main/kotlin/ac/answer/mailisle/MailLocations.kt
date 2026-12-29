package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.core.ResultSetExtractor
import org.springframework.jdbc.support.JdbcTransactionManager
import org.springframework.transaction.support.TransactionTemplate

data class FolderCheckpoint(val folder: String, val position: InboxPosition? = null,
    val modSeq: Long? = null, val jmapState: String? = null, val firstUid: Long? = null)

internal fun MessageSummary.locations(): Map<String,String> {
    if (folderRoles.isNotEmpty()) return folderRoles
    val role = when {
        inTrash -> "trash"
        folder.equals("INBOX",true) -> "inbox"
        folder.lowercase() in setOf("archive","archives","all mail","归档","已归档","所有邮件","全部邮件") -> "archive"
        folder.lowercase() in setOf("spam","junk","junk e-mail","junk email","bulk mail","垃圾邮件","广告邮件") -> "junk"
        folder.lowercase() in setOf("draft","drafts","草稿","草稿箱") -> "drafts"
        outgoing -> "sent"
        else -> "custom"
    }
    return mapOf(folder to role)
}

internal val MessageSummary.hiddenFromContacts: Boolean
    get() = inTrash || locations().values.any { it == "trash" || it == "junk" }

/** Rebuildable index. Keep the original row ID, including local sends and already linked attachments. */
internal class MailLocations(private val jdbc: JdbcTemplate, private val mapper: ObjectMapper) {
    private val ids = MessageIds(mapper)
    private val tx = TransactionTemplate(JdbcTransactionManager(requireNotNull(jdbc.dataSource)))

    init {
        ensureColumn(jdbc,"mail_cache","detached","BOOLEAN NOT NULL DEFAULT FALSE")
        ensureColumn(jdbc,"conversation_preference","archived_at","BIGINT")
        ensureColumn(jdbc,"mailbox_sync_state","window_min_uid","BIGINT")
        jdbc.execute("SELECT window_min_uid FROM mailbox_sync_state WHERE 1=0")
        // Do not start with a partially upgraded schema if ALTER privileges were missing.
        jdbc.execute("SELECT archived_at FROM conversation_preference WHERE 1=0")
        ensureIndexes(jdbc,"mail_membership",mapOf(
            "membership_locator" to "owner_id,account_id,locator_hash",
            // H2 can seek an IN list only on the leading column of an index.
            "membership_hash" to "locator_hash",
            "membership_folder" to "account_id,folder_key,uid_validity,remote_uid",
            "membership_recent" to "owner_id,folder_role,received_at DESC,cache_id"
        ))
        backfill()
    }

    // Earlier versions classified some localized system folders as custom. Respect explicit JMAP roles.
    fun migrateLegacyRoles() {
        var after = ""
        while (true) {
            val rows = jdbc.query("""SELECT m.cache_id,m.folder_path,c.summary_json FROM mail_membership m
                JOIN mail_cache c ON c.id=m.cache_id WHERE m.cache_id>? AND m.folder_role='custom' AND LOWER(m.folder_path)
                IN ('draft','drafts','草稿','草稿箱','junk e-mail','junk email','bulk mail','广告邮件','all mail','已归档','所有邮件')
                ORDER BY m.cache_id LIMIT 250""",
                { rs,_ -> Triple(rs.getString(1),rs.getString(2),rs.getString(3)) },after)
            if (rows.isEmpty()) return
            tx.executeWithoutResult {
                for ((id,path,json) in rows) {
                    val summary = runCatching { mapper.readValue(json,MessageSummary::class.java) }.getOrNull() ?: continue
                    if (summary.folderRoles.isNotEmpty() || summary.folder != path) continue
                    val role = summary.locations()[path] ?: continue
                    jdbc.update("UPDATE mail_membership SET folder_role=? WHERE cache_id=? AND folder_key=?",role,id,sha256(path))
                    if (summary.hiddenFromContacts) jdbc.update("UPDATE mail_contact SET in_trash=TRUE WHERE cache_id=?",id)
                }
            }
            after = rows.last().first
        }
    }

    private fun backfill() {
        var after = ""
        do {
            val rows = jdbc.query("""SELECT c.id,c.owner_id,c.summary_json FROM mail_cache c WHERE c.detached=FALSE AND c.id>?
                AND NOT EXISTS (SELECT 1 FROM mail_membership m WHERE m.cache_id=c.id)
                ORDER BY c.id LIMIT 250""",ResultSetExtractor { rs ->
                buildList { while (rs.next()) add(Triple(rs.getString(1),rs.getString(2),rs.getString(3))) }
            },after).orEmpty()
            if (rows.isEmpty()) return
            tx.executeWithoutResult {
                val parsed = rows.mapNotNull { (id,owner,json) ->
                    runCatching { mapper.readValue(json,MessageSummary::class.java) }.getOrNull()?.let { Triple(id,owner,it) }
                }
                insertLocations(parsed.flatMap { (id,owner,summary) -> locationRows(owner,id,summary) })
                // Most old messages have no overrides. Probe their keys once per owner and page.
                for ((owner,items) in parsed.groupBy { it.second }) {
                    val locators = items.map { it.third.id }.filter { it.length <= 255 }.distinct()
                    if (locators.isEmpty()) continue
                    val params = locators.joinToString(",") { "?" }
                    val saved = listOf("mail_message_label","mail_message_triage").flatMap { table ->
                        jdbc.queryForList("SELECT message_key FROM $table WHERE owner_id=? AND message_key IN ($params)",
                            String::class.java,owner,*locators.toTypedArray())
                    }.toSet()
                    for ((id,_,summary) in items) if (summary.id in saved) bindMetadata(owner,id,summary.id)
                }
                val hidden = parsed.filter { it.third.hiddenFromContacts }.map { arrayOf<Any>(it.first,it.second) }
                if (hidden.isNotEmpty())
                    jdbc.batchUpdate("UPDATE mail_contact SET in_trash=TRUE WHERE cache_id=? AND owner_id=?",hidden)
            }
            after = rows.last().first
        } while (rows.size == 250)
    }

    /** Older clients keyed preferences by the wire locator, which changes on an IMAP move. */
    fun bindMetadata(owner: String, id: String, locator: String) {
        if (locator == id || locator.length > 255) return
        val labels = jdbc.queryForList("SELECT label_id FROM mail_message_label WHERE owner_id=? AND message_key=?",
            String::class.java,owner,locator)
        for (label in labels) {
            jdbc.update("DELETE FROM mail_message_label WHERE owner_id=? AND message_key=? AND label_id=?",owner,id,label)
            jdbc.update("UPDATE mail_message_label SET message_key=? WHERE owner_id=? AND message_key=? AND label_id=?",
                id,owner,locator,label)
        }
        if (jdbc.queryForList("SELECT updated_at FROM mail_message_triage WHERE owner_id=? AND message_key=?",
                Long::class.java,owner,locator).isNotEmpty()) {
            jdbc.update("DELETE FROM mail_message_triage WHERE owner_id=? AND message_key=?",owner,id)
            jdbc.update("UPDATE mail_message_triage SET message_key=? WHERE owner_id=? AND message_key=?",id,owner,locator)
        }
    }

    fun replace(owner: String, id: String, summary: MessageSummary, inserted: Boolean = false) {
        if (!inserted) jdbc.update("DELETE FROM mail_membership WHERE cache_id=? AND owner_id=?",id,owner)
        insertLocations(locationRows(owner,id,summary))
    }

    private fun insertLocations(rows: List<Array<Any?>>) {
        if (rows.isEmpty()) return
        jdbc.batchUpdate("""INSERT INTO mail_membership(cache_id,owner_id,account_id,folder_key,folder_path,
            folder_role,locator_hash,locator_id,uid_validity,remote_uid,received_at,unread,starred,snippet)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",rows)
    }

    private fun locationRows(owner: String, id: String, summary: MessageSummary): List<Array<Any?>> {
        val locator = runCatching { ids.decode(summary.id) }.getOrNull()?.takeIf { it.remoteId == null }
        return summary.locations().map { (path,role) ->
            arrayOf<Any?>(id,owner,summary.accountId,sha256(path),path,role,sha256(summary.id),summary.id,
                locator?.uidValidity,locator?.uid,summary.receivedAt,summary.unread,summary.starred,summary.snippet?.take(512))
        }
    }

    fun find(owner: String, account: String, locators: Collection<String>): Map<String,String> =
        locators.distinct().chunked(500).flatMap { batch ->
            jdbc.query("""SELECT locator_id,cache_id FROM mail_membership USE INDEX (membership_hash) WHERE owner_id=? AND account_id=?
                AND locator_hash IN (${batch.joinToString(",") { "?" }})""",
                { rs,_ -> rs.getString(1) to rs.getString(2) },owner,account,*batch.map(::sha256).toTypedArray())
        }.toMap()

    /** Complete UID window for an observed folder generation, independent of the header LRU. */
    fun missingInWindow(account: StoredAccount, path: String, validity: Long, first: Long, next: Long,
        remote: Set<Long>): Set<String> =
        jdbc.query("""SELECT locator_id,uid_validity,remote_uid FROM mail_membership
            WHERE owner_id=? AND account_id=? AND folder_key=? AND uid_validity IS NOT NULL
            AND (uid_validity<>? OR (remote_uid>=? AND remote_uid<?))""",ResultSetExtractor { rows ->
            buildSet {
                while (rows.next()) {
                    if (rows.getLong(2) != validity || rows.getLong(3) !in remote) add(rows.getString(1))
                }
            }
        },account.ownerId,account.view.id,sha256(path),validity,first,next).orEmpty()

    // On a lost JMAP cursor, revalidate even old reads and non-inbox locations before saving a new baseline.
    fun remotePage(account: StoredAccount, after: String): List<Pair<String,String>> =
        jdbc.query("""SELECT cache_id,MIN(locator_id) FROM mail_membership
            WHERE owner_id=? AND account_id=? AND cache_id>? AND locator_id NOT LIKE 'local:%'
            AND locator_id NOT LIKE 'pending:%' GROUP BY cache_id ORDER BY cache_id LIMIT 250""",
            { rs,_ -> rs.getString(1) to rs.getString(2) },account.ownerId,account.view.id,after)

    fun recent(account: StoredAccount, role: String, limit: Int): List<String> =
        jdbc.query("""SELECT locator_id FROM mail_membership WHERE owner_id=? AND account_id=? AND folder_role=?
            ORDER BY received_at DESC,cache_id LIMIT ?""",{ rs,_ -> rs.getString(1) },
            account.ownerId,account.view.id,role,limit)

    fun checkpoint(account: StoredAccount, folder: String): FolderCheckpoint? =
        jdbc.query("""SELECT uid_validity,next_uid,highest_modseq,jmap_state,window_min_uid FROM mailbox_sync_state
            WHERE account_id=? AND folder_key=? AND account_version=?""",{ rs,_ ->
            val next = rs.getLong(2)
            FolderCheckpoint(folder,if (next > 0) InboxPosition(rs.getLong(1),next) else null,
                rs.getLong(3).takeIf { it > 0 },rs.getString(4),rs.getLong(5).takeIf { it > 0 })
        },account.view.id,sha256(folder),account.view.updatedAt).firstOrNull()

    fun knownUids(account: StoredAccount, folder: String, validity: Long): Map<Long,String> =
        jdbc.query("""SELECT remote_uid,locator_id FROM mail_membership WHERE owner_id=? AND account_id=?
            AND folder_key=? AND uid_validity=? ORDER BY remote_uid DESC LIMIT 5001""",
            { rs,_ -> rs.getLong(1) to rs.getString(2) },account.ownerId,account.view.id,sha256(folder),validity).toMap()

    fun locatorsForGeneration(owner: String, account: String, folder: String, validity: Long): Set<String> =
        jdbc.query("""SELECT locator_id FROM mail_membership WHERE owner_id=? AND account_id=?
            AND folder_key=? AND uid_validity=?""",
            { rs,_ -> rs.getString(1) },owner,account,sha256(folder),validity).toSet()

    fun position(account: StoredAccount): InboxPosition? =
        jdbc.query("""SELECT uid_validity,next_uid FROM mailbox_sync_state WHERE account_id=? AND folder_key=?
            AND account_version=? AND next_uid IS NOT NULL""",{ rs,_ -> InboxPosition(rs.getLong(1),rs.getLong(2)) },
            account.view.id,sha256("INBOX"),account.view.updatedAt).firstOrNull()

    // Called after all published batches and confirmed removals have committed. A crash can replay, never skip.
    fun save(account: StoredAccount, checkpoint: FolderCheckpoint) = tx.executeWithoutResult {
        // A recent snapshot cannot advance an older incremental cursor across a gap.
        if (checkpoint.folder == "INBOX" && checkpoint.firstUid != null) {
            val previous = position(account)
            if (previous != null && previous.uidValidity == checkpoint.position?.uidValidity &&
                previous.nextUid < checkpoint.firstUid) return@executeWithoutResult
        }
        val key = sha256(checkpoint.folder)
        // Delivery-only checks cannot certify that older flags were reconciled.
        val previous = checkpoint.position?.let { position ->
            checkpoint(account,checkpoint.folder)?.takeIf { it.position?.uidValidity == position.uidValidity }
        }
        if (previous?.position != null && previous.position.nextUid > requireNotNull(checkpoint.position).nextUid)
            return@executeWithoutResult
        val modSeq = checkpoint.modSeq ?: previous?.modSeq
        val first = checkpoint.firstUid ?: previous?.firstUid
        jdbc.update("DELETE FROM mailbox_sync_state WHERE account_id=? AND folder_key=?",account.view.id,key)
        jdbc.update("""INSERT INTO mailbox_sync_state(account_id,folder_key,folder_path,account_version,
            uid_validity,next_uid,highest_modseq,jmap_state,window_min_uid,synced_at)
            SELECT id,?,?,?,?,?,?,?,?,? FROM mail_account WHERE id=? AND owner_id=? AND updated_at=?""",
            key,checkpoint.folder,account.view.updatedAt,checkpoint.position?.uidValidity,checkpoint.position?.nextUid,
            modSeq,checkpoint.jmapState,first,System.currentTimeMillis(),account.view.id,account.ownerId,account.view.updatedAt)
    }
}
