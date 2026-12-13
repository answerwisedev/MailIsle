package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import org.springframework.beans.factory.ObjectProvider
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.support.JdbcTransactionManager
import org.springframework.stereotype.Service
import org.springframework.transaction.support.TransactionTemplate
import java.util.UUID

private val messageIdPattern = Regex("<[^\\s<>]+@[^\\s<>]+>")

data class MailboxFailure(val accountId: String, val accountName: String, val message: String)
data class InboxView(val messages: List<MessageSummary>, val failures: List<MailboxFailure>)

@Service
class MailService(private val accounts: AccountRepository, private val gateways: GatewayRegistry, private val ids: MessageIds,
    private val cache: MailCache, private val mailboxLocks: MailboxLocks = MailboxLocks(),
    private val mailboxReads: MailboxReads = MailboxReads(),
    private val conversations: ObjectProvider<ConversationService>? = null) {
    internal fun locator(id: String): MessageLocator = ids.decode(id)
    fun inbox(ownerId: String, accountId: String?, folder: String, limit: Int): InboxView {
        if (accountId == null && folder != "INBOX") throw ApiException(400,"统一收件箱仅聚合 INBOX，其他文件夹请选择具体账户")
        fun read(id: String, name: String): InboxView = try {
            mailboxLocks.withAccount(id) {
                val current = accounts.get(ownerId,id)
                val messages = gateways.forAccount(current).messages(current,folder,limit)
                cache.upsertSummaries(current,messages)
                InboxView(cache.hydrateSnippets(ownerId,messages),emptyList())
            }
        } catch (e: ApiException) {
            InboxView(emptyList(),listOf(MailboxFailure(id,name,e.message)))
        }
        val results = if (accountId == null) {
            mailboxReads.read(accounts.list(ownerId)) { read(it.id,it.name) }
        } else {
            listOf(read(accountId,accounts.name(ownerId,accountId)))
        }
        val messages = results.flatMap { it.messages }.sortedByDescending { it.receivedAt }.take(limit)
        return InboxView(messages,results.flatMap { it.failures })
    }
    /** Cache-first INBOX read: returns persisted summaries immediately and triggers background incremental sync. */
    fun cachedInbox(ownerId: String, accountId: String?, folder: String, limit: Int): InboxView {
        if (accountId == null && folder != "INBOX") throw ApiException(400,"统一收件箱仅聚合 INBOX，其他文件夹请选择具体账户")
        if (!folder.equals("INBOX", ignoreCase = true)) return inbox(ownerId,accountId,folder,limit)
        val activeIds = if (accountId == null) {
            accounts.list(ownerId).map { it.id }.toSet()
        } else {
            setOf(accounts.get(ownerId,accountId).view.id)
        }
        if (activeIds.isEmpty()) return InboxView(emptyList(),emptyList())
        val cached = cache.cachedInbox(ownerId,activeIds,accountId,folder,limit)
        if (cached.isNotEmpty()) {
            runCatching { conversations?.ifAvailable?.startSync(ownerId) }
            return InboxView(cached,emptyList())
        }
        return inbox(ownerId,accountId,folder,limit)
    }
    fun detail(ownerId: String, id: String): MessageDetail {
        val locator = ids.decode(id)
        val account = accounts.get(ownerId,locator.accountId)
        val detail = gateways.forAccount(account).detail(account,locator)
        runCatching { cache.upsert(account,detail.summary,detail) }
        return detail
    }
    /** Cache-first body read: serves stored v2 detail immediately and writes through on IMAP miss. */
    fun cachedDetail(ownerId: String, id: String): MessageDetail {
        val locator = ids.decode(id)
        val account = accounts.get(ownerId,locator.accountId)
        cache.cachedDetailBySummaryId(ownerId,locator.accountId,id)?.let { return it }
        val detail = gateways.forAccount(account).detail(account,locator)
        runCatching { cache.upsert(account,detail.summary,detail) }
        return detail
    }
    fun rawMessage(ownerId: String, id: String): AttachmentDownload {
        if (id.startsWith("local:")) throw ApiException(409,"正在等待已发送邮件归档，请同步后导出原始邮件")
        val locator = ids.decode(id)
        val account = accounts.get(ownerId,locator.accountId)
        return gateways.forAccount(account).rawMessage(account,locator)
    }
    fun attachment(ownerId: String, id: String, part: String): AttachmentDownload {
        if (id.startsWith("local:")) return cache.sentAttachment(ownerId,id.removePrefix("local:"),part)
        val locator = ids.decode(id)
        val account = accounts.get(ownerId,locator.accountId)
        return gateways.forAccount(account).attachment(account,locator,part)
    }
    fun seen(ownerId: String, id: String, value: Boolean) {
        val locator = ids.decode(id)
        mailboxLocks.withAccount(locator.accountId) {
            val account = accounts.get(ownerId,locator.accountId)
            gateways.forAccount(account).setSeen(account,locator,value)
            cache.updateFlagsBySummaryId(ownerId,locator.accountId,id,unread=!value)
        }
    }
    fun starred(ownerId: String, id: String, value: Boolean) {
        if (id.startsWith("local:")) throw ApiException(409,"正在等待已发送邮件归档，请同步后操作")
        val locator=ids.decode(id)
        val account=accounts.get(ownerId,locator.accountId)
        mailboxLocks.withAccount(account.view.id) {
            gateways.forAccount(account).setStarred(account,locator,value)
            cache.updateFlagsBySummaryId(ownerId,locator.accountId,id,starred=value)
        }
    }
    fun trash(ownerId: String, id: String, evictCache: Boolean = true) {
        if (id.startsWith("local:")) throw ApiException(409,"正在等待已发送邮件归档，请同步后操作")
        val locator=ids.decode(id)
        val account=accounts.get(ownerId,locator.accountId)
        mailboxLocks.withAccount(account.view.id) {
            gateways.forAccount(account).trash(account,locator)
            if (evictCache) cache.removeMissing(ownerId,locator.accountId,setOf(id,ids.encode(locator)),exhaustive=true)
        }
    }
    fun archive(ownerId: String, id: String, evictCache: Boolean = true) {
        if (id.startsWith("local:")) throw ApiException(409,"正在等待已发送邮件归档，请同步后操作")
        val locator=ids.decode(id)
        val account=accounts.get(ownerId,locator.accountId)
        mailboxLocks.withAccount(account.view.id) {
            gateways.forAccount(account).archive(account,locator)
            if (evictCache) cache.removeMissing(ownerId,locator.accountId,setOf(id,ids.encode(locator)),exhaustive=true)
        }
    }
    fun markSpam(ownerId: String, id: String, evictCache: Boolean = true) {
        if (id.startsWith("local:")) throw ApiException(409,"正在等待已发送邮件归档，请同步后操作")
        val locator=ids.decode(id)
        val account=accounts.get(ownerId,locator.accountId)
        mailboxLocks.withAccount(account.view.id) {
            gateways.forAccount(account).markSpam(account,locator)
            if (evictCache) cache.removeMissing(ownerId,locator.accountId,setOf(id,ids.encode(locator)),exhaustive=true)
        }
    }
    fun move(ownerId: String, id: String, targetFolder: String, evictCache: Boolean = true) {
        if (id.startsWith("local:")) throw ApiException(409,"正在等待已发送邮件归档，请同步后操作")
        val locator=ids.decode(id)
        val account=accounts.get(ownerId,locator.accountId)
        mailboxLocks.withAccount(account.view.id) {
            gateways.forAccount(account).move(account,locator,targetFolder)
            if (evictCache) cache.removeMissing(ownerId,locator.accountId,setOf(id,ids.encode(locator)),exhaustive=true)
        }
    }
    fun search(
        ownerId: String,
        query: String,
        accountId: String? = null,
        hasAttachment: Boolean = false,
        unreadOnly: Boolean = false,
        limit: Int = 50,
    ): List<MessageSummary> {
        if (!accountId.isNullOrBlank()) accounts.get(ownerId, accountId)
        return cache.search(ownerId, query, accountId, hasAttachment, unreadOnly, limit)
    }
    fun permanentlyDelete(ownerId: String, id: String) {
        val locator = ids.decode(id)
        mailboxLocks.withAccount(locator.accountId) {
            val account = accounts.get(ownerId,locator.accountId)
            gateways.forAccount(account).permanentlyDelete(account,locator)
            cache.removeMissing(ownerId,locator.accountId,setOf(id,ids.encode(locator)),exhaustive=true)
        }
    }
    fun batch(ownerId: String, input: BatchMailInput): BatchMailResult {
        val action = input.action ?: throw ApiException(400,"缺少批量操作类型")
        val targetFolder = input.folder?.trim().orEmpty()
        if (action == BatchMailAction.MOVE && targetFolder.isEmpty()) {
            throw ApiException(400,"移动操作需要指定目标文件夹")
        }
        val succeeded = mutableListOf<String>()
        val failed = mutableListOf<BatchMailFailure>()
        for (id in input.ids.map { it.trim() }.filter { it.isNotEmpty() }.distinct()) {
            try {
                when (action) {
                    BatchMailAction.MARK_READ -> seen(ownerId,id,true)
                    BatchMailAction.MARK_UNREAD -> seen(ownerId,id,false)
                    BatchMailAction.ARCHIVE -> archive(ownerId,id)
                    BatchMailAction.SPAM -> markSpam(ownerId,id)
                    BatchMailAction.TRASH -> trash(ownerId,id)
                    BatchMailAction.MOVE -> move(ownerId,id,targetFolder)
                }
                succeeded += id
            } catch (e: ApiException) {
                failed += BatchMailFailure(id,e.message)
            }
        }
        return BatchMailResult(succeeded,failed)
    }
}

