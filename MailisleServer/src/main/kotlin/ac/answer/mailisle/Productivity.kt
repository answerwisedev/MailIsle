package ac.answer.mailisle

import com.fasterxml.jackson.annotation.JsonInclude
import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.validation.Valid
import jakarta.validation.constraints.NotBlank
import jakarta.validation.constraints.Size
import org.slf4j.LoggerFactory
import org.springframework.boot.sql.init.dependency.DependsOnDatabaseInitialization
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.scheduling.annotation.Scheduled
import org.springframework.stereotype.Repository
import org.springframework.stereotype.Service
import java.net.InetAddress
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.time.Duration
import java.util.UUID

@JsonInclude(JsonInclude.Include.NON_NULL)
data class UnsubscribeInfo(
    val url: String? = null,
    val mailto: String? = null,
    val oneClick: Boolean = false,
)

@JsonInclude(JsonInclude.Include.NON_NULL)
data class CalendarInviteView(
    val summary: String,
    val start: String? = null,
    val end: String? = null,
    val location: String? = null,
    val organizer: String? = null,
    val uid: String? = null,
    val method: String? = null,
    val description: String? = null,
)

@JsonInclude(JsonInclude.Include.NON_NULL)
data class MailAuthStatus(
    val spf: String? = null,
    val dkim: String? = null,
    val dmarc: String? = null,
)

data class UnsubscribeResult(
    val performed: Boolean,
    val method: String,
    val target: String?,
    val message: String,
)

data class SnoozeInput(val until: Long? = null)
data class ArchiveConversationInput(val archived: Boolean)
data class MuteInput(val muted: Boolean)
data class FolderCreateInput(@field:NotBlank @field:Size(max = 128) val name: String)

data class ScheduleSendRequest(
    @field:Valid val message: SendInput,
    val sendAt: Long,
)

data class ScheduledSendView(
    val id: String,
    val accountId: String,
    val from: String,
    val to: List<String>,
    val cc: List<String>,
    val bcc: List<String>,
    val subject: String,
    val bodyPreview: String,
    val sendAt: Long,
    val status: String,
    val lastError: String?,
    val createdAt: Long,
    val attachmentCount: Int = 0,
)

data class ConversationPreference(val snoozedUntil: Long?, val muted: Boolean, val archived: Boolean = false)

object MailMetadataParser {
    private val angleToken = Regex("<([^>]+)>")
    private val authSpf = Regex("\\bspf=(pass|fail|softfail|neutral|none|temperror|permerror)\\b", RegexOption.IGNORE_CASE)
    private val authDkim = Regex("\\bdkim=(pass|fail|none|neutral|temperror|permerror)\\b", RegexOption.IGNORE_CASE)
    private val authDmarc = Regex("\\bdmarc=(pass|fail|none|bestguesspass|temperror|permerror)\\b", RegexOption.IGNORE_CASE)

    fun parseUnsubscribe(listUnsubscribe: String?, listUnsubscribePost: String?): UnsubscribeInfo? {
        if (listUnsubscribe.isNullOrBlank()) return null
        var url: String? = null
        var mailto: String? = null
        for (match in angleToken.findAll(listUnsubscribe)) {
            val value = match.groupValues[1].trim()
            if (url == null && (value.startsWith("https://", true) || value.startsWith("http://", true))) {
                url = value.take(2048)
            } else if (mailto == null && value.startsWith("mailto:", true)) {
                mailto = value.take(512)
            }
        }
        if (url == null && mailto == null) return null
        val oneClick = url != null &&
            url.startsWith("https://", true) &&
            (listUnsubscribePost?.contains("List-Unsubscribe=One-Click", ignoreCase = true) == true)
        return UnsubscribeInfo(url = url, mailto = mailto, oneClick = oneClick)
    }

    fun parseAuthResults(headers: List<String>): MailAuthStatus? {
        if (headers.isEmpty()) return null
        val combined = headers.joinToString("; ")
        val spf = authSpf.find(combined)?.groupValues?.get(1)?.lowercase()
        val dkim = authDkim.find(combined)?.groupValues?.get(1)?.lowercase()
        val dmarc = authDmarc.find(combined)?.groupValues?.get(1)?.lowercase()
        if (spf == null && dkim == null && dmarc == null) return null
        return MailAuthStatus(spf = spf, dkim = dkim, dmarc = dmarc)
    }

