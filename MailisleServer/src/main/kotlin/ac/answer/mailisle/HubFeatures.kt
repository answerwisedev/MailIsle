package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.servlet.http.HttpServletRequest
import jakarta.validation.Valid
import jakarta.validation.constraints.NotBlank
import jakarta.validation.constraints.Size
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.stereotype.Service
import org.springframework.web.bind.annotation.*
import java.util.Locale

data class AttachmentHubItem(
    val messageId: String,
    val downloadMessageId: String,
    val accountId: String,
    val accountName: String,
    val subject: String,
    val from: MailAddress,
    val receivedAt: Long,
    val part: String?,
    val name: String,
    val contentType: String,
    val size: Int,
    val category: String, // image | pdf | document | archive | other
    val needsDetail: Boolean = false,
)

data class AttachmentHubPage(
    val items: List<AttachmentHubItem>,
    val total: Int,
    val hasMore: Boolean,
    val counts: Map<String, Int>,
)

data class SubscriptionItem(
    val senderEmail: String,
    val senderName: String,
    val domain: String,
    val messageCount: Int,
    val unreadCount: Int,
    val latestReceivedAt: Long,
    val latestSubject: String,
    val sampleMessageId: String,
    val canUnsubscribe: Boolean,
    val oneClickUnsubscribe: Boolean,
    val unsubscribeUrl: String? = null,
    val accountIds: List<String>,
)

data class SubscriptionHubPage(
    val items: List<SubscriptionItem>,
    val totalSenders: Int,
    val totalMessages: Int,
)

data class SubscriptionUnsubscribeInput(
    @field:Size(max = 512) val messageId: String? = null,
    @field:Size(max = 254) val senderEmail: String? = null,
)

data class SubscriptionCleanupInput(
    @field:NotBlank @field:Size(max = 254) val senderEmail: String = "",
    @field:Size(max = 16) val action: String = "ARCHIVE", // ARCHIVE | TRASH
    @field:Size(max = 64) val accountId: String? = null,
    val limit: Int = 50,
)