@Service
class SendService(private val accounts: AccountRepository, private val gateways: GatewayRegistry,
    private val jdbc: JdbcTemplate, private val mapper: ObjectMapper, private val cache: MailCache,
    private val mailboxLocks: MailboxLocks = MailboxLocks()) {

    private val log = org.slf4j.LoggerFactory.getLogger(javaClass)
    private val transaction = TransactionTemplate(JdbcTransactionManager(requireNotNull(jdbc.dataSource)))

    fun send(ownerId: String, input: SendInput, attachments: List<OutboundAttachment> = emptyList()): SendResult =
        mailboxLocks.withAccount(input.accountId) { sendLocked(ownerId,input,attachments) }
    private fun sendLocked(ownerId: String, input: SendInput, attachments: List<OutboundAttachment>): SendResult {
        try { UUID.fromString(input.requestId) } catch (_: Exception) { throw ApiException(400,"requestId 必须为 UUID") }
        val account = accounts.get(ownerId,input.accountId)
        if (account.view.identities.none { it.email.equals(input.from,true) }) throw ApiException(400,"请选择该账户配置的发信身份")
        val recipients = input.to + input.cc + input.bcc
        if (recipients.isEmpty() || recipients.size > 50) throw ApiException(400,"请填写 1–50 个收件人")
        recipients.forEach(::validAddress)
        if (input.subject.contains('\r') || input.subject.contains('\n')) throw ApiException(400,"邮件主题不能包含换行")
        if (input.inReplyTo != null && (input.inReplyTo.length > 998 || !messageIdPattern.matches(input.inReplyTo)))
            throw ApiException(400,"回复邮件标识无效")
        if (input.references.size > 30 || input.references.any { it.length > 998 || !messageIdPattern.matches(it) })
            throw ApiException(400,"邮件引用标识无效")
        if (attachments.size > MAX_SEND_ATTACHMENTS || attachments.sumOf { it.bytes.size.toLong() } > MAX_SEND_ATTACHMENT_BYTES)
            throw ApiException(413,"每封邮件最多 8 个附件，合计不超过 10 MB")
        if (attachments.any { !validAttachmentName(it.name) })
            throw ApiException(400,"附件文件名无效")
        val normalizedInput = if (input.bodyHtml.isNullOrBlank()) input.copy(bodyHtml = null)
        else input.copy(bodyHtml = mailHtml(input.bodyHtml))
        val json = mapper.writeValueAsString(normalizedInput)
        // Keep the existing hash for text-only requests recorded by older servers.
        val manifest = if (attachments.isEmpty()) "" else mapper.writeValueAsString(attachments.map { listOf(it.name,sha256(it.bytes)) })
        val requestHash = sha256(json+manifest)
        reserve(ownerId,normalizedInput,requestHash)?.let { return it }
        val result = try {
            gateways.forAccount(account).send(account,normalizedInput,attachments)
        } catch (error: Exception) {
            // A connect/auth failure is definitively pre-submission. Any other failure is ambiguous.
            val status = if (error is ApiException && error.status in listOf(400,422)) "FAILED" else "UNKNOWN"
            jdbc.update("UPDATE send_attempt SET delivery_status=?,updated_at=? WHERE id=? AND owner_id=?",status,System.currentTimeMillis(),normalizedInput.requestId,ownerId)
            return status(ownerId,normalizedInput.requestId)
        }
        // Provider acceptance is definitive even if storing a local copy fails.
        try { cache.outgoing(account,normalizedInput,result,attachments) }
        catch (error: Exception) { log.warn("Unable to cache an accepted message: {}",error.javaClass.simpleName) }
        jdbc.update("UPDATE send_attempt SET delivery_status='SENT',message_id=?,sent_copy_saved=?,updated_at=? WHERE id=? AND owner_id=?",
            result.messageId,result.sentCopySaved,System.currentTimeMillis(),normalizedInput.requestId,ownerId)
        normalizedInput.draftId?.let {
            try { transaction.executeWithoutResult { _ -> clearDraft(jdbc,ownerId,it,normalizedInput.requestId) } }
            catch (error: Exception) { log.warn("Unable to clear a sent draft: {}",error.javaClass.simpleName) }
        }
        return status(ownerId,normalizedInput.requestId)
    }
    private fun reserve(owner: String, input: SendInput, hash: String): SendResult? {
        fun existing(): SendResult? {
            val row = jdbc.queryForList("SELECT * FROM send_attempt WHERE id=? AND owner_id=?",input.requestId,owner).firstOrNull()
                ?: return null
            if (row["request_hash"] != hash) throw ApiException(409,"同一请求标识不能用于不同邮件")
            return view(row)
        }
        return try {
            transaction.execute {
                input.draftId?.let {
                    requireDraftUuid(it)
                    val row = jdbc.queryForList("SELECT account_id,revision,deleted FROM mail_draft WHERE owner_id=? AND id=? FOR UPDATE",
                        owner,it).firstOrNull()
                    existing()?.let { attempt -> return@execute attempt }
                    if (row == null || row["deleted"] == true || row["revision"] != input.requestId || row["account_id"] != input.accountId)
                        throw ApiException(409,"这版草稿已变化，请核对最新内容后发送")
                }
                val now = System.currentTimeMillis()
                jdbc.update("INSERT INTO send_attempt(id,owner_id,account_id,request_hash,delivery_status,sent_copy_saved,created_at,updated_at) VALUES(?,?,?,?,'SENDING',FALSE,?,?)",
                    input.requestId,owner,input.accountId,hash,now,now)
                null
            }
        } catch (_: org.springframework.dao.DuplicateKeyException) {
            existing() ?: throw ApiException(409,"请求标识已使用")
        }
    }
    fun status(ownerId: String, id: String): SendResult = jdbc.queryForList("SELECT * FROM send_attempt WHERE id=? AND owner_id=?",id,ownerId)
        .firstOrNull()?.let(::view) ?: throw ApiException(404,"发信记录不存在")
    private fun view(row: Map<String,Any?>) = SendResult(row["id"] as String,row["delivery_status"] as String,row["message_id"] as String?,row["sent_copy_saved"] as Boolean)
}

internal fun validAttachmentName(name: String): Boolean =
    name.isNotBlank() && name.length <= 200 && name !in setOf(".","..") &&
        name.none { it.isISOControl() || it in "/\\:" }
