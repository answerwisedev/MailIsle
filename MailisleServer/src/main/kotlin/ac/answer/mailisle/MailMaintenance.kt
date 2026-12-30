package ac.answer.mailisle

import com.fasterxml.jackson.annotation.JsonIgnoreProperties
import com.fasterxml.jackson.databind.ObjectMapper
import org.springframework.context.annotation.Configuration
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.scheduling.annotation.EnableScheduling
import org.springframework.scheduling.annotation.Scheduled
import org.springframework.stereotype.Service

private const val DAY_MS = 86_400_000L
internal const val SENT_ATTACHMENT_RETENTION_MS = 30 * DAY_MS
internal const val SEND_ATTEMPT_RETENTION_MS = 90 * DAY_MS

@Configuration
@EnableScheduling
class SchedulingConfiguration

data class MaintenanceReport(
    val sentAttachments: Int,
    val sendAttempts: Int,
    val sessions: Int,
    val oauthFlows: Int,
    val mcpAuditLogs: Int = 0,
    val mcpOAuthRecords: Int = 0,
)

/**
 * Removes data that has a durable copy elsewhere or no remaining use, so the database and its backups stop
 * growing without bound. Cached mail, drafts and their deletion markers are kept.
 */
@Service
class MailMaintenance(
    private val jdbc: JdbcTemplate,
    private val mapper: ObjectMapper,
    private val mcpAudit: McpAuditService? = null,
    private val mcpOAuth: McpOAuthService? = null,
) {
    private val log = org.slf4j.LoggerFactory.getLogger(javaClass)

    @JsonIgnoreProperties(ignoreUnknown = true)
    private data class StoredLocator(val id: String)

    @Scheduled(initialDelayString = "PT10M", fixedDelayString = "PT6H")
    fun scheduled() {
        try {
            val report = run()
            if (report != MaintenanceReport(0,0,0,0,0,0)) log.info("Removed stale data: {}",report)
        } catch (error: Exception) {
            // Maintenance must never affect requests; try again on the next run.
            log.warn("Maintenance failed: {}",error.javaClass.simpleName)
        }
    }

    fun run(now: Long = System.currentTimeMillis()): MaintenanceReport =
        MaintenanceReport(
            sentAttachments(now),
            sendAttempts(now),
            jdbc.update("DELETE FROM app_session WHERE expires_at < ?", now),
            jdbc.update("DELETE FROM oauth_flow WHERE expires_at < ?", now - DAY_MS),
            mcpAudit?.pruneOlderThan(now - 30L * DAY_MS) ?: 0,
            mcpOAuth?.pruneExpired(now) ?: 0,
        )

    /**
     * Local copies of sent attachments are dropped once the provider's Sent copy has replaced the local record
     * for 30 days. The cached body still links to the local copy, so it is cleared too and the next open reads
     * the provider's copy. Records the provider never archived keep their only copy.
     */
    private fun sentAttachments(now: Long): Int {
        val rows = jdbc.query("""SELECT DISTINCT c.id,c.owner_id,c.summary_json FROM sent_attachment f
            JOIN mail_cache c ON c.id=f.cache_id WHERE c.detached=FALSE AND c.received_at < ?""",
            { rs,_ -> Triple(rs.getString(1),rs.getString(2),rs.getString(3)) },now - SENT_ATTACHMENT_RETENTION_MS)
        val archived = rows.filter { (_,_,json) ->
            runCatching { mapper.readValue(json,StoredLocator::class.java).id.let { !it.startsWith("local:") && !it.startsWith("pending:") } }.getOrDefault(false)
        }
        var removed = 0
        for ((id,ownerId,_) in archived) {
            removed += jdbc.update("DELETE FROM sent_attachment WHERE cache_id=?",id)
            jdbc.update("UPDATE mail_cache SET detail_json=NULL,body_cached_at=NULL,search_ready=FALSE WHERE id=? AND owner_id=?",id,ownerId)
        }
        return removed
    }

    /**
     * Finished send records older than 90 days. Ambiguous (UNKNOWN) results and records a draft revision still
     * refers to are kept: a draft whose send record disappears would show again as unsent.
     */
    private fun sendAttempts(now: Long): Int = jdbc.update("""DELETE FROM send_attempt WHERE updated_at < ?
        AND delivery_status IN ('SENT','FAILED')
        AND NOT EXISTS (SELECT 1 FROM mail_draft d WHERE d.revision=send_attempt.id)""",now - SEND_ATTEMPT_RETENTION_MS)
}