@Service
class HubFeatureService(
    private val jdbc: JdbcTemplate,
    private val mapper: ObjectMapper,
    private val mailService: MailService,
    private val unsubscribeService: UnsubscribeService,
) {
    fun listAttachments(
        ownerId: String,
        accountId: String? = null,
        type: String = "all",
        query: String? = null,
        limit: Int = 80,
        offset: Int = 0,
    ): AttachmentHubPage {
        val safeLimit = limit.coerceIn(1, 200)
        val safeOffset = offset.coerceAtLeast(0)
        val filterType = type.trim().lowercase(Locale.ROOT).ifEmpty { "all" }
        val q = query?.trim()?.lowercase(Locale.ROOT).orEmpty()
        val acct = accountId?.trim()?.takeIf { it.isNotEmpty() }

        val rows = if (acct != null) {
            jdbc.query(
                """SELECT summary_json, detail_json FROM mail_cache
                   WHERE owner_id=? AND detached=FALSE AND account_id=? ORDER BY received_at DESC LIMIT 1200""",
                { rs, _ -> rs.getString(1) to rs.getString(2) },
                ownerId, acct,
            )
        } else {
            jdbc.query(
                """SELECT summary_json, detail_json FROM mail_cache
                   WHERE owner_id=? AND detached=FALSE ORDER BY received_at DESC LIMIT 1200""",
                { rs, _ -> rs.getString(1) to rs.getString(2) },
                ownerId,
            )
        }

        val allItems = mutableListOf<AttachmentHubItem>()
        val counts = linkedMapOf(
            "all" to 0,
            "image" to 0,
            "pdf" to 0,
            "document" to 0,
            "archive" to 0,
            "other" to 0,
        )

        for ((summaryJson, detailJson) in rows) {
            val summary = runCatching { mapper.readValue(summaryJson, MessageSummary::class.java) }.getOrNull() ?: continue
            if (summary.hiddenFromContacts) continue
            val detail = detailJson?.let { runCatching { mapper.readValue(it, MessageDetail::class.java) }.getOrNull() }

            val extracted = when {
                detail != null -> detail.attachments
                    .filter { !it.inline }
                    .map { att ->
                        val cat = classifyAttachment(att.name, att.contentType)
                        AttachmentHubItem(
                            messageId = summary.id,
                            downloadMessageId = att.downloadMessageId ?: summary.id,
                            accountId = summary.accountId,
                            accountName = summary.accountName,
                            subject = summary.subject,
                            from = summary.from,
                            receivedAt = summary.receivedAt,
                            part = att.part,
                            name = att.name,
                            contentType = att.contentType,
                            size = att.size,
                            category = cat,
                            needsDetail = false,
                        )
                    }
                !summary.attachmentNames.isNullOrEmpty() -> summary.attachmentNames.map { fileName ->
                    val mime = guessMime(fileName)
                    val cat = classifyAttachment(fileName, mime)
                    AttachmentHubItem(
                        messageId = summary.id,
                        downloadMessageId = summary.id,
                        accountId = summary.accountId,
                        accountName = summary.accountName,
                        subject = summary.subject,
                        from = summary.from,
                        receivedAt = summary.receivedAt,
                        part = null,
                        name = fileName,
                        contentType = mime,
                        size = 0,
                        category = cat,
                        needsDetail = true,
                    )
                }
                else -> emptyList()
            }

            for (item in extracted) {
                if (q.isNotEmpty()) {
                    val hay = "${item.name}\n${item.subject}\n${item.from.name}\n${item.from.email}".lowercase(Locale.ROOT)
                    if (!hay.contains(q)) continue
                }
                counts["all"] = (counts["all"] ?: 0) + 1
                counts[item.category] = (counts[item.category] ?: 0) + 1
                if (filterType == "all" || item.category == filterType) {
                    allItems += item
                }
            }
        }

        val total = allItems.size
        val page = if (safeOffset >= total) emptyList() else allItems.subList(safeOffset, minOf(safeOffset + safeLimit, total))
        return AttachmentHubPage(
            items = page,
            total = total,
            hasMore = safeOffset + page.size < total,
            counts = counts,
        )
    }

    fun listSubscriptions(
        ownerId: String,
        accountId: String? = null,
        query: String? = null,
        limit: Int = 60,
    ): SubscriptionHubPage {
        val safeLimit = limit.coerceIn(1, 200)
        val q = query?.trim()?.lowercase(Locale.ROOT).orEmpty()
        val acct = accountId?.trim()?.takeIf { it.isNotEmpty() }

        val rows = if (acct != null) {
            jdbc.query(
                """SELECT summary_json, detail_json FROM mail_cache
                   WHERE owner_id=? AND detached=FALSE AND account_id=? AND outgoing=FALSE ORDER BY received_at DESC LIMIT 1500""",
                { rs, _ -> rs.getString(1) to rs.getString(2) },
                ownerId, acct,
            )
        } else {
            jdbc.query(
                """SELECT summary_json, detail_json FROM mail_cache
                   WHERE owner_id=? AND detached=FALSE AND outgoing=FALSE ORDER BY received_at DESC LIMIT 1500""",
                { rs, _ -> rs.getString(1) to rs.getString(2) },
                ownerId,
            )
        }

        class Acc(
            val senderEmail: String,
            var senderName: String,
            val domain: String,
            var messageCount: Int = 0,
            var unreadCount: Int = 0,
            var latestReceivedAt: Long = 0,
            var latestSubject: String = "",
            var sampleMessageId: String = "",
            var unsubMessageId: String? = null,
            var canUnsubscribe: Boolean = false,
            var oneClickUnsubscribe: Boolean = false,
            var unsubscribeUrl: String? = null,
            val accountIds: MutableSet<String> = linkedSetOf(),
            var isSubscription: Boolean = false,
        )

        val groups = linkedMapOf<String, Acc>()
        for ((summaryJson, detailJson) in rows) {
            val summary = runCatching { mapper.readValue(summaryJson, MessageSummary::class.java) }.getOrNull() ?: continue
            if (summary.hiddenFromContacts || summary.outgoing) continue
            val email = summary.from.email.trim().lowercase(Locale.ROOT)
            if (email.isBlank() || '@' !in email) continue
            val detail = detailJson?.let { runCatching { mapper.readValue(it, MessageDetail::class.java) }.getOrNull() }
            val unsub = detail?.unsubscribe
            val classifiedAutomated = ContactClassifier.classify(email, summary.subject, hasOutgoing = false) ==
                ContactClassifier.NOTIFICATIONS

            val acc = groups.getOrPut(email) {
                Acc(
                    senderEmail = email,
                    senderName = summary.from.name.ifBlank { email },
                    domain = email.substringAfter('@'),
                )
            }
            if (acc.messageCount == 0 || summary.receivedAt >= acc.latestReceivedAt) {
                acc.latestReceivedAt = summary.receivedAt
                acc.latestSubject = summary.subject
                acc.sampleMessageId = summary.id
                if (summary.from.name.isNotBlank()) acc.senderName = summary.from.name
            }
            acc.messageCount++
            if (summary.unread) acc.unreadCount++
            acc.accountIds += summary.accountId
            if (classifiedAutomated || unsub != null) {
                acc.isSubscription = true
            }
            if (unsub != null && !acc.canUnsubscribe) {
                acc.canUnsubscribe = true
                acc.oneClickUnsubscribe = unsub.oneClick
                acc.unsubscribeUrl = unsub.url ?: unsub.mailto
                acc.unsubMessageId = summary.id
            }
        }

        val items = groups.values
            .filter { it.isSubscription }
            .filter {
                if (q.isEmpty()) true
                else "${it.senderName}\n${it.senderEmail}\n${it.domain}\n${it.latestSubject}".lowercase(Locale.ROOT).contains(q)
            }
            .sortedWith(compareByDescending<Acc> { it.messageCount }.thenByDescending { it.latestReceivedAt })
            .map {
                SubscriptionItem(
                    senderEmail = it.senderEmail,
                    senderName = it.senderName,
                    domain = it.domain,
                    messageCount = it.messageCount,
                    unreadCount = it.unreadCount,
                    latestReceivedAt = it.latestReceivedAt,
                    latestSubject = it.latestSubject,
                    sampleMessageId = it.unsubMessageId ?: it.sampleMessageId,
                    canUnsubscribe = it.canUnsubscribe,
                    oneClickUnsubscribe = it.oneClickUnsubscribe,
                    unsubscribeUrl = it.unsubscribeUrl,
                    accountIds = it.accountIds.toList(),
                )
            }

        val totalMessages = items.sumOf { it.messageCount }
        return SubscriptionHubPage(
            items = items.take(safeLimit),
            totalSenders = items.size,
            totalMessages = totalMessages,
        )
    }

    fun unsubscribe(ownerId: String, input: SubscriptionUnsubscribeInput): UnsubscribeResult {
        val targetMessageId = input.messageId?.trim()?.takeIf { it.isNotEmpty() }
            ?: findLatestUnsubscribeMessageId(ownerId, input.senderEmail)
            ?: throw ApiException(422, "未找到该发件人包含退订头的邮件")
        return unsubscribeService.unsubscribe(ownerId, targetMessageId)
    }

    fun cleanup(ownerId: String, input: SubscriptionCleanupInput): BatchMailResult {
        val sender = input.senderEmail.trim().lowercase(Locale.ROOT)
        if (sender.isBlank() || '@' !in sender) throw ApiException(400, "无效的发件人邮箱")
        val action = when (input.action.trim().uppercase(Locale.ROOT)) {
            "ARCHIVE" -> BatchMailAction.ARCHIVE
            "TRASH" -> BatchMailAction.TRASH
            else -> throw ApiException(400, "仅支持 ARCHIVE 或 TRASH 清理操作")
        }
        val cap = input.limit.coerceIn(1, 50)
        val acct = input.accountId?.trim()?.takeIf { it.isNotEmpty() }
        val rows = if (acct != null) {
            jdbc.query(
                """SELECT summary_json FROM mail_cache
                   WHERE owner_id=? AND detached=FALSE AND account_id=? AND outgoing=FALSE ORDER BY received_at DESC LIMIT 1500""",
                { rs, _ -> rs.getString(1) },
                ownerId, acct,
            )
        } else {
            jdbc.query(
                """SELECT summary_json FROM mail_cache
                   WHERE owner_id=? AND detached=FALSE AND outgoing=FALSE ORDER BY received_at DESC LIMIT 1500""",
                { rs, _ -> rs.getString(1) },
                ownerId,
            )
        }
        val ids = mutableListOf<String>()
        for (summaryJson in rows) {
            val summary = runCatching { mapper.readValue(summaryJson, MessageSummary::class.java) }.getOrNull() ?: continue
            if (summary.hiddenFromContacts || summary.outgoing) continue
            if (summary.from.email.trim().lowercase(Locale.ROOT) == sender) {
                ids += summary.id
                if (ids.size >= cap) break
            }
        }
        if (ids.isEmpty()) return BatchMailResult(emptyList(), emptyList())
        return mailService.batch(ownerId, BatchMailInput(ids = ids, action = action))
    }

    private fun findLatestUnsubscribeMessageId(ownerId: String, rawSender: String?): String? {
        val sender = rawSender?.trim()?.lowercase(Locale.ROOT)?.takeIf { it.isNotEmpty() } ?: return null
        val rows = jdbc.query(
            """SELECT summary_json, detail_json FROM mail_cache
               WHERE owner_id=? AND detached=FALSE AND outgoing=FALSE ORDER BY received_at DESC LIMIT 1000""",
            { rs, _ -> rs.getString(1) to rs.getString(2) },
            ownerId,
        )
        var fallbackId: String? = null
        for ((summaryJson, detailJson) in rows) {
            val summary = runCatching { mapper.readValue(summaryJson, MessageSummary::class.java) }.getOrNull() ?: continue
            if (summary.hiddenFromContacts || summary.from.email.trim().lowercase(Locale.ROOT) != sender) continue
            if (fallbackId == null) fallbackId = summary.id
            val detail = detailJson?.let { runCatching { mapper.readValue(it, MessageDetail::class.java) }.getOrNull() }
            if (detail?.unsubscribe != null) return summary.id
        }
        return fallbackId
    }

    companion object {
        internal fun guessMime(name: String): String =
            org.springframework.http.MediaTypeFactory.getMediaType(name)
                .map { it.toString() }
                .orElse("application/octet-stream")

        internal fun classifyAttachment(name: String, contentType: String): String {
            val mime = contentType.trim().lowercase(Locale.ROOT)
            val ext = name.substringAfterLast('.', "").lowercase(Locale.ROOT)
            return when {
                mime.startsWith("image/") || ext in setOf("png", "jpg", "jpeg", "gif", "webp", "bmp", "svg", "heic") -> "image"
                mime == "application/pdf" || ext == "pdf" -> "pdf"
                mime.contains("zip") || mime.contains("tar") || mime.contains("gzip") || mime.contains("rar") || mime.contains("7z") ||
                    ext in setOf("zip", "tar", "gz", "tgz", "rar", "7z", "bz2", "xz") -> "archive"
                mime.startsWith("text/") || mime.contains("word") || mime.contains("excel") || mime.contains("spreadsheet") ||
                    mime.contains("presentation") || mime.contains("powerpoint") || mime.contains("opendocument") ||
                    ext in setOf("doc", "docx", "xls", "xlsx", "ppt", "pptx", "csv", "txt", "md", "rtf", "pages", "numbers", "key") -> "document"
                else -> "other"
            }
        }
    }
}

