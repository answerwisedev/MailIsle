package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.servlet.http.HttpServletRequest
import jakarta.validation.Valid
import jakarta.validation.constraints.NotBlank
import jakarta.validation.constraints.Size
import org.springframework.boot.sql.init.dependency.DependsOnDatabaseInitialization
import org.springframework.dao.DuplicateKeyException
import org.springframework.http.MediaType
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
        val key = normalizeMessageKey(messageKey)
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
        val key = normalizeMessageKey(messageKey)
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
            "SELECT message_key,label_id FROM mail_message_label WHERE owner_id=? ORDER BY created_at ASC",
            { rs, _ -> map.getOrPut(rs.getString(1)) { mutableListOf() }.add(rs.getString(2)) },
            ownerId,
        )
        return map
    }

    fun messagesForLabel(ownerId: String, labelId: String): List<MessageSummary> {
        val keys = jdbc.queryForList(
            "SELECT message_key FROM mail_message_label WHERE owner_id=? AND label_id=?",
            String::class.java, ownerId, labelId,
        ).toSet()
        if (keys.isEmpty()) return emptyList()
        val matched = mutableListOf<MessageSummary>()
        jdbc.query(
            "SELECT summary_json FROM mail_cache WHERE owner_id=? ORDER BY received_at DESC LIMIT 3000",
            { rs, _ ->
                val summary = mapper.readValue(rs.getString(1), MessageSummary::class.java)
                if (!summary.inTrash && (summary.id in keys || (summary.messageId != null && summary.messageId in keys))) {
                    matched += summary
                }
            },
            ownerId,
        )
        return matched.take(100)
    }

    fun normalizeMessageKey(raw: String): String {
        val trimmed = raw.trim()
        if (trimmed.isEmpty() || trimmed.length > 255) throw ApiException(400, "邮件标识无效")
        return trimmed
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
)

data class RuleRunResult(val matched: Int, val applied: Int, val errors: List<String>)

