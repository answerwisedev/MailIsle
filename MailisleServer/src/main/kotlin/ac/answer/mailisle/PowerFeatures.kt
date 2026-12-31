package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.servlet.http.HttpServletRequest
import jakarta.validation.Valid
import jakarta.validation.constraints.NotBlank
import jakarta.validation.constraints.Size
import org.springframework.boot.sql.init.dependency.DependsOnDatabaseInitialization
import org.springframework.dao.DuplicateKeyException
import org.springframework.http.ResponseEntity
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.stereotype.Service
import org.springframework.web.bind.annotation.*
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.util.UUID

// --- Standard RFC 5546 Calendar RSVP (METHOD:REPLY .ics) ---

data class RsvpInput(
    @field:NotBlank val status: String,
    @field:Size(max = 2000) val comment: String? = null,
    @field:NotBlank val requestId: String,
)

@Service
class CalendarRsvpService(
    private val mailService: MailService,
    private val sendService: SendService,
) {
    private val allowed = setOf("ACCEPTED", "TENTATIVE", "DECLINED")
    private val utcStamp = DateTimeFormatter.ofPattern("yyyyMMdd'T'HHmmss'Z'").withZone(ZoneOffset.UTC)

    fun rsvp(ownerId: String, messageId: String, input: RsvpInput): SendResult {
        val partstat = input.status.trim().uppercase()
        if (partstat !in allowed) throw ApiException(400, "RSVP 状态必须为 ACCEPTED、TENTATIVE 或 DECLINED")
        val detail = mailService.detail(ownerId, messageId)
        val invite = detail.calendarInvite ?: throw ApiException(422, "该邮件不包含可回执的日历邀请（.ics）")
        val organizerEmail = extractEmail(invite.organizer)
            ?: detail.summary.replyTo.firstOrNull()?.email
            ?: detail.summary.from.email
        if (organizerEmail.isBlank()) throw ApiException(422, "无法确定会议组织者邮箱地址")

        val attendeeEmail = detail.summary.accountEmail
        val statusZh = when (partstat) {
            "ACCEPTED" -> "已接受"
            "TENTATIVE" -> "暂定参加"
            else -> "已谢绝"
        }
        val uid = invite.uid?.takeIf { it.isNotBlank() } ?: sha256(messageId)
        val dtstamp = utcStamp.format(Instant.now())
        val escapedSummary = icsEscape(invite.summary)
        val icsContent = buildString {
            append("BEGIN:VCALENDAR\r\n")
            append("PRODID:-//MailIsle//Calendar RSVP//EN\r\n")
            append("VERSION:2.0\r\n")
            append("METHOD:REPLY\r\n")
            append("BEGIN:VEVENT\r\n")
            append("UID:$uid\r\n")
            append("DTSTAMP:$dtstamp\r\n")
            append("SUMMARY:$escapedSummary\r\n")
            append("ORGANIZER:mailto:$organizerEmail\r\n")
            append("ATTENDEE;PARTSTAT=$partstat:mailto:$attendeeEmail\r\n")
            if (!input.comment.isNullOrBlank()) {
                append("COMMENT:${icsEscape(input.comment.trim())}\r\n")
            }
            append("END:VEVENT\r\n")
            append("END:VCALENDAR\r\n")
        }
        val bodyText = buildString {
            append("您好，我${statusZh}会议邀请「${invite.summary}」")
            if (!invite.start.isNullOrBlank()) append("（时间：${invite.start}）")
            append("。")
            if (!input.comment.isNullOrBlank()) {
                append("\n\n附言：${input.comment.trim()}")
            }
        }
        val sendInput = SendInput(
            requestId = input.requestId,
            accountId = detail.summary.accountId,
            from = attendeeEmail,
            to = listOf(organizerEmail),
            subject = "$statusZh: ${invite.summary}",
            bodyText = bodyText,
            inReplyTo = detail.messageId ?: detail.summary.messageId,
        )
        val attachment = OutboundAttachment(
            name = "invite-reply.ics",
            bytes = icsContent.toByteArray(Charsets.UTF_8),
            customContentType = "text/calendar; charset=UTF-8; method=REPLY",
        )
        return sendService.send(ownerId, sendInput, listOf(attachment))
    }

    private fun extractEmail(raw: String?): String? {
        if (raw.isNullOrBlank()) return null
        val angle = Regex("<([^<>\\s]+@[^<>\\s]+)>").find(raw)?.groupValues?.get(1)
        if (!angle.isNullOrBlank()) return angle.trim()
        val bare = Regex("([^\\s<>]+@[^\\s<>]+)").find(raw)?.groupValues?.get(1)
        return bare?.trim()
    }

    private fun icsEscape(v: String) = v
        .replace("\\", "\\\\")
        .replace(",", "\\,")
        .replace(";", "\\;")
        .replace("\r\n", "\\n")
        .replace("\n", "\\n")
}

// --- Cross-Mailbox Colored Labels ---

