package ac.answer.mailisle

import jakarta.servlet.http.HttpServletRequest
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.support.JdbcTransactionManager
import org.springframework.scheduling.annotation.Scheduled
import org.springframework.stereotype.Service
import org.springframework.transaction.support.TransactionTemplate
import org.springframework.web.bind.annotation.*
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

data class StoragePolicy(val retentionDays: Int = 0, val maxMiB: Int = 0)
data class StorageView(val messages: Long, val indexed: Long, val bodyBytes: Long, val reclaimableBytes: Long,
    val policy: StoragePolicy, val removed: Int = 0)
data class ClearBodies(val confirm: Boolean = false)

@Service
class MailStorage(private val jdbc: JdbcTemplate, private val cache: MailCache, private val changes: ChangeFeed) {
    init {
        cache.locations.migrateLegacyRoles()
        cache.searchIndex.migrate()
    }
    private val tx = TransactionTemplate(JdbcTransactionManager(requireNotNull(jdbc.dataSource)))
    private val worker = Executors.newSingleThreadExecutor { Thread(it,"mail-index").apply { isDaemon=true } }
    private val busy = AtomicBoolean()
    private val log = org.slf4j.LoggerFactory.getLogger(javaClass)

    @Scheduled(initialDelay=3000,fixedDelay=2000)
    fun updateIndex() {
        if (busy.compareAndSet(false,true)) worker.execute {
            try { cache.searchIndex.rebuildBatch() }
            catch (error: Exception) { log.warn("Mail indexing deferred: {}",error.javaClass.simpleName) }
            finally { busy.set(false) }
        }
    }
    @jakarta.annotation.PreDestroy fun close() { worker.shutdownNow() }

    // No local-only sends, pending moves, detached copies, jobs, or draft data are eligible.
    private val eligible = """c.outgoing=FALSE AND c.detached=FALSE AND c.detail_json IS NOT NULL
        AND NOT EXISTS (SELECT 1 FROM mail_membership p WHERE p.cache_id=c.id AND p.folder_role IN ('drafts','sent','outbox'))
        AND NOT EXISTS (SELECT 1 FROM mail_move_undo u WHERE u.cache_id=c.id)
        AND NOT EXISTS (SELECT 1 FROM mail_rule_job j WHERE j.cache_id=c.id)
        AND EXISTS (SELECT 1 FROM mail_membership m JOIN mail_account a ON a.id=m.account_id AND a.owner_id=m.owner_id
            WHERE m.cache_id=c.id AND m.owner_id=c.owner_id AND m.account_id=c.account_id
            AND m.locator_id NOT LIKE 'pending:%' AND m.locator_id NOT LIKE 'local:%'
            AND (m.remote_uid IS NOT NULL OR a.protocol='JMAP'))"""

    fun policy(owner: String) = jdbc.query("SELECT retention_days,max_mib FROM mail_storage_policy WHERE owner_id=?",
        { rs,_ -> StoragePolicy(rs.getInt(1),rs.getInt(2)) },owner).firstOrNull() ?: StoragePolicy()

    fun view(owner: String, removed: Int = 0): StorageView {
        val settings = policy(owner)
        return jdbc.query("""SELECT COUNT(*),SUM(CASE WHEN c.search_ready THEN 1 ELSE 0 END),
            SUM(OCTET_LENGTH(c.detail_json)),SUM(CASE WHEN $eligible THEN OCTET_LENGTH(c.detail_json) ELSE 0 END)
            FROM mail_cache c WHERE c.owner_id=? AND c.detached=FALSE""",
            { rs,_ -> StorageView(rs.getLong(1),rs.getLong(2),rs.getLong(3),rs.getLong(4),settings,removed) },owner).single()
    }

    fun save(owner: String, input: StoragePolicy): StorageView {
        if (input.retentionDays !in 0..3650 || input.maxMiB !in 0..1048576) throw ApiException(400,"缓存保留设置超出范围")
        tx.executeWithoutResult {
            jdbc.update("DELETE FROM mail_storage_policy WHERE owner_id=?",owner)
            jdbc.update("INSERT INTO mail_storage_policy(owner_id,retention_days,max_mib) VALUES(?,?,?)",
                owner,input.retentionDays,input.maxMiB)
        }
        return view(owner)
    }

    @Scheduled(initialDelayString="PT10M",fixedDelayString="PT6H")
    fun scheduledTrim() {
        worker.execute {
            val owners = jdbc.queryForList("SELECT owner_id FROM mail_storage_policy WHERE retention_days>0 OR max_mib>0",String::class.java)
            for (owner in owners) try { trim(owner) }
            catch (error: Exception) { log.warn("Body maintenance deferred: {}",error.javaClass.simpleName) }
        }
    }

    @Synchronized fun trim(owner: String, clear: Boolean = false, now: Long = System.currentTimeMillis()): StorageView {
        val before = view(owner)
        val settings = before.policy
        if (!clear && settings == StoragePolicy()) return before
        val cutoff = if (clear) now else if (settings.retentionDays > 0) now - settings.retentionDays*86400000L else -1L
        var excess = if (settings.maxMiB > 0) before.reclaimableBytes - settings.maxMiB*1048576L else 0L
        var removed = 0
        while (true) {
            val count = tx.execute {
                val rows = jdbc.query("""SELECT c.id,c.body_cached_at,OCTET_LENGTH(c.detail_json) FROM mail_cache c
                    WHERE c.owner_id=? AND $eligible AND c.body_cached_at<=?
                    ORDER BY c.body_cached_at,c.id LIMIT 100 FOR UPDATE""",
                    { rs,_ -> Triple(rs.getString(1),rs.getLong(2),rs.getLong(3)) },owner,now)
                val keys = mutableListOf<String>()
                for ((key,at,bytes) in rows) {
                    if (at > cutoff && excess <= 0) break
                    keys.add(key)
                    excess -= bytes
                }
                if (keys.isEmpty()) return@execute 0
                val params = keys.joinToString(",") { "?" }
                jdbc.update("DELETE FROM mail_search_document WHERE cache_id IN ($params)",*keys.toTypedArray())
                jdbc.update("""UPDATE mail_cache SET detail_json=NULL,body_cached_at=NULL,search_ready=FALSE
                    WHERE owner_id=? AND id IN ($params)""",owner,*keys.toTypedArray())
            } ?: 0
            removed += count
            if (count < 100) break
        }
        if (removed > 0) changes.bump(owner)
        return view(owner,removed)
    }
}

@RestController
@RequestMapping("/api/v1/storage/cache")
class MailStorageController(private val storage: MailStorage) {
    @GetMapping fun view(request: HttpServletRequest) = ApiResponse(data=storage.view(owner(request).id))
    @PutMapping fun policy(@RequestBody input: StoragePolicy,request: HttpServletRequest) =
        ApiResponse(data=storage.save(owner(request).id,input))
    @PostMapping("/clear") fun clear(@RequestBody input: ClearBodies,request: HttpServletRequest): ApiResponse<StorageView> {
        if (!input.confirm) throw ApiException(400,"请确认清理缓存正文")
        return ApiResponse(data=storage.trim(owner(request).id,clear=true))
    }
}