    fun parseCalendarInvite(rawIcs: String): CalendarInviteView? {
        if (rawIcs.isBlank() || !rawIcs.contains("BEGIN:VEVENT", ignoreCase = true)) return null
        val unfolded = rawIcs.replace("\r\n ", "").replace("\r\n\t", "").replace("\n ", "").replace("\n\t", "")
        var method: String? = null
        var inEvent = false
        var summary: String? = null
        var start: String? = null
        var end: String? = null
        var location: String? = null
        var organizer: String? = null
        var uid: String? = null
        var description: String? = null

        fun unescape(v: String) = v.replace("\\n", "\n").replace("\\N", "\n").replace("\\,", ",").replace("\\;", ";").replace("\\\\", "\\").trim()

        for (rawLine in unfolded.lineSequence()) {
            val line = rawLine.trim()
            if (line.equals("BEGIN:VEVENT", true)) { inEvent = true; continue }
            if (line.equals("END:VEVENT", true)) { if (inEvent) break; continue }
            val colon = line.indexOf(':')
            if (colon <= 0) continue
            val propPart = line.substring(0, colon)
            val key = propPart.substringBefore(';').uppercase()
            val value = unescape(line.substring(colon + 1))
            if (!inEvent) {
                if (key == "METHOD" && method == null) method = value.uppercase()
                continue
            }
            when (key) {
                "SUMMARY" -> if (summary == null) summary = value.take(300)
                "DTSTART" -> if (start == null) start = formatIcsDate(value, propPart)
                "DTEND" -> if (end == null) end = formatIcsDate(value, propPart)
                "LOCATION" -> if (location == null && value.isNotBlank()) location = value.take(300)
                "ORGANIZER" -> if (organizer == null) {
                    val cn = Regex("CN=\"?([^\";:]+)\"?", RegexOption.IGNORE_CASE).find(propPart)?.groupValues?.get(1)
                    val email = value.removePrefix("mailto:").removePrefix("MAILTO:")
                    organizer = if (!cn.isNullOrBlank()) "$cn <$email>" else email
                }
                "UID" -> if (uid == null) uid = value.take(254)
                "DESCRIPTION" -> if (description == null && value.isNotBlank()) description = value.take(1000)
            }
        }
        val title = summary?.takeIf { it.isNotBlank() } ?: return null
        return CalendarInviteView(
            summary = title,
            start = start,
            end = end,
            location = location,
            organizer = organizer,
            uid = uid,
            method = method,
            description = description,
        )
    }

    private fun formatIcsDate(value: String, propPart: String): String {
        val m = Regex("^(\\d{4})(\\d{2})(\\d{2})(?:T(\\d{2})(\\d{2})(?:\\d{2})?(Z)?)?$").matchEntire(value.trim())
            ?: return value.take(64)
        val (y, mo, d, h, mi, z) = m.destructured
        if (h.isEmpty()) return "$y-$mo-$d"
        val tz = if (z == "Z") " UTC" else {
            Regex("TZID=([^;:]+)", RegexOption.IGNORE_CASE).find(propPart)?.groupValues?.get(1)?.let { " $it" }.orEmpty()
        }
        return "$y-$mo-$d $h:$mi$tz"
    }
}

@Repository
@DependsOnDatabaseInitialization
class ConversationPreferenceRepository(private val jdbc: JdbcTemplate, private val changes: ChangeFeed? = null) {
    fun forOwner(ownerId: String): Map<String, ConversationPreference> {
        val now = System.currentTimeMillis()
        val result = HashMap<String, ConversationPreference>()
        jdbc.query(
            "SELECT conversation_id, snoozed_until, muted, archived_at FROM conversation_preference WHERE owner_id=?",
            { rs, _ ->
                val rawSnooze = rs.getObject(2) as? Number
                val snooze = rawSnooze?.toLong()?.takeIf { it > now }
                val muted = rs.getBoolean(3)
                val archived = rs.getObject(4) != null
                if (snooze != null || muted || archived) {
                    result[rs.getString(1)] = ConversationPreference(snooze, muted, archived)
                }
            },
            ownerId,
        )
        return result
    }