private fun stableMessageKey(jdbc: JdbcTemplate, owner: String, raw: String): String {
    val key = raw.trim()
    if (key.isEmpty() || key.length > 2048) throw ApiException(400,"邮件标识无效")
    return jdbc.query("""SELECT cache_id FROM mail_membership WHERE owner_id=? AND locator_hash=? LIMIT 1""",
        { rs,_ -> rs.getString(1) },owner,sha256(key)).firstOrNull()
        ?: key.takeIf { it.length <= 255 } ?: throw ApiException(404,"邮件位置已变化，请刷新列表")
}

// Clients still address individual messages by locator. A JMAP email may have several memberships.
private const val currentMessageKey = """COALESCE((SELECT MIN(m.locator_id) FROM mail_membership m
    WHERE m.owner_id=p.owner_id AND m.cache_id=p.message_key),p.message_key)"""

data class MailLabelView(val id: String, val name: String, val color: String, val createdAt: Long)

data class MailLabelInput(
    @field:NotBlank @field:Size(max = 60) val name: String,
    @field:Size(max = 16) val color: String = "#145a46",
)

data class MessageLabelsInput(val labelIds: List<String>)

@Service
@DependsOnDatabaseInitialization
class LabelService(
    private val jdbc: JdbcTemplate,
    private val mapper: ObjectMapper,
    private val changes: ChangeFeed? = null,
) {
    private val hexColor = Regex("^#[0-9a-fA-F]{6}$")

    private fun normalizeColor(raw: String): String {
        val c = raw.trim()
        return if (hexColor.matches(c)) c.lowercase() else "#145a46"
    }

    fun list(ownerId: String): List<MailLabelView> = jdbc.query(
        "SELECT id,name,color,created_at FROM mail_label WHERE owner_id=? ORDER BY created_at ASC",
        { rs, _ -> MailLabelView(rs.getString(1), rs.getString(2), rs.getString(3), rs.getLong(4)) },
        ownerId,
    )

    fun create(ownerId: String, input: MailLabelInput): MailLabelView {
        val name = input.name.trim()
        if (name.isEmpty()) throw ApiException(400, "标签名称不能为空")
        val count = jdbc.queryForObject("SELECT COUNT(*) FROM mail_label WHERE owner_id=?", Int::class.java, ownerId) ?: 0
        if (count >= 100) throw ApiException(400, "最多创建 100 个自定义标签")
        val id = UUID.randomUUID().toString()
        val color = normalizeColor(input.color)
        val now = System.currentTimeMillis()
        try {
            jdbc.update(
                "INSERT INTO mail_label(id,owner_id,name,color,created_at) VALUES(?,?,?,?,?)",
                id, ownerId, name, color, now,
            )
        } catch (_: DuplicateKeyException) {
            throw ApiException(409, "同名标签已存在")
        }
        changes?.bump(ownerId)
        return MailLabelView(id, name, color, now)
    }

    fun update(ownerId: String, id: String, input: MailLabelInput): MailLabelView {
        val name = input.name.trim()
        if (name.isEmpty()) throw ApiException(400, "标签名称不能为空")
        val color = normalizeColor(input.color)
        val updated = try {
            jdbc.update(
                "UPDATE mail_label SET name=?,color=? WHERE id=? AND owner_id=?",
                name, color, id, ownerId,
            )
        } catch (_: DuplicateKeyException) {
            throw ApiException(409, "同名标签已存在")
        }
        if (updated == 0) throw ApiException(404, "标签不存在")
        changes?.bump(ownerId)
        return list(ownerId).first { it.id == id }
    }

    fun delete(ownerId: String, id: String) {
        val deleted = jdbc.update("DELETE FROM mail_label WHERE id=? AND owner_id=?", id, ownerId)
        if (deleted == 0) throw ApiException(404, "标签不存在")
        changes?.bump(ownerId)
    }

    fun setMessageLabels(ownerId: String, messageKey: String, labelIds: List<String>) {
        val key = stableMessageKey(jdbc,ownerId,messageKey)
        val validIds = list(ownerId).map { it.id }.toSet()
        val selected = labelIds.map { it.trim() }.filter { it in validIds }.distinct()
        jdbc.update("DELETE FROM mail_message_label WHERE owner_id=? AND message_key=?", ownerId, key)
        if (selected.isNotEmpty()) {
            val now = System.currentTimeMillis()
            jdbc.batchUpdate(
                "INSERT INTO mail_message_label(owner_id,message_key,label_id,created_at) VALUES(?,?,?,?)",
                selected.map { arrayOf<Any>(ownerId, key, it, now) },
            )
        }
        changes?.bump(ownerId)
    }

    fun addMessageLabel(ownerId: String, messageKey: String, labelId: String) {
        val key = stableMessageKey(jdbc,ownerId,messageKey)
        val exists = jdbc.queryForObject(
            "SELECT COUNT(*) FROM mail_label WHERE id=? AND owner_id=?",
            Int::class.java, labelId, ownerId,
        ) ?: 0
        if (exists == 0) return
        val existing = jdbc.queryForObject(
            "SELECT COUNT(*) FROM mail_message_label WHERE owner_id=? AND message_key=? AND label_id=?",
            Int::class.java, ownerId, key, labelId,
        ) ?: 0
        if (existing == 0) {
            jdbc.update(
                "INSERT INTO mail_message_label(owner_id,message_key,label_id,created_at) VALUES(?,?,?,?)",
                ownerId, key, labelId, System.currentTimeMillis(),
            )
            changes?.bump(ownerId)
        }
    }

    fun assignments(ownerId: String): Map<String, List<String>> {
        val map = LinkedHashMap<String, MutableList<String>>()
        jdbc.query(
            "SELECT $currentMessageKey,label_id FROM mail_message_label p WHERE owner_id=? ORDER BY created_at ASC",
            { rs, _ -> map.getOrPut(rs.getString(1)) { mutableListOf() }.add(rs.getString(2)) },
            ownerId,
        )
        return map
    }

    fun messagesForLabel(ownerId: String, labelId: String): List<MessageSummary> {
        // Stable labels have a direct indexed join, including archives outside the recent window.
        val keys = jdbc.queryForList("""SELECT message_key FROM mail_message_label p WHERE owner_id=? AND label_id=?
            AND NOT EXISTS (SELECT 1 FROM mail_cache c WHERE c.owner_id=p.owner_id AND c.id=p.message_key)""",
            String::class.java,ownerId,labelId).toSet()
        val matched = mutableListOf<MessageSummary>()
        var offset = 0
        val restriction = if (keys.isEmpty()) """AND EXISTS (SELECT 1 FROM mail_message_label p
            WHERE p.owner_id=c.owner_id AND p.label_id=? AND p.message_key=c.id)""" else ""
        do {
            val args = mutableListOf<Any>(ownerId)
            if (keys.isEmpty()) args.add(labelId)
            args.add(offset)
            val page = jdbc.query("""SELECT c.summary_json,CASE WHEN EXISTS (SELECT 1 FROM mail_message_label l
                WHERE l.owner_id=c.owner_id AND l.label_id=? AND l.message_key=c.id) THEN TRUE ELSE FALSE END
                FROM mail_cache c WHERE c.owner_id=? AND c.detached=FALSE $restriction
                ORDER BY c.received_at DESC,c.id LIMIT 200 OFFSET ?""",
                { rs,_ -> rs.getString(1) to rs.getBoolean(2) },labelId,*args.toTypedArray())
            for ((json,direct) in page) {
                val summary = runCatching { mapper.readValue(json,MessageSummary::class.java) }.getOrNull() ?: continue
                if (!summary.hiddenFromContacts && (direct || summary.id in keys || summary.messageId in keys))
                    matched += summary
                if (matched.size == 100) return matched
            }
            offset += page.size
        } while (page.size == 200)
        return matched
    }
}

