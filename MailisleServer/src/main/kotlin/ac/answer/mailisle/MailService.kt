package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import org.springframework.beans.factory.ObjectProvider
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.support.JdbcTransactionManager
import org.springframework.stereotype.Service
import org.springframework.transaction.support.TransactionTemplate
import java.io.ByteArrayOutputStream
import java.nio.charset.StandardCharsets
import java.util.Locale
import java.util.UUID
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

private val messageIdPattern = Regex("<[^\\s<>]+@[^\\s<>]+>")
private const val MAX_ATTACHMENT_ZIP_BYTES = 32 * 1024 * 1024L

data class MailboxFailure(val accountId: String, val accountName: String, val message: String)
data class InboxView(val messages: List<MessageSummary>, val failures: List<MailboxFailure>)

@Service
class MailService(private val accounts: AccountRepository, private val gateways: GatewayRegistry, private val ids: MessageIds,
    private val cache: MailCache, private val mailboxLocks: MailboxLocks = MailboxLocks(),
    private val mailboxReads: MailboxReads = MailboxReads(),
    private val conversations: ObjectProvider<ConversationService>? = null,
    private val prewarmer: ObjectProvider<MailBodyPrewarmer>? = null) {
    internal fun locator(id: String): MessageLocator = ids.decode(id)
    fun accountIdForMessage(ownerId: String, id: String): String {
        if (id.startsWith("pending:")) return cache.pendingDetail(ownerId, id).summary.accountId
        return ids.decode(id).accountId
    }
    fun inbox(ownerId: String, accountId: String?, folder: String, limit: Int, allowedAccountIds: Set<String>? = null): InboxView {
        if (accountId == null && folder != "INBOX") throw ApiException(400,"统一收件箱仅聚合 INBOX，其他文件夹请选择具体账户")
        fun read(id: String, name: String): InboxView = try {
            mailboxLocks.withAccount(id) {
                val current = accounts.get(ownerId,id)
                val page = gateways.forAccount(current).folderPage(current,folder,limit)
                val messages = page.messages
                // A manual inbox refresh can win the race with IDLE. Use the same first-insert
                // path or a later background sync would see a duplicate and never deliver the alert.
                cache.upsertSummaries(current,messages,notifyNewMail=folder.equals("INBOX",true),processRules=true)
                if (page.positionsOnly) cache.detach(ownerId,id,page.missingLocators)
                if (folder.equals("INBOX",true) && messages.isNotEmpty()) {
                    runCatching { prewarmer?.ifAvailable?.enqueue(ownerId,id) }
                }
                val visible = if (folder.equals("INBOX",true)) cache.settledInbox(ownerId,id,messages) else messages
                InboxView(cache.hydrateSnippets(ownerId,visible),emptyList())
            }
        } catch (e: ApiException) {
            InboxView(emptyList(),listOf(MailboxFailure(id,name,e.message)))
        }
        val results = if (accountId == null) {
            val targetAccounts = accounts.list(ownerId).filter { allowedAccountIds == null || it.id in allowedAccountIds }
            mailboxReads.read(targetAccounts) { read(it.id,it.name) }
        } else {
            listOf(read(accountId,accounts.name(ownerId,accountId)))
        }
        val messages = results.flatMap { it.messages }.sortedByDescending { it.receivedAt }.take(limit)
        return InboxView(messages,results.flatMap { it.failures })
    }
    /** Cache-first INBOX read: returns persisted summaries immediately and triggers background incremental sync. */
    fun cachedInbox(ownerId: String, accountId: String?, folder: String, limit: Int, allowedAccountIds: Set<String>? = null): InboxView {
        if (accountId == null && folder != "INBOX") throw ApiException(400,"统一收件箱仅聚合 INBOX，其他文件夹请选择具体账户")
        if (!folder.equals("INBOX", ignoreCase = true)) return inbox(ownerId,accountId,folder,limit,allowedAccountIds)
        val activeIds = if (accountId == null) {
            accounts.list(ownerId).map { it.id }.filter { allowedAccountIds == null || it in allowedAccountIds }.toSet()
        } else {
            setOf(accounts.get(ownerId,accountId).view.id)
        }
        if (activeIds.isEmpty()) return InboxView(emptyList(),emptyList())
        val cached = cache.cachedInbox(ownerId,activeIds,accountId,folder,limit)
        if (cached.isNotEmpty()) {
            runCatching { conversations?.ifAvailable?.startSync(ownerId) }
            return InboxView(cached,emptyList())
        }
        return inbox(ownerId,accountId,folder,limit,allowedAccountIds)
    }
    fun detail(ownerId: String, id: String): MessageDetail {
        if (id.startsWith("pending:")) return cache.pendingDetail(ownerId,id)
        val locator = ids.decode(id)
        val account = accounts.get(ownerId,locator.accountId)
        return fetchDetail(account,locator,id)
    }
    /** Cache-first body read: serves stored v2 detail immediately and writes through on IMAP miss. */
    fun cachedDetail(ownerId: String, id: String): MessageDetail {
        if (id.startsWith("pending:")) return cache.pendingDetail(ownerId,id)
        val locator = ids.decode(id)
        val account = accounts.get(ownerId,locator.accountId)
        cache.cachedDetailBySummaryId(ownerId,locator.accountId,id)?.let { return it }
        return fetchDetail(account,locator,id)
    }
    private inline fun <T> detachOnStaleGeneration(ownerId: String, locator: MessageLocator, block: () -> T): T = try {
        block()
    } catch (error: RemoteMessageMissing) {
        if (error.status == 409 && locator.remoteId == null) {
            runCatching { cache.detachFolderGeneration(ownerId,locator.accountId,locator.folder,locator.uidValidity) }
        }
        throw error
    }
    private fun fetchDetail(account: StoredAccount, locator: MessageLocator, id: String): MessageDetail {
        val key = cache.locations.find(account.ownerId,account.view.id,listOf(id))[id]
        val detail = detachOnStaleGeneration(account.ownerId,locator) { gateways.forAccount(account).detail(account,locator) }
        runCatching { cache.storeFetchedDetail(account,key,detail) }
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
    fun attachmentsZip(ownerId: String, id: String): AttachmentDownload {
        val detail = cachedDetail(ownerId, id)
        val nonInline = detail.attachments.filter { !it.inline }
        val targets = if (nonInline.isNotEmpty()) nonInline else detail.attachments.filter { !(it.inline && !it.contentId.isNullOrBlank()) }
        if (targets.isEmpty()) throw ApiException(404, "该邮件没有可打包下载的附件")
        val declaredTotal = targets.sumOf { it.size.toLong().coerceAtLeast(0L) }
        if (declaredTotal > MAX_ATTACHMENT_ZIP_BYTES) throw ApiException(413, "附件总大小超过打包下载限制（32 MB）")

        val usedNames = mutableSetOf<String>()
        val out = ByteArrayOutputStream()
        var actualTotal = 0L
        ZipOutputStream(out, StandardCharsets.UTF_8).use { zip ->
            for ((index, att) in targets.withIndex()) {
                val msgId = att.downloadMessageId?.takeIf { it.isNotBlank() } ?: id
                val downloaded = attachment(ownerId, msgId, att.part)
                actualTotal += downloaded.bytes.size
                if (actualTotal > MAX_ATTACHMENT_ZIP_BYTES) {
                    throw ApiException(413, "附件总大小超过打包下载限制（32 MB）")
                }
                val entryName = uniqueZipEntryName(downloaded.name.ifBlank { att.name }, index + 1, usedNames)
                zip.putNextEntry(ZipEntry(entryName))
                zip.write(downloaded.bytes)
                zip.closeEntry()
            }
        }
        val subjectSlug = detail.summary.subject
            .replace(Regex("[\\\\/:*?\"<>|\\r\\n\\t]+"), " ")
            .replace(Regex("\\s+"), "-")
            .trim('-', '.', ' ')
            .take(48)
            .ifBlank { "mail" }
        return AttachmentDownload("$subjectSlug-attachments.zip", out.toByteArray())
    }
    private fun uniqueZipEntryName(rawName: String, fallbackIndex: Int, usedLowerNames: MutableSet<String>): String {
        val cleaned = rawName
            .substringAfterLast('/')
            .substringAfterLast('\\')
            .replace(Regex("[\\u0000-\\u001f\\\\/:*?\"<>|]+"), "_")
            .trim('.', ' ')
            .take(120)
            .ifBlank { "attachment-$fallbackIndex" }
        val dot = cleaned.lastIndexOf('.')
        val stem = if (dot > 0) cleaned.substring(0, dot) else cleaned
        val ext = if (dot > 0) cleaned.substring(dot) else ""
        var candidate = cleaned
        var suffix = 2
        while (!usedLowerNames.add(candidate.lowercase(Locale.ROOT))) {
            candidate = "$stem ($suffix)$ext"
            suffix++
        }
        return candidate
    }
    fun seen(ownerId: String, id: String, value: Boolean) {
        val locator = ids.decode(id)
        mailboxLocks.withAccount(locator.accountId) {
            val account = accounts.get(ownerId,locator.accountId)
            detachOnStaleGeneration(ownerId,locator) { gateways.forAccount(account).setSeen(account,locator,value) }
            cache.updateFlagsBySummaryId(ownerId,locator.accountId,id,unread=!value)
        }
    }
    fun starred(ownerId: String, id: String, value: Boolean) {
        if (id.startsWith("local:")) throw ApiException(409,"正在等待已发送邮件归档，请同步后操作")
        val locator=ids.decode(id)
        val account=accounts.get(ownerId,locator.accountId)
        mailboxLocks.withAccount(account.view.id) {
            detachOnStaleGeneration(ownerId,locator) { gateways.forAccount(account).setStarred(account,locator,value) }
            cache.updateFlagsBySummaryId(ownerId,locator.accountId,id,starred=value)
        }
    }
    fun trash(ownerId: String, id: String, recordUndo: Boolean = true) = relocate(ownerId,id,BatchMailAction.TRASH,recordUndo=recordUndo)
    fun archive(ownerId: String, id: String, recordUndo: Boolean = true) = relocate(ownerId,id,BatchMailAction.ARCHIVE,recordUndo=recordUndo)
    fun markSpam(ownerId: String, id: String, recordUndo: Boolean = true) = relocate(ownerId,id,BatchMailAction.SPAM,recordUndo=recordUndo)
    fun move(ownerId: String, id: String, targetFolder: String, recordUndo: Boolean = true) = relocate(ownerId,id,BatchMailAction.MOVE,targetFolder,recordUndo)

    private fun relocate(ownerId: String, id: String, action: BatchMailAction, target: String? = null, recordUndo: Boolean = true): MoveReceipt {
        if (id.startsWith("local:")) throw ApiException(409,"正在等待已发送邮件归档，请同步后操作")
        val locator = ids.decode(id)
        return mailboxLocks.withAccount(locator.accountId) {
            val account = accounts.get(ownerId,locator.accountId)
            val moved = detachOnStaleGeneration(ownerId,locator) { gateways.forAccount(account).relocate(account,locator,action,target) }
            cache.relocated(account,id,moved,ids.encode(locator),if (recordUndo) UUID.randomUUID().toString() else null)
        }
    }
    fun search(
        ownerId: String,
        query: String,
        accountId: String? = null,
        hasAttachment: Boolean = false,
        unreadOnly: Boolean = false,
        limit: Int = 50,
        allowedAccountIds: Set<String>? = null,
    ): List<MessageSummary> {
        if (!accountId.isNullOrBlank()) {
            accounts.get(ownerId, accountId)
            return cache.search(ownerId, query, accountId, hasAttachment, unreadOnly, limit)
        }
        if (allowedAccountIds == null) {
            return cache.search(ownerId, query, null, hasAttachment, unreadOnly, limit)
        }
        if (allowedAccountIds.isEmpty()) return emptyList()
        return allowedAccountIds
            .flatMap { id -> cache.search(ownerId, query, id, hasAttachment, unreadOnly, limit) }
            .sortedByDescending { it.receivedAt }
            .take(limit)
    }
    fun permanentlyDelete(ownerId: String, id: String) {
        val locator = ids.decode(id)
        mailboxLocks.withAccount(locator.accountId) {
            val account = accounts.get(ownerId,locator.accountId)
            detachOnStaleGeneration(ownerId,locator) { gateways.forAccount(account).permanentlyDelete(account,locator) }
            cache.purge(ownerId,locator.accountId,id,ids.encode(locator))
        }
    }
    private fun preview(account: StoredAccount, snapshot: TrashSnapshot): TrashPreview {
        val fingerprint = sha256(listOf(account.ownerId, account.view.id, account.view.updatedAt.toString(),
            snapshot.protectedCount.toString(),snapshot.messages.map(ids::encode).sorted().joinToString(",")).joinToString("|"))
        return TrashPreview(snapshot.messages.size,snapshot.protectedCount,fingerprint)
    }

    fun trashPreview(owner: String, accountId: String) = mailboxLocks.withAccount(accountId) {
        val account = accounts.get(owner,accountId)
        preview(account,gateways.forAccount(account).trashSnapshot(account))
    }

    fun emptyTrash(owner: String, accountId: String, input: EmptyTrashInput) = mailboxLocks.withAccount(accountId) {
        val account = accounts.get(owner,accountId)
        val gateway = gateways.forAccount(account)
        val snapshot = gateway.trashSnapshot(account)
        if (preview(account,snapshot).confirmation != input.confirmation)
            throw ApiException(409,"垃圾箱内容已变化，请重新确认")
        var count = 0
        for (batch in snapshot.messages.chunked(50)) {
            val done = try { gateway.deleteTrash(account,batch,false) }
                catch (error: ApiException) { if (count == 0) throw error else break }
            cache.purgeConfirmed(owner,accountId,done.map(ids::encode))
            count += done.size
            if (done.size != batch.size) break
        }
        EmptyTrashResult(count,snapshot.messages.size-count,snapshot.protectedCount)
    }

    private fun permanentBatch(owner: String, entries: List<Pair<String,MessageLocator>>): BatchMailResult {
        val groups = entries.groupBy { it.second.accountId }
        // No writes if any selected mailbox fails ownership or trash membership checks.
        val verified = groups.mapValues { (id,group) ->
            mailboxLocks.withAccount(id) {
                val account = accounts.get(owner,id)
                gateways.forAccount(account).deleteTrash(account,group.map { it.second },true)
                account.view.updatedAt
            }
        }
        val success = mutableSetOf<String>()
        val failed = mutableListOf<BatchMailFailure>()
        for ((id,group) in groups) {
            try {
                mailboxLocks.withAccount(id) {
                    val account = accounts.get(owner,id)
                    if (account.view.updatedAt != verified[id]) throw ApiException(409,"账户已变化，请重新确认")
                    val done = gateways.forAccount(account).deleteTrash(account,group.map { it.second },false)
                    cache.purgeConfirmed(owner,id,done.map(ids::encode) + group.filter { it.second in done }.map { it.first })
                    for ((key,locator) in group) {
                        if (locator in done) success.add(key)
                        else failed.add(BatchMailFailure(key,"删除未确认，请刷新核对"))
                    }
                }
            } catch (e: ApiException) { group.forEach { failed.add(BatchMailFailure(it.first,e.message)) } }
        }
        return BatchMailResult(entries.map { it.first }.filter { it in success },failed)
    }

    fun batch(ownerId: String, input: BatchMailInput): BatchMailResult {
        val action = input.action ?: throw ApiException(400,"缺少批量操作类型")
        val targetFolder = input.folder?.trim().orEmpty()
        if (action == BatchMailAction.MOVE && targetFolder.isEmpty()) {
            throw ApiException(400,"移动操作需要指定目标文件夹")
        }
        val requested = input.ids.map { it.trim() }.filter { it.isNotEmpty() }.distinct()
        if (requested.size !in 1..50) throw ApiException(400,"每次请选择 1 到 50 封邮件")
        val failed = mutableMapOf<String,String>()
        val decoded = requested.mapNotNull { id ->
            try { id to ids.decode(id) } catch (e: ApiException) { failed[id] = e.message; null }
        }
        val seenLocators = mutableSetOf<MessageLocator>()
        val unique = decoded.filter { (id,locator) ->
            val first = seenLocators.add(locator)
            if (!first) failed[id] = "重复的邮件位置"
            first
        }
        if (action == BatchMailAction.PERMANENT_DELETE) {
            if (failed.isNotEmpty() || input.ids.size != unique.size)
                throw ApiException(409,"选中邮件包含重复或无效位置，未执行删除")
            return permanentBatch(ownerId,unique)
        }
        val token = UUID.randomUUID().toString()
        var count = 0
        for ((accountId,entries) in unique.groupBy { it.second.accountId }) {
            try {
                mailboxLocks.withAccount(accountId) {
                    val account = accounts.get(ownerId,accountId)
                    val gateway = gateways.forAccount(account)
                    val groups = entries.groupBy { (_,locator) ->
                        if (account.view.protocol == MailProtocol.JMAP) "JMAP" to 1L else locator.folder to locator.uidValidity
                    }
                    for (group in groups.values) {
                        val byLocator = group.associate { it.second to it.first }
                        val results = try { gateway.batch(account,byLocator.keys.toList(),action,targetFolder) }
                        catch (e: ApiException) { group.forEach { failed[it.first] = e.message }; continue }
                        for ((locator,id) in byLocator) {
                            val outcome = results[locator]
                            if (outcome == null || outcome.error != null) {
                                failed[id] = outcome?.error ?: "邮件状态未知，请刷新核对"
                                continue
                            }
                            try {
                                if (outcome.move != null) {
                                    val receipt = cache.relocated(account,id,outcome.move,ids.encode(locator),token)
                                    if (receipt.undoToken != null) count++
                                } else cache.updateFlagsBySummaryId(ownerId,accountId,id,unread=action == BatchMailAction.MARK_UNREAD)
                            } catch (_: Exception) { failed[id] = "远端已操作，本地更新未确认，请同步核对" }
                        }
                    }
                }
            } catch (e: ApiException) { entries.forEach { failed[it.first] = e.message } }
        }
        if (count > 0) count = cache.undo.finish(ownerId,token)
        return BatchMailResult(requested.filterNot(failed::containsKey),
            requested.mapNotNull { id -> failed[id]?.let { BatchMailFailure(id,it) } },token.takeIf { count > 0 },count)
    }

    fun undo(owner: String, token: String): BatchMailResult {
        val entries = cache.undo.claim(owner,token)
        val succeeded = mutableListOf<String>()
        val failed = mutableListOf<BatchMailFailure>()
        for (entry in entries) {
            try {
                mailboxLocks.withAccount(entry.account) {
                    val account = accounts.get(owner,entry.account)
                    val current = cache.get(owner,entry.key,false,false).summary
                    val locator = ids.decode(entry.locator)
                    if (account.view.updatedAt != entry.version || current.id != entry.locator ||
                        locator.accountId != entry.account || current.locations() != entry.expected)
                        throw ApiException(409,"邮件位置已变化，无法撤销")
                    val restored = gateways.forAccount(account).restore(account,locator,entry.expected,entry.previous)
                    cache.relocated(account,entry.locator,restored)
                    succeeded += entry.locator
                }
            } catch (e: Exception) {
                failed += BatchMailFailure(entry.locator,(e as? ApiException)?.message ?: "撤销结果未知，请刷新核对")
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