    fun setSnooze(ownerId: String, conversationId: String, until: Long?) {
        if (conversationId.isBlank() || conversationId.length > 64) throw ApiException(400, "对话标识无效")
        val now = System.currentTimeMillis()
        if (until != null && (until < now + 30_000 || until > now + 366L * 86_400_000L)) {
            throw ApiException(400, "稍后处理时间应在当前时间 30 秒后至一年内")
        }
        val existing = jdbc.queryForList(
            "SELECT muted FROM conversation_preference WHERE owner_id=? AND conversation_id=?",
            ownerId, conversationId,
        ).firstOrNull()
        if (existing == null) {
            if (until != null) {
                jdbc.update(
                    "INSERT INTO conversation_preference(owner_id,conversation_id,snoozed_until,muted,updated_at) VALUES(?,?,?,FALSE,?)",
                    ownerId, conversationId, until, now,
                )
            }
        } else {
            jdbc.update(
                "UPDATE conversation_preference SET snoozed_until=?,updated_at=? WHERE owner_id=? AND conversation_id=?",
                until, now, ownerId, conversationId,
            )
        }
        changes?.bump(ownerId,setOf(conversationId))
    }

    @org.springframework.transaction.annotation.Transactional
    fun setArchived(ownerId: String, conversationId: String, archived: Boolean) {
        val now = System.currentTimeMillis()
        val changed = jdbc.update("""UPDATE conversation_preference SET archived_at=?,updated_at=?
            WHERE owner_id=? AND conversation_id=?""",if (archived) now else null,now,ownerId,conversationId)
        if (changed == 0 && archived) {
            jdbc.update("""INSERT INTO conversation_preference(owner_id,conversation_id,archived_at,updated_at)
                VALUES(?,?,?,?)""",ownerId,conversationId,now,now)
        }
        changes?.bump(ownerId,setOf(conversationId))
    }

    fun setMuted(ownerId: String, conversationId: String, muted: Boolean) {
        if (conversationId.isBlank() || conversationId.length > 64) throw ApiException(400, "对话标识无效")
        val now = System.currentTimeMillis()
        val updated = jdbc.update(
            "UPDATE conversation_preference SET muted=?,updated_at=? WHERE owner_id=? AND conversation_id=?",
            muted, now, ownerId, conversationId,
        )
        if (updated == 0) {
            jdbc.update(
                "INSERT INTO conversation_preference(owner_id,conversation_id,snoozed_until,muted,updated_at) VALUES(?,?,NULL,?,?)",
                ownerId, conversationId, muted, now,
            )
        }
        changes?.bump(ownerId,setOf(conversationId))
    }
}