// --- Mail Automation Rules / Filters ---

data class MailRuleView(
    val id: String,
    val name: String,
    val enabled: Boolean,
    val matchFrom: String,
    val matchSubject: String,
    val matchHasAttachment: Boolean,
    val actionMarkRead: Boolean,
    val actionArchive: Boolean,
    val actionSpam: Boolean,
    val actionMoveFolder: String?,
    val actionLabelId: String?,
    val createdAt: Long,
    val matchBody: String = "",
    val actionTrash: Boolean = false,
)

data class MailRuleInput(
    @field:NotBlank @field:Size(max = 100) val name: String,
    val enabled: Boolean = true,
    @field:Size(max = 200) val matchFrom: String = "",
    @field:Size(max = 200) val matchSubject: String = "",
    val matchHasAttachment: Boolean = false,
    val actionMarkRead: Boolean = false,
    val actionArchive: Boolean = false,
    val actionSpam: Boolean = false,
    @field:Size(max = 256) val actionMoveFolder: String? = null,
    @field:Size(max = 36) val actionLabelId: String? = null,
    @field:Size(max = 200) val matchBody: String = "",
    val actionTrash: Boolean = false,
    val actionType: String? = null,
    @field:Size(max = 256) val actionValue: String? = null,
) {
    fun normalized() = when (actionType) {
        null -> this
        "MARK_READ" -> copy(actionMarkRead=true)
        "ARCHIVE" -> copy(actionArchive=true)
        "SPAM" -> copy(actionSpam=true)
        "TRASH" -> copy(actionTrash=true)
        "MOVE" -> copy(actionMoveFolder=actionValue)
        "ADD_LABEL" -> copy(actionLabelId=actionValue)
        else -> throw ApiException(400,"不支持的规则动作")
    }
}

data class RuleRunResult(val matched: Int, val applied: Int, val errors: List<String>, val evaluated: Int = 0)