@Service
@DependsOnDatabaseInitialization
class MailRuleService(
    private val jdbc: JdbcTemplate,
    private val mapper: ObjectMapper,
    private val mailService: MailService,
    private val labelService: LabelService,
    private val changes: ChangeFeed? = null,
) {
    fun list(ownerId: String): List<MailRuleView> = jdbc.query(
        """SELECT id,name,enabled,match_from,match_subject,match_has_attachment,
                  action_mark_read,action_archive,action_spam,action_move_folder,action_label_id,created_at
           FROM mail_rule WHERE owner_id=? ORDER BY created_at ASC""",
        { rs, _ ->
            MailRuleView(
                rs.getString(1), rs.getString(2), rs.getBoolean(3),
                rs.getString(4), rs.getString(5), rs.getBoolean(6),
                rs.getBoolean(7), rs.getBoolean(8), rs.getBoolean(9),
                rs.getString(10), rs.getString(11), rs.getLong(12),
            )
        },
        ownerId,
    )

    private fun validate(input: MailRuleInput) {
        if (input.matchFrom.isBlank() && input.matchSubject.isBlank() && !input.matchHasAttachment) {
            throw ApiException(400, "请至少设置一个匹配条件（发件人、主题或含附件）")
        }
        if (!input.actionMarkRead && !input.actionArchive && !input.actionSpam &&
            input.actionMoveFolder.isNullOrBlank() && input.actionLabelId.isNullOrBlank()) {
            throw ApiException(400, "请至少设置一个执行动作")
        }
    }

    fun create(ownerId: String, input: MailRuleInput): MailRuleView {
        validate(input)
        val count = jdbc.queryForObject("SELECT COUNT(*) FROM mail_rule WHERE owner_id=?", Int::class.java, ownerId) ?: 0
        if (count >= 100) throw ApiException(400, "最多创建 100 条自动分拣规则")
        val id = UUID.randomUUID().toString()
        val now = System.currentTimeMillis()
        jdbc.update(
            """INSERT INTO mail_rule(id,owner_id,name,enabled,match_from,match_subject,match_has_attachment,
               action_mark_read,action_archive,action_spam,action_move_folder,action_label_id,created_at)
               VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)""",
            id, ownerId, input.name.trim(), input.enabled,
            input.matchFrom.trim(), input.matchSubject.trim(), input.matchHasAttachment,
            input.actionMarkRead, input.actionArchive, input.actionSpam,
            input.actionMoveFolder?.trim()?.takeIf { it.isNotEmpty() },
            input.actionLabelId?.trim()?.takeIf { it.isNotEmpty() },
            now,
        )
        changes?.bump(ownerId)
        return list(ownerId).first { it.id == id }
    }

    fun update(ownerId: String, id: String, input: MailRuleInput): MailRuleView {
        validate(input)
        val updated = jdbc.update(
            """UPDATE mail_rule SET name=?,enabled=?,match_from=?,match_subject=?,match_has_attachment=?,
               action_mark_read=?,action_archive=?,action_spam=?,action_move_folder=?,action_label_id=?
               WHERE id=? AND owner_id=?""",
            input.name.trim(), input.enabled,
            input.matchFrom.trim(), input.matchSubject.trim(), input.matchHasAttachment,
            input.actionMarkRead, input.actionArchive, input.actionSpam,
            input.actionMoveFolder?.trim()?.takeIf { it.isNotEmpty() },
            input.actionLabelId?.trim()?.takeIf { it.isNotEmpty() },
            id, ownerId,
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

    fun matches(rule: MailRuleView, summary: MessageSummary): Boolean {
        if (!rule.enabled || summary.outgoing || summary.inTrash) return false
        if (rule.matchFrom.isNotBlank() &&
            !summary.from.email.contains(rule.matchFrom, true) &&
            !summary.from.name.contains(rule.matchFrom, true)) {
            return false
        }
        if (rule.matchSubject.isNotBlank() && !summary.subject.contains(rule.matchSubject, true)) {
            return false
        }
        if (rule.matchHasAttachment && summary.attachmentNames.isNullOrEmpty()) {
            return false
        }
        return true
    }

    fun runAgainstRecent(ownerId: String, dryRun: Boolean = false): RuleRunResult {
        val rules = list(ownerId).filter { it.enabled }
        if (rules.isEmpty()) return RuleRunResult(0, 0, emptyList())
        val recent = jdbc.query(
            "SELECT summary_json FROM mail_cache WHERE owner_id=? AND outgoing=FALSE ORDER BY received_at DESC LIMIT 200",
            { rs, _ -> mapper.readValue(rs.getString(1), MessageSummary::class.java) },
            ownerId,
        ).filter { !it.inTrash && !it.outgoing }

        var matched = 0
        var applied = 0
        val errors = mutableListOf<String>()
        for (summary in recent) {
            val matching = rules.filter { matches(it, summary) }
            if (matching.isEmpty()) continue
            matched++
            if (dryRun) continue
            for (rule in matching) {
                try {
                    if (!rule.actionLabelId.isNullOrBlank()) {
                        labelService.addMessageLabel(ownerId, summary.id, rule.actionLabelId)
                    }
                    if (rule.actionMarkRead && summary.unread) {
                        mailService.seen(ownerId, summary.id, true)
                    }
                    when {
                        rule.actionSpam -> mailService.markSpam(ownerId, summary.id)
                        rule.actionArchive -> mailService.archive(ownerId, summary.id)
                        !rule.actionMoveFolder.isNullOrBlank() -> mailService.move(ownerId, summary.id, rule.actionMoveFolder)
                    }
                    applied++
                } catch (e: ApiException) {
                    if (errors.size < 10) errors += "${rule.name}: ${e.message}"
                }
            }
        }
        return RuleRunResult(matched, applied, errors)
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

// --- Safe SSRF-Protected External Image Proxy ---

@RestController
@RequestMapping("/api/v1/media")
class MediaProxyController {
    private val client = java.net.http.HttpClient.newBuilder()
        .connectTimeout(java.time.Duration.ofSeconds(10))
        .followRedirects(java.net.http.HttpClient.Redirect.NEVER)
        .build()

    @GetMapping("/proxy")
    fun proxyImage(@RequestParam url: String, request: HttpServletRequest): ResponseEntity<ByteArray> {
        owner(request) // require authenticated session
        val trimmed = url.trim()
        if (trimmed.isEmpty() || trimmed.length > 2048) {
            throw ApiException(400, "图片地址无效")
        }
        var current = parseAndValidatePublicUri(trimmed)
        var response: java.net.http.HttpResponse<java.io.InputStream>? = null
        for (hop in 0..4) {
            val req = java.net.http.HttpRequest.newBuilder(current)
                .GET()
                .timeout(java.time.Duration.ofSeconds(18))
                .header(
                    "User-Agent",
                    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
                )
                .header("Accept", "image/avif,image/webp,image/png,image/jpeg,image/gif,*/*;q=0.8")
                .build()
            val res = try {
                client.send(req, java.net.http.HttpResponse.BodyHandlers.ofInputStream())
            } catch (_: Exception) {
                throw ApiException(502, "外部图片获取失败")
            }
            val code = res.statusCode()
            if (code in setOf(301, 302, 303, 307, 308)) {
                val loc = res.headers().firstValue("location").orElse("").trim()
                res.body().close()
                if (loc.isEmpty() || hop == 4) throw ApiException(502, "外部图片重定向过多")
                current = parseAndValidatePublicUri(current.resolve(loc).toString())
                continue
            }
            response = res
            break
        }
        val res = response ?: throw ApiException(502, "外部图片获取失败")
        res.body().use { stream ->
            if (res.statusCode() != 200) throw ApiException(502, "外部图片返回 HTTP ${res.statusCode()}")
            val maxBytes = 10 * 1024 * 1024
            val declaredLen = res.headers().firstValueAsLong("content-length").orElse(-1L)
            if (declaredLen > maxBytes) throw ApiException(413, "外部图片超过 10 MB 限制")
            val baos = java.io.ByteArrayOutputStream()
            val buf = ByteArray(16 * 1024)
            var total = 0
            while (true) {
                val n = stream.read(buf)
                if (n <= 0) break
                total += n
                if (total > maxBytes) throw ApiException(413, "外部图片超过 10 MB 限制")
                baos.write(buf, 0, n)
            }
            val bytes = baos.toByteArray()
            val rawType = res.headers().firstValue("content-type").orElse("").substringBefore(';').trim().lowercase()
            val mediaType = resolveImageMediaType(rawType, bytes)
                ?: throw ApiException(415, "目标资源不是有效的图片")
            return ResponseEntity.ok()
                .contentType(mediaType)
                .header("X-Content-Type-Options", "nosniff")
                .header("Cache-Control", "private, max-age=3600")
                .body(bytes)
        }
    }

    private fun parseAndValidatePublicUri(raw: String): java.net.URI {
        val uri = try {
            java.net.URI(raw)
        } catch (_: Exception) {
            throw ApiException(400, "图片地址格式无效")
        }
        val scheme = uri.scheme?.lowercase()
        if (scheme != "http" && scheme != "https") throw ApiException(400, "仅支持 HTTP/HTTPS 图片地址")
        if (!uri.userInfo.isNullOrEmpty()) throw ApiException(400, "不允许携带凭据的图片地址")
        val host = uri.host?.trim()?.lowercase()
        if (host.isNullOrEmpty() || host == "localhost" || host.endsWith(".local") || host.endsWith(".internal")) {
            throw ApiException(403, "禁止访问内网图片地址")
        }
        val addresses = try {
            java.net.InetAddress.getAllByName(host)
        } catch (_: Exception) {
            throw ApiException(502, "无法解析图片主机")
        }
        if (addresses.isEmpty() || addresses.any(::isBlockedAddress)) {
            throw ApiException(403, "禁止访问私网或保留地址")
        }
        return uri
    }

    private fun isBlockedAddress(addr: java.net.InetAddress): Boolean {
        if (addr.isAnyLocalAddress || addr.isLoopbackAddress || addr.isLinkLocalAddress ||
            addr.isSiteLocalAddress || addr.isMulticastAddress
        ) return true
        val raw = addr.address
        if (raw.size == 4) {
            val b0 = raw[0].toInt() and 0xFF
            val b1 = raw[1].toInt() and 0xFF
            if (b0 == 0 || b0 == 10 || b0 == 127) return true
            if (b0 == 100 && b1 in 64..127) return true // CGNAT 100.64.0.0/10
            if (b0 == 169 && b1 == 254) return true
            if (b0 == 172 && b1 in 16..31) return true
            if (b0 == 192 && b1 == 168) return true
            if (b0 >= 224) return true
        } else if (raw.size == 16) {
            val b0 = raw[0].toInt() and 0xFF
            if ((b0 and 0xFE) == 0xFC) return true // fc00::/7 ULA
        }
        return false
    }

    private fun resolveImageMediaType(contentType: String, bytes: ByteArray): MediaType? {
        if (contentType.startsWith("image/")) {
            return try {
                MediaType.parseMediaType(contentType)
            } catch (_: Exception) {
                MediaType.IMAGE_PNG
            }
        }
        if (bytes.size >= 4) {
            if (bytes[0] == 0x89.toByte() && bytes[1] == 0x50.toByte() && bytes[2] == 0x4E.toByte() && bytes[3] == 0x47.toByte()) {
                return MediaType.IMAGE_PNG
            }
            if (bytes[0] == 0xFF.toByte() && bytes[1] == 0xD8.toByte() && bytes[2] == 0xFF.toByte()) {
                return MediaType.IMAGE_JPEG
            }
            if (bytes[0] == 0x47.toByte() && bytes[1] == 0x49.toByte() && bytes[2] == 0x46.toByte()) {
                return MediaType.IMAGE_GIF
            }
            if (bytes.size >= 12 && bytes[0] == 0x52.toByte() && bytes[1] == 0x49.toByte() &&
                bytes[8] == 0x57.toByte() && bytes[9] == 0x45.toByte() && bytes[10] == 0x42.toByte() && bytes[11] == 0x50.toByte()
            ) {
                return MediaType("image", "webp")
            }
        }
        return null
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
    private fun normalizeKey(raw: String): String {
        val key = raw.trim()
        if (key.isEmpty() || key.length > 255) throw ApiException(400, "邮件标识无效")
        return key
    }

    fun state(ownerId: String): MessageTriageStateView {
        val now = System.currentTimeMillis()
        val pinnedIds = mutableListOf<String>()
        val snoozed = linkedMapOf<String, Long>()
        jdbc.query(
            "SELECT message_key, pinned, snoozed_until FROM mail_message_triage WHERE owner_id=? ORDER BY updated_at DESC",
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
        val key = normalizeKey(messageKey)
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
        val key = normalizeKey(messageKey)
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