@Service
@DependsOnDatabaseInitialization
class ScheduledSendService(
    private val jdbc: JdbcTemplate,
    private val mapper: ObjectMapper,
    private val accounts: AccountRepository,
    private val sendService: SendService,
    private val changes: ChangeFeed? = null,
) {
    private val log = LoggerFactory.getLogger(javaClass)

    fun schedule(
        ownerId: String,
        input: SendInput,
        sendAt: Long,
        attachments: List<OutboundAttachment> = emptyList(),
    ): ScheduledSendView {
        val now = System.currentTimeMillis()
        if (sendAt < now + 10_000 || sendAt > now + 366L * 86_400_000L) {
            throw ApiException(400, "定时发送时间应在 10 秒后至一年内")
        }
        try { UUID.fromString(input.requestId) } catch (_: Exception) { throw ApiException(400, "requestId 必须为 UUID") }
        val account = accounts.get(ownerId, input.accountId)
        if (account.view.identities.none { it.email.equals(input.from, true) }) {
            throw ApiException(400, "请选择该账户配置的发信身份")
        }
        val recipients = input.to + input.cc + input.bcc
        if (recipients.isEmpty() || recipients.size > 50) throw ApiException(400, "请填写 1–50 个收件人")
        recipients.forEach(::validAddress)
        if (input.subject.contains('\r') || input.subject.contains('\n')) throw ApiException(400, "邮件主题不能包含换行")
        if (attachments.size > MAX_SEND_ATTACHMENTS || attachments.sumOf { it.bytes.size.toLong() } > MAX_SEND_ATTACHMENT_BYTES) {
            throw ApiException(413, "每封邮件最多 8 个附件，合计不超过 10 MB")
        }
        if (attachments.any { !validAttachmentName(it.name) }) throw ApiException(400, "附件文件名无效")

        val sanitizedInput = if (input.bodyHtml.isNullOrBlank()) input.copy(bodyHtml = null)
        else input.copy(bodyHtml = mailHtml(input.bodyHtml))

        val id = UUID.randomUUID().toString()
        jdbc.update(
            """INSERT INTO scheduled_send(id,owner_id,account_id,request_id,send_at,payload_json,status,last_error,created_at,updated_at)
               VALUES(?,?,?,?,?,?,'SCHEDULED',NULL,?,?)""",
            id, ownerId, account.view.id, sanitizedInput.requestId, sendAt,
            mapper.writeValueAsString(sanitizedInput), now, now,
        )
        if (attachments.isNotEmpty()) {
            jdbc.batchUpdate(
                "INSERT INTO scheduled_send_attachment(scheduled_id,position_index,file_name,file_content) VALUES(?,?,?,?)",
                attachments.mapIndexed { idx, file -> arrayOf<Any>(id, idx, file.name, file.bytes) },
            )
        }
        changes?.bump(ownerId)
        return viewFor(id, sanitizedInput, sendAt, "SCHEDULED", null, now, attachments.size)
    }

    fun list(ownerId: String): List<ScheduledSendView> {
        val counts = HashMap<String, Int>()
        jdbc.query(
            """SELECT a.scheduled_id, COUNT(*) FROM scheduled_send_attachment a
               JOIN scheduled_send s ON s.id=a.scheduled_id WHERE s.owner_id=? GROUP BY a.scheduled_id""",
            { rs, _ -> counts[rs.getString(1)] = rs.getInt(2) },
            ownerId,
        )
        return jdbc.query(
            """SELECT id,payload_json,send_at,status,last_error,created_at FROM scheduled_send
               WHERE owner_id=? AND status IN ('SCHEDULED','SENDING','FAILED','UNKNOWN')
               ORDER BY send_at ASC LIMIT 100""",
            { rs, _ ->
                val id = rs.getString(1)
                val input = mapper.readValue(rs.getString(2), SendInput::class.java)
                viewFor(id, input, rs.getLong(3), rs.getString(4), rs.getString(5), rs.getLong(6), counts[id] ?: 0)
            },
            ownerId,
        )
    }

    fun cancel(ownerId: String, id: String) {
        val now = System.currentTimeMillis()
        val updated = jdbc.update(
            "UPDATE scheduled_send SET status='CANCELLED',updated_at=? WHERE id=? AND owner_id=? AND status='SCHEDULED'",
            now, id, ownerId,
        )
        if (updated == 0) {
            val exists = jdbc.queryForList("SELECT status FROM scheduled_send WHERE id=? AND owner_id=?", id, ownerId).firstOrNull()
                ?: throw ApiException(404, "定时邮件不存在")
            throw ApiException(409, "定时邮件当前状态为 ${exists["status"]}，无法取消")
        }
        jdbc.update("DELETE FROM scheduled_send_attachment WHERE scheduled_id=?", id)
        changes?.bump(ownerId)
    }

    @Scheduled(fixedDelay = 10_000, initialDelay = 15_000)
    fun processDue() {
        processDueAt(System.currentTimeMillis())
    }

    internal fun processDueAt(now: Long): Int {
        val dueIds = jdbc.queryForList(
            "SELECT id FROM scheduled_send WHERE status='SCHEDULED' AND send_at<=? ORDER BY send_at ASC LIMIT 20",
            String::class.java,
            now,
        )
        var processed = 0
        for (id in dueIds) {
            // Atomic claim prevents duplicate delivery across threads or instances.
            val claimed = jdbc.update(
                "UPDATE scheduled_send SET status='SENDING',updated_at=? WHERE id=? AND status='SCHEDULED'",
                System.currentTimeMillis(), id,
            )
            if (claimed == 0) continue
            processed++
            val row = jdbc.queryForList("SELECT owner_id,payload_json FROM scheduled_send WHERE id=?", id).firstOrNull() ?: continue
            val ownerId = row["owner_id"] as String
            val input = mapper.readValue(row["payload_json"] as String, SendInput::class.java)
            val attachments = jdbc.query(
                "SELECT file_name,file_content FROM scheduled_send_attachment WHERE scheduled_id=? ORDER BY position_index ASC",
                { rs, _ -> OutboundAttachment(rs.getString(1), rs.getBytes(2)) },
                id,
            )
            try {
                val res = sendService.send(ownerId, input, attachments)
                val status = if (res.status == "SENT") "SENT" else res.status
                jdbc.update(
                    "UPDATE scheduled_send SET status=?,last_error=?,updated_at=? WHERE id=?",
                    status, if (status == "SENT") null else "发信状态：$status", System.currentTimeMillis(), id,
                )
                if (status == "SENT") {
                    jdbc.update("DELETE FROM scheduled_send_attachment WHERE scheduled_id=?", id)
                }
            } catch (e: Exception) {
                log.warn("Scheduled send {} failed: {}", id, e.javaClass.simpleName)
                val status = if (e is ApiException && e.status in listOf(400, 404, 422)) "FAILED" else "UNKNOWN"
                jdbc.update(
                    "UPDATE scheduled_send SET status=?,last_error=?,updated_at=? WHERE id=?",
                    status, (e.message ?: "定时发送失败").take(450), System.currentTimeMillis(), id,
                )
            }
            changes?.bump(ownerId)
        }
        return processed
    }

    private fun viewFor(
        id: String,
        input: SendInput,
        sendAt: Long,
        status: String,
        lastError: String?,
        createdAt: Long,
        attachmentCount: Int,
    ) = ScheduledSendView(
        id = id,
        accountId = input.accountId,
        from = input.from,
        to = input.to,
        cc = input.cc,
        bcc = input.bcc,
        subject = input.subject,
        bodyPreview = input.bodyText.trim().take(160),
        sendAt = sendAt,
        status = status,
        lastError = lastError,
        createdAt = createdAt,
        attachmentCount = attachmentCount,
    )
}