@Service
@DependsOnDatabaseInitialization
class MailRuleService(
    private val jdbc: JdbcTemplate,
    private val mapper: ObjectMapper,
    private val mailService: MailService,
    private val labelService: LabelService,
    private val cache: MailCache,
    private val accounts: AccountRepository,
    private val locks: MailboxLocks,
    private val changes: ChangeFeed? = null,
) {
    init {
        ensureColumn(jdbc,"mail_rule","match_body","VARCHAR(200) NOT NULL DEFAULT ''")
        ensureColumn(jdbc,"mail_rule","action_trash","BOOLEAN NOT NULL DEFAULT FALSE")
        ensureIndexes(jdbc,"mail_rule_job",mapOf("rule_pending" to "queued_at,cache_id"))
        ensureIndexes(jdbc,"mail_rule",mapOf("rules_for_owner" to "owner_id,enabled,created_at"))
        jdbc.execute("SELECT match_body,action_trash FROM mail_rule WHERE 1=0")
    }

    fun list(ownerId: String): List<MailRuleView> = jdbc.query(
        """SELECT id,name,enabled,match_from,match_subject,match_has_attachment,
                  action_mark_read,action_archive,action_spam,action_move_folder,action_label_id,created_at,match_body,action_trash
           FROM mail_rule WHERE owner_id=? ORDER BY created_at,id""",
        { rs, _ ->
            MailRuleView(
                rs.getString(1), rs.getString(2), rs.getBoolean(3),
                rs.getString(4), rs.getString(5), rs.getBoolean(6),
                rs.getBoolean(7), rs.getBoolean(8), rs.getBoolean(9),
                rs.getString(10), rs.getString(11), rs.getLong(12), rs.getString(13), rs.getBoolean(14),
            )
        },
        ownerId,
    )

    private fun validate(input: MailRuleInput) {
        if (input.matchFrom.isBlank() && input.matchSubject.isBlank() && input.matchBody.isBlank() && !input.matchHasAttachment) {
            throw ApiException(400, "请至少设置一个匹配条件（发件人、主题、正文或含附件）")
        }
        if (listOf(input.actionArchive,input.actionSpam,input.actionTrash,!input.actionMoveFolder.isNullOrBlank()).count { it } > 1)
            throw ApiException(400,"每条规则只能选择一个移动目标")
        if ((input.actionLabelId?.length ?: 0) > 36) throw ApiException(400,"标签无效")
        if (!input.actionMarkRead && !input.actionArchive && !input.actionSpam && !input.actionTrash &&
            input.actionMoveFolder.isNullOrBlank() && input.actionLabelId.isNullOrBlank()) {
            throw ApiException(400, "请至少设置一个执行动作")
        }
    }

    fun create(ownerId: String, raw: MailRuleInput): MailRuleView {
        val input = raw.normalized()
        validate(input)
        val count = jdbc.queryForObject("SELECT COUNT(*) FROM mail_rule WHERE owner_id=?", Int::class.java, ownerId) ?: 0
        if (count >= 100) throw ApiException(400, "最多创建 100 条自动分拣规则")
        val id = UUID.randomUUID().toString()
        val now = System.currentTimeMillis()
        jdbc.update(
            """INSERT INTO mail_rule(id,owner_id,name,enabled,match_from,match_subject,match_has_attachment,
               action_mark_read,action_archive,action_spam,action_move_folder,action_label_id,created_at,match_body,action_trash)
               VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
            id, ownerId, input.name.trim(), input.enabled,
            input.matchFrom.trim(), input.matchSubject.trim(), input.matchHasAttachment,
            input.actionMarkRead, input.actionArchive, input.actionSpam,
            input.actionMoveFolder?.trim()?.takeIf { it.isNotEmpty() },
            input.actionLabelId?.trim()?.takeIf { it.isNotEmpty() },
            now,input.matchBody.trim(),input.actionTrash,
        )
        changes?.bump(ownerId)
        return list(ownerId).first { it.id == id }
    }

    fun update(ownerId: String, id: String, raw: MailRuleInput): MailRuleView {
        val input = raw.normalized()
        validate(input)
        val updated = jdbc.update(
            """UPDATE mail_rule SET name=?,enabled=?,match_from=?,match_subject=?,match_has_attachment=?,
               action_mark_read=?,action_archive=?,action_spam=?,action_move_folder=?,action_label_id=?,match_body=?,action_trash=?
               WHERE id=? AND owner_id=?""",
            input.name.trim(), input.enabled,
            input.matchFrom.trim(), input.matchSubject.trim(), input.matchHasAttachment,
            input.actionMarkRead, input.actionArchive, input.actionSpam,
            input.actionMoveFolder?.trim()?.takeIf { it.isNotEmpty() },
            input.actionLabelId?.trim()?.takeIf { it.isNotEmpty() },
            input.matchBody.trim(),input.actionTrash,id, ownerId,
        )
        if (updated == 0) throw ApiException(404, "规则不存在")
        changes?.bump(ownerId)
        return list(ownerId).first { it.id == id }
    }

    fun delete(ownerId: String, id: String) {
        val deleted = jdbc.update("DELETE FROM mail_rule WHERE id=? AND owner_id=?", id, ownerId)
        if (deleted == 0) throw ApiException(404, "规则不存在")
        changes?.bump(ownerId)
    }

    private fun headersMatch(rule: MailRuleView, m: MessageSummary) = rule.enabled &&
        (rule.matchHasAttachment || rule.matchBody.isNotBlank() || rule.matchFrom.isNotBlank() || rule.matchSubject.isNotBlank()) &&
        !m.outgoing && !m.hiddenFromContacts && "inbox" in m.locations().values &&
        (rule.matchFrom.isBlank() || m.from.email.contains(rule.matchFrom,true) || m.from.name.contains(rule.matchFrom,true)) &&
        m.subject.contains(rule.matchSubject,true)

    private fun apply(owner: String, entry: CachedMail, rules: List<MailRuleView>, dryRun: Boolean): RuleRunResult {
        val summary = entry.summary
        val detail by lazy { entry.detail ?: mailService.cachedDetail(owner,summary.id) }
        val errors = mutableListOf<String>()
        var matched = 0
        var applied = 0
        var marked = !summary.unread
        for (rule in rules) {
            if (!headersMatch(rule,summary)) continue
            try {
                if (rule.matchHasAttachment && (summary.attachmentNames?.isEmpty()
                        ?: detail.attachments.none { !it.inline })) continue
                if (rule.matchBody.isNotBlank() && !detail.bodyText.contains(rule.matchBody,true) &&
                    !org.jsoup.Jsoup.parse(detail.bodyHtml.orEmpty()).text().contains(rule.matchBody,true)) continue
                matched = 1
                if (dryRun) continue
                // Claim before any provider side effect. An interrupted/ambiguous write is never replayed.
                try {
                    jdbc.update("INSERT INTO mail_rule_run(cache_id,rule_id,status,started_at) VALUES(?,?,'STARTED',?)",
                        entry.id,rule.id,System.currentTimeMillis())
                } catch (_: DuplicateKeyException) {
                    if (jdbc.queryForObject("SELECT status FROM mail_rule_run WHERE cache_id=? AND rule_id=?",
                            String::class.java,entry.id,rule.id) != "DONE") {
                        errors.add("${rule.name} 上次执行未确认，请核对原邮箱")
                        break
                    }
                    continue
                }
                val moves = rule.actionSpam || rule.actionTrash || rule.actionArchive || !rule.actionMoveFolder.isNullOrBlank()
                try {
                    rule.actionLabelId?.let { labelService.addMessageLabel(owner,summary.id,it) }
                    if (rule.actionMarkRead && !marked) {
                        mailService.seen(owner,summary.id,true)
                        marked = true
                    }
                    when {
                        rule.actionSpam -> mailService.markSpam(owner,summary.id,recordUndo=false)
                        rule.actionTrash -> mailService.trash(owner,summary.id,recordUndo=false)
                        rule.actionArchive -> mailService.archive(owner,summary.id,recordUndo=false)
                        !rule.actionMoveFolder.isNullOrBlank() -> mailService.move(owner,summary.id,rule.actionMoveFolder,recordUndo=false)
                    }
                    jdbc.update("UPDATE mail_rule_run SET status='DONE' WHERE cache_id=? AND rule_id=?",entry.id,rule.id)
                    applied++
                } catch (_: Exception) {
                    jdbc.update("UPDATE mail_rule_run SET status='CHECK' WHERE cache_id=? AND rule_id=?",entry.id,rule.id)
                    errors.add("${rule.name} 执行未确认，请核对原邮箱")
                    break
                }
                if (moves) break
            } catch (_: ApiException) { errors.add("${rule.name} 未能读取匹配条件") }
        }
        return RuleRunResult(matched,applied,errors.take(10))
    }

    fun runAgainstRecent(ownerId: String, dryRun: Boolean = false): RuleRunResult {
        val rules = list(ownerId).filter { it.enabled }
        if (rules.isEmpty()) return RuleRunResult(0,0,emptyList())
        val rows = jdbc.query("""SELECT id,account_id FROM mail_cache c WHERE owner_id=? AND detached=FALSE
            AND outgoing=FALSE AND EXISTS(SELECT 1 FROM mail_membership m WHERE m.cache_id=c.id AND m.folder_role='inbox')
            ORDER BY received_at DESC,id LIMIT 200""",{ rs,_ -> rs.getString(1) to rs.getString(2) },ownerId)
        val results = rows.map { (key,account) ->
            locks.withAccount(account) {
                try { apply(ownerId,cache.get(ownerId,key,false,false),rules,dryRun) }
                catch (_: ApiException) { RuleRunResult(0,0,listOf("邮件已变化，请刷新核对")) }
            }
        }
        return RuleRunResult(results.sumOf { it.matched },results.sumOf { it.applied },results.flatMap { it.errors }.take(10),rows.size)
    }

    private data class Job(val key: String, val owner: String, val account: String, val version: Long, val notify: Boolean)
    private val worker = java.util.concurrent.Executors.newSingleThreadExecutor { Thread(it,"mail-rules").apply { isDaemon=true } }
    private val running = java.util.concurrent.atomic.AtomicBoolean()

    @org.springframework.scheduling.annotation.Scheduled(fixedDelay=1500)
    fun schedule() {
        if (running.compareAndSet(false,true)) worker.execute {
            try { drain() }
            catch (error: Exception) {
                org.slf4j.LoggerFactory.getLogger(javaClass).warn("Rule processing interrupted: {}",error.javaClass.simpleName)
            } finally { running.set(false) }
        }
    }

    @jakarta.annotation.PreDestroy
    fun stop() { worker.shutdownNow() }

    internal fun drain() {
        val jobs = jdbc.query("""SELECT cache_id,owner_id,account_id,account_version,notify_new FROM mail_rule_job
            ORDER BY queued_at,cache_id LIMIT 100""",{ rs,_ ->
            Job(rs.getString(1),rs.getString(2),rs.getString(3),rs.getLong(4),rs.getBoolean(5)) })
        for (job in jobs) locks.withAccount(job.account) {
            var deliver = false
            try {
                if (accounts.get(job.owner,job.account).view.updatedAt != job.version) return@withAccount
                val entry = cache.get(job.owner,job.key,false,false)
                val rules = list(job.owner).filter { it.enabled && it.createdAt <= entry.summary.receivedAt }
                apply(job.owner,entry,rules,false)
                deliver = true
            } catch (_: ApiException) {
                // Account or message disappeared while the job was pending.
            } finally {
                cache.finishRules(job.owner,job.key,deliver,job.notify)
            }
        }
    }

}

// --- Reusable Reply Templates / Snippets ---

data class MailTemplateView(
    val id: String,
    val name: String,
    val shortcut: String,
    val subject: String,
    val bodyText: String,
    val bodyHtml: String?,
    val updatedAt: Long,
)

data class MailTemplateInput(
    @field:NotBlank @field:Size(max = 100) val name: String,
    @field:Size(max = 40) val shortcut: String = "",
    @field:Size(max = 300) val subject: String = "",
    @field:NotBlank @field:Size(max = 50000) val bodyText: String,
    @field:Size(max = 100000) val bodyHtml: String? = null,
)

@Service
@DependsOnDatabaseInitialization
class TemplateService(private val jdbc: JdbcTemplate, private val changes: ChangeFeed? = null) {
    fun list(ownerId: String): List<MailTemplateView> = jdbc.query(
        "SELECT id,name,shortcut,subject,body_text,body_html,updated_at FROM mail_template WHERE owner_id=? ORDER BY updated_at DESC",
        { rs, _ ->
            MailTemplateView(
                rs.getString(1), rs.getString(2), rs.getString(3),
                rs.getString(4), rs.getString(5), rs.getString(6), rs.getLong(7),
            )
        },
        ownerId,
    )

    fun create(ownerId: String, input: MailTemplateInput): MailTemplateView {
        val count = jdbc.queryForObject("SELECT COUNT(*) FROM mail_template WHERE owner_id=?", Int::class.java, ownerId) ?: 0
        if (count >= 100) throw ApiException(400, "最多保存 100 个邮件模板")
        val id = UUID.randomUUID().toString()
        val now = System.currentTimeMillis()
        val safeHtml = input.bodyHtml?.takeIf { it.isNotBlank() }?.let(::mailHtml)
        jdbc.update(
            "INSERT INTO mail_template(id,owner_id,name,shortcut,subject,body_text,body_html,updated_at) VALUES(?,?,?,?,?,?,?,?)",
            id, ownerId, input.name.trim(), input.shortcut.trim().removePrefix("/"),
            input.subject.trim(), input.bodyText, safeHtml, now,
        )
        changes?.bump(ownerId)
        return list(ownerId).first { it.id == id }
    }

    fun update(ownerId: String, id: String, input: MailTemplateInput): MailTemplateView {
        val now = System.currentTimeMillis()
        val safeHtml = input.bodyHtml?.takeIf { it.isNotBlank() }?.let(::mailHtml)
        val updated = jdbc.update(
            "UPDATE mail_template SET name=?,shortcut=?,subject=?,body_text=?,body_html=?,updated_at=? WHERE id=? AND owner_id=?",
            input.name.trim(), input.shortcut.trim().removePrefix("/"),
            input.subject.trim(), input.bodyText, safeHtml, now, id, ownerId,
        )
        if (updated == 0) throw ApiException(404, "模板不存在")
        changes?.bump(ownerId)
        return list(ownerId).first { it.id == id }
    }

    fun delete(ownerId: String, id: String) {
        val deleted = jdbc.update("DELETE FROM mail_template WHERE id=? AND owner_id=?", id, ownerId)
        if (deleted == 0) throw ApiException(404, "模板不存在")
        changes?.bump(ownerId)
    }
}

// --- REST Controllers ---

@RestController
@RequestMapping("/api/v1/labels")
class LabelController(private val service: LabelService) {
    @GetMapping fun list(request: HttpServletRequest) = ApiResponse(data = service.list(owner(request).id))
    @PostMapping fun create(@Valid @RequestBody input: MailLabelInput, request: HttpServletRequest) =
        ResponseEntity.status(201).body(ApiResponse(data = service.create(owner(request).id, input)))
    @PutMapping("/{id}") fun update(@PathVariable id: String, @Valid @RequestBody input: MailLabelInput, request: HttpServletRequest) =
        ApiResponse(data = service.update(owner(request).id, id, input))
    @DeleteMapping("/{id}") fun delete(@PathVariable id: String, request: HttpServletRequest): ApiResponse<Boolean> {
        service.delete(owner(request).id, id); return ApiResponse(data = true)
    }
    @GetMapping("/assignments") fun assignments(request: HttpServletRequest) =
        ApiResponse(data = service.assignments(owner(request).id))
    @GetMapping("/{id}/messages") fun messages(@PathVariable id: String, request: HttpServletRequest) =
        ApiResponse(data = service.messagesForLabel(owner(request).id, id))
}

@RestController
@RequestMapping("/api/v1/rules")
class RuleController(private val service: MailRuleService) {
    @GetMapping fun list(request: HttpServletRequest) = ApiResponse(data = service.list(owner(request).id))
    @PostMapping fun create(@Valid @RequestBody input: MailRuleInput, request: HttpServletRequest) =
        ResponseEntity.status(201).body(ApiResponse(data = service.create(owner(request).id, input)))
    @PutMapping("/{id}") fun update(@PathVariable id: String, @Valid @RequestBody input: MailRuleInput, request: HttpServletRequest) =
        ApiResponse(data = service.update(owner(request).id, id, input))
    @DeleteMapping("/{id}") fun delete(@PathVariable id: String, request: HttpServletRequest): ApiResponse<Boolean> {
        service.delete(owner(request).id, id); return ApiResponse(data = true)
    }
    @PostMapping("/run") fun run(@RequestParam(defaultValue = "false") dryRun: Boolean, request: HttpServletRequest) =
        ApiResponse(data = service.runAgainstRecent(owner(request).id, dryRun))
}

@RestController
@RequestMapping("/api/v1/templates")
class TemplateController(private val service: TemplateService) {
    @GetMapping fun list(request: HttpServletRequest) = ApiResponse(data = service.list(owner(request).id))
    @PostMapping fun create(@Valid @RequestBody input: MailTemplateInput, request: HttpServletRequest) =
        ResponseEntity.status(201).body(ApiResponse(data = service.create(owner(request).id, input)))
    @PutMapping("/{id}") fun update(@PathVariable id: String, @Valid @RequestBody input: MailTemplateInput, request: HttpServletRequest) =
        ApiResponse(data = service.update(owner(request).id, id, input))
    @DeleteMapping("/{id}") fun delete(@PathVariable id: String, request: HttpServletRequest): ApiResponse<Boolean> {
        service.delete(owner(request).id, id); return ApiResponse(data = true)
    }
}

// --- Inbox Message Pin & Snooze (Cross-Device Triage State) ---

data class PinInput(val pinned: Boolean)
data class MessageSnoozeInput(val until: Long? = null)
data class MessageTriageStateView(
    val pinnedIds: List<String>,
    val snoozed: Map<String, Long>,
)

@Service
@DependsOnDatabaseInitialization
class MessageTriageService(
    private val jdbc: JdbcTemplate,
    private val changes: ChangeFeed? = null,
) {


    fun state(ownerId: String): MessageTriageStateView {
        val now = System.currentTimeMillis()
        val pinnedIds = mutableListOf<String>()
        val snoozed = linkedMapOf<String, Long>()
        jdbc.query(
            "SELECT $currentMessageKey, pinned, snoozed_until FROM mail_message_triage p WHERE owner_id=? ORDER BY updated_at DESC",
            { rs ->
                val key = rs.getString(1)
                if (rs.getBoolean(2)) pinnedIds += key
                val until = rs.getObject(3)?.let { (it as Number).toLong() }
                if (until != null && until > now) snoozed[key] = until
            },
            ownerId,
        )
        return MessageTriageStateView(pinnedIds = pinnedIds, snoozed = snoozed)
    }

    fun setPinned(ownerId: String, messageKey: String, pinned: Boolean) {
        val key = stableMessageKey(jdbc,ownerId,messageKey)
        val now = System.currentTimeMillis()
        val existing = jdbc.query(
            "SELECT snoozed_until FROM mail_message_triage WHERE owner_id=? AND message_key=?",
            { rs, _ -> rs.getObject(1)?.let { (it as Number).toLong() } },
            ownerId,
            key,
        )
        val snoozedUntil = existing.firstOrNull()?.takeIf { it > now }
        if (!pinned && snoozedUntil == null) {
            jdbc.update("DELETE FROM mail_message_triage WHERE owner_id=? AND message_key=?", ownerId, key)
        } else if (existing.isEmpty()) {
            jdbc.update(
                "INSERT INTO mail_message_triage(owner_id,message_key,pinned,snoozed_until,updated_at) VALUES(?,?,?,?,?)",
                ownerId, key, pinned, snoozedUntil, now,
            )
        } else {
            jdbc.update(
                "UPDATE mail_message_triage SET pinned=?,updated_at=? WHERE owner_id=? AND message_key=?",
                pinned, now, ownerId, key,
            )
        }
        changes?.bump(ownerId)
    }

    fun setSnoozed(ownerId: String, messageKey: String, until: Long?) {
        val key = stableMessageKey(jdbc,ownerId,messageKey)
        val now = System.currentTimeMillis()
        val target = until?.takeIf { it > now }
        val existing = jdbc.query(
            "SELECT pinned FROM mail_message_triage WHERE owner_id=? AND message_key=?",
            { rs, _ -> rs.getBoolean(1) },
            ownerId,
            key,
        )
        val pinned = existing.firstOrNull() == true
        if (!pinned && target == null) {
            jdbc.update("DELETE FROM mail_message_triage WHERE owner_id=? AND message_key=?", ownerId, key)
        } else if (existing.isEmpty()) {
            jdbc.update(
                "INSERT INTO mail_message_triage(owner_id,message_key,pinned,snoozed_until,updated_at) VALUES(?,?,?,?,?)",
                ownerId, key, pinned, target, now,
            )
        } else {
            jdbc.update(
                "UPDATE mail_message_triage SET snoozed_until=?,updated_at=? WHERE owner_id=? AND message_key=?",
                target, now, ownerId, key,
            )
        }
        changes?.bump(ownerId)
    }
}

@RestController
@RequestMapping("/api/v1/messages")
class MessageTriageController(private val service: MessageTriageService) {
    @GetMapping("/triage-state")
    fun state(request: HttpServletRequest): ApiResponse<MessageTriageStateView> =
        ApiResponse(data = service.state(owner(request).id))

    @PatchMapping("/{id}/pin")
    fun pin(
        @PathVariable id: String,
        @RequestBody input: PinInput,
        request: HttpServletRequest,
    ): ApiResponse<Boolean> {
        service.setPinned(owner(request).id, id, input.pinned)
        return ApiResponse(data = true)
    }

    @PatchMapping("/{id}/snooze")
    fun snooze(
        @PathVariable id: String,
        @RequestBody input: MessageSnoozeInput,
        request: HttpServletRequest,
    ): ApiResponse<Boolean> {
        service.setSnoozed(owner(request).id, id, input.until)
        return ApiResponse(data = true)
    }
}

// --- Synced Smart Views / Saved Searches ---

data class SavedSearchView(
    val id: String,
    val name: String,
    val query: String,
    val icon: String = "search",
    val createdAt: Long,
)

data class SavedSearchInput(
    @field:NotBlank @field:Size(min = 1, max = 80) val name: String,
    @field:NotBlank @field:Size(min = 1, max = 500) val query: String,
    @field:Size(max = 32) val icon: String = "search",
)

private const val MAX_SAVED_SEARCHES_PER_OWNER = 30
private val allowedSavedSearchIcons = setOf("search", "star", "attachment", "schedule", "label", "inbox", "filter")

@Service
@DependsOnDatabaseInitialization
class SavedSearchService(
    private val jdbc: JdbcTemplate,
    private val changes: ChangeFeed? = null,
) {
    init {
        jdbc.execute(
            """CREATE TABLE IF NOT EXISTS mail_saved_search (
                id VARCHAR(36) PRIMARY KEY,
                owner_id VARCHAR(36) NOT NULL,
                name VARCHAR(80) NOT NULL,
                query VARCHAR(500) NOT NULL,
                icon VARCHAR(32) NOT NULL DEFAULT 'search',
                created_at BIGINT NOT NULL
            )""",
        )
        ensureIndexes(jdbc, "mail_saved_search", mapOf("idx_saved_search_owner" to "owner_id, created_at"))
    }

    fun list(ownerId: String): List<SavedSearchView> = jdbc.query(
        "SELECT id,name,query,icon,created_at FROM mail_saved_search WHERE owner_id=? ORDER BY created_at ASC",
        { rs, _ ->
            SavedSearchView(
                id = rs.getString("id"),
                name = rs.getString("name"),
                query = rs.getString("query"),
                icon = rs.getString("icon"),
                createdAt = rs.getLong("created_at"),
            )
        },
        ownerId,
    )

    fun create(ownerId: String, input: SavedSearchInput): SavedSearchView {
        val name = input.name.trim()
        val query = input.query.trim()
        if (name.isEmpty() || name.length > 80) throw ApiException(400, "智能视图名称需为 1–80 个字符")
        if (query.isEmpty() || query.length > 500) throw ApiException(400, "搜索条件需为 1–500 个字符")
        val existingCount = jdbc.queryForObject(
            "SELECT COUNT(*) FROM mail_saved_search WHERE owner_id=?",
            Int::class.java,
            ownerId,
        ) ?: 0
        if (existingCount >= MAX_SAVED_SEARCHES_PER_OWNER) {
            throw ApiException(400, "最多保存 $MAX_SAVED_SEARCHES_PER_OWNER 个智能视图")
        }
        val icon = input.icon.trim().lowercase().takeIf { it in allowedSavedSearchIcons } ?: "search"
        val id = UUID.randomUUID().toString()
        val now = System.currentTimeMillis()
        jdbc.update(
            "INSERT INTO mail_saved_search(id,owner_id,name,query,icon,created_at) VALUES(?,?,?,?,?,?)",
            id, ownerId, name, query, icon, now,
        )
        changes?.bump(ownerId)
        return SavedSearchView(id, name, query, icon, now)
    }

    fun delete(ownerId: String, id: String) {
        val deleted = jdbc.update("DELETE FROM mail_saved_search WHERE id=? AND owner_id=?", id, ownerId)
        if (deleted == 0) throw ApiException(404, "智能视图不存在")
        changes?.bump(ownerId)
    }
}

@RestController
@RequestMapping("/api/v1/saved-searches")
class SavedSearchController(private val service: SavedSearchService) {
    @GetMapping
    fun list(request: HttpServletRequest): ApiResponse<List<SavedSearchView>> =
        ApiResponse(data = service.list(owner(request).id))

    @PostMapping
    fun create(
        @Valid @RequestBody input: SavedSearchInput,
        request: HttpServletRequest,
    ): ResponseEntity<ApiResponse<SavedSearchView>> =
        ResponseEntity.status(201).body(ApiResponse(data = service.create(owner(request).id, input)))

    @DeleteMapping("/{id}")
    fun delete(
        @PathVariable id: String,
        request: HttpServletRequest,
    ): ApiResponse<Boolean> {
        service.delete(owner(request).id, id)
        return ApiResponse(data = true)
    }
}