@RestController
@RequestMapping("/api/v1")
class HubFeatureController(private val service: HubFeatureService) {
    @GetMapping("/attachments")
    fun listAttachments(
        @RequestParam(required = false) accountId: String?,
        @RequestParam(defaultValue = "all") type: String,
        @RequestParam(required = false) q: String?,
        @RequestParam(defaultValue = "80") limit: Int,
        @RequestParam(defaultValue = "0") offset: Int,
        request: HttpServletRequest,
    ) = ApiResponse(data = service.listAttachments(owner(request).id, accountId, type, q, limit, offset))

    @GetMapping("/subscriptions")
    fun listSubscriptions(
        @RequestParam(required = false) accountId: String?,
        @RequestParam(required = false) q: String?,
        @RequestParam(defaultValue = "60") limit: Int,
        request: HttpServletRequest,
    ) = ApiResponse(data = service.listSubscriptions(owner(request).id, accountId, q, limit))

    @PostMapping("/subscriptions/unsubscribe")
    fun unsubscribeSubscription(
        @Valid @RequestBody input: SubscriptionUnsubscribeInput,
        request: HttpServletRequest,
    ) = ApiResponse(data = service.unsubscribe(owner(request).id, input))

    @PostMapping("/subscriptions/cleanup")
    fun cleanupSubscription(
        @Valid @RequestBody input: SubscriptionCleanupInput,
        request: HttpServletRequest,
    ) = ApiResponse(data = service.cleanup(owner(request).id, input))
}