@Service
class UnsubscribeService(
    private val mailService: MailService,
    private val properties: MailProperties,
) {
    private val http = HttpClient.newBuilder()
        .connectTimeout(Duration.ofMillis(properties.connectionTimeoutMs.toLong()))
        .followRedirects(HttpClient.Redirect.NEVER)
        .build()

    fun unsubscribe(ownerId: String, messageId: String): UnsubscribeResult {
        val detail = mailService.detail(ownerId, messageId)
        val info = detail.unsubscribe ?: throw ApiException(422, "该邮件未提供标准的退订信息（List-Unsubscribe）")
        val url = info.url
        if (info.oneClick && url != null) {
            val uri = validateUnsubscribeUri(url)
            val request = HttpRequest.newBuilder(uri)
                .timeout(Duration.ofMillis(properties.connectionTimeoutMs.toLong()))
                .header("Content-Type", "application/x-www-form-urlencoded")
                .header("User-Agent", "MailIsle/1.0")
                .POST(HttpRequest.BodyPublishers.ofString("List-Unsubscribe=One-Click"))
                .build()
            val response = try {
                http.send(request, HttpResponse.BodyHandlers.discarding())
            } catch (_: Exception) {
                throw ApiException(502, "无法连接退订地址，请稍后重试或手动打开退订链接")
            }
            if (response.statusCode() !in 200..299) {
                return UnsubscribeResult(
                    performed = false,
                    method = "URL",
                    target = url,
                    message = "发件方未接受一键退订（HTTP ${response.statusCode()}），请在浏览器中打开退订链接",
                )
            }
            return UnsubscribeResult(
                performed = true,
                method = "ONE_CLICK_POST",
                target = url,
                message = "已按 RFC 8058 向发件方提交一键退订请求",
            )
        }
        if (url != null) {
            return UnsubscribeResult(false, "URL", url, "请在浏览器中打开退订链接完成确认")
        }
        return UnsubscribeResult(false, "MAILTO", info.mailto, "请向该退订地址发送邮件完成退订")
    }

    private fun validateUnsubscribeUri(raw: String): URI {
        val uri = runCatching { URI(raw.trim()) }.getOrElse { throw ApiException(400, "退订地址无效") }
        val schemeOk = uri.scheme.equals("https", true) || (uri.scheme.equals("http", true) && properties.allowInsecureMail)
        if (!schemeOk || uri.host.isNullOrBlank() || uri.userInfo != null) {
            throw ApiException(400, "仅支持安全的 HTTPS 退订链接")
        }
        if (!properties.allowPrivateMailHosts) {
            val addresses = try { InetAddress.getAllByName(uri.host) } catch (_: Exception) {
                throw ApiException(400, "无法解析退订服务器地址")
            }
            if (addresses.any(::unsafeMailAddress)) {
                throw ApiException(400, "已阻止向内网或本机地址发送退订请求")
            }
        }
        return uri
    }
}
