package ac.answer.mailisle

import com.fasterxml.jackson.databind.JsonNode
import com.fasterxml.jackson.databind.ObjectMapper
import org.jsoup.Jsoup
import org.springframework.stereotype.Component
import java.net.URI
import java.net.URLEncoder
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.time.Duration
import java.time.Instant
import java.util.Base64

private const val JMAP_CORE = "urn:ietf:params:jmap:core"
private const val JMAP_MAIL = "urn:ietf:params:jmap:mail"
private const val JMAP_SEND = "urn:ietf:params:jmap:submission"
private const val JMAP_HEADER_BATCH_LIMIT = 25L
private val jmapHeaders = listOf("id","mailboxIds","keywords","size","subject","from","to","cc","bcc","replyTo",
    "receivedAt","sentAt","messageId","inReplyTo","header:X-MailIsle-Request-ID:asText")

/** RFC 8620/8621. Transport credentials and discovered URLs never reach the client. */
@Component
class JmapGateway(private val mapper: ObjectMapper, private val vault: SecretVault, private val policy: EndpointPolicy,
    private val properties: MailProperties, private val ids: MessageIds) : MailGateway {
    override val protocol = MailProtocol.JMAP
    private val http = HttpClient.newBuilder().connectTimeout(Duration.ofMillis(properties.connectionTimeoutMs.toLong()))
        .followRedirects(HttpClient.Redirect.NEVER).build()

    private inner class Session(val account: StoredAccount) {
        private val origin = policy.jmapUrl(account.view.jmapUrl ?: throw ApiException(400,"请填写 JMAP 会话地址"))
        private val credential = vault.decrypt(account.encryptedSecret)
        private val authorization = if (account.view.authType == MailAuthType.OAUTH2) "Bearer $credential"
            else "Basic " + Base64.getEncoder().encodeToString("${account.view.username}:$credential".toByteArray(Charsets.UTF_8))
        private val document = json(exchange(origin, null, 1024 * 1024))
        private val core = document.path("capabilities").path(JMAP_CORE)
        private val maxBatchCalls = core.path("maxCallsInRequest").asLong(1).coerceIn(1,2).toInt()
        private val maxRequestBytes = core.path("maxSizeRequest").asLong(Long.MAX_VALUE)
        private val boxArguments = mapOf("properties" to listOf("id","name","role","myRights"))
        val headerBatchSize = core.path("maxObjectsInGet")
            .asLong(JMAP_HEADER_BATCH_LIMIT).coerceIn(1,JMAP_HEADER_BATCH_LIMIT).toInt()
        val accountId: String
        private val api = document.path("apiUrl").asText("")
        var responses: List<JsonNode> = emptyList()
            private set
        init {
            if (!document.path("capabilities").has(JMAP_MAIL) || !document.path("capabilities").has(JMAP_SEND))
                throw ApiException(422,"此 JMAP 服务未开放完整的邮件读取与发送权限")
            accountId = document.path("primaryAccounts").path(JMAP_MAIL).asText("")
            val selected = document.path("accounts").path(accountId)
            if (accountId.isBlank() || !selected.path("accountCapabilities").has(JMAP_MAIL) ||
                !selected.path("accountCapabilities").has(JMAP_SEND) || selected.path("isReadOnly").asBoolean())
                throw ApiException(422,"未找到可收发邮件的 JMAP 主账户")
        }
        private fun destination(value: String): URI {
            val target = runCatching { origin.resolve(value) }.getOrElse { throw ApiException(502,"JMAP 服务返回的地址无效") }
            fun port(uri: URI) = if (uri.port != -1) uri.port else if (uri.scheme == "https") 443 else 80
            if (!target.scheme.equals(origin.scheme,true) || !target.host.equals(origin.host,true) || port(target) != port(origin) ||
                target.userInfo != null || target.fragment != null)
                throw ApiException(422,"JMAP 服务返回了不同来源的地址，已停止以保护邮箱凭据")
            // Re-check the allowlist and DNS before every connection, including attachment downloads.
            policy.jmapUrl(URI(target.scheme,null,target.host,target.port,target.path,null,null).toString())
            return target
        }
        // Callers check the configured origin or resolve a validated destination for this request.
        private fun exchange(checkedUrl: URI, body: ByteArray?, maximum: Int, contentType: String = "application/json"): ByteArray {
            try {
                val request = HttpRequest.newBuilder(checkedUrl).timeout(Duration.ofSeconds(30))
                    .header("Authorization",authorization).header("Accept","application/json")
                if (body == null) request.GET() else request.header("Content-Type",contentType).POST(HttpRequest.BodyPublishers.ofByteArray(body))
                val response = http.send(request.build(),HttpResponse.BodyHandlers.ofInputStream())
                return response.body().use { stream ->
                    if (response.statusCode() in listOf(401,403)) throw ApiException(422,"JMAP 授权失败，请检查令牌权限或应用密码")
                    if (response.statusCode() !in 200..299) throw ApiException(502,"JMAP 服务未完成请求，请检查服务状态")
                    if (response.headers().firstValueAsLong("Content-Length").orElse(-1) > maximum)
                        throw ApiException(413,"JMAP 响应超过大小限制")
                    val bytes = stream.readNBytes(maximum+1)
                    if (bytes.size > maximum) throw ApiException(413,"JMAP 响应超过大小限制")
                    bytes
                }
            } catch (e: ApiException) { throw e }
            catch (_: Exception) { throw ApiException(502,"无法完成 JMAP 请求，请检查地址、TLS 和网络") }
        }
        private fun methodCall(method: String, arguments: Map<String,Any?>, callId: String): List<Any> =
            listOf(method,arguments + ("accountId" to accountId),callId)

        private fun encodeCalls(calls: List<List<Any>>): ByteArray =
            mapper.writeValueAsBytes(mapOf("using" to listOf(JMAP_CORE,JMAP_MAIL,JMAP_SEND),"methodCalls" to calls))

        private fun exchangeCalls(body: ByteArray): List<JsonNode> =
            json(exchange(destination(api),body,32*1024*1024)).path("methodResponses").toList()
        private fun callResult(method: String, responses: List<JsonNode>): JsonNode {
            val match = responses.firstOrNull { it.path(0).asText("") == method }
            if (match == null) {
                val error = responses.firstOrNull { it.path(0).asText("") == "error" }?.path(1)?.path("type")?.asText("")
                if (error == "anchorNotFound") throw ApiException(409,"邮箱历史已变化，请重新搜索")
                if (error == "stateMismatch") throw ApiException(409,"邮箱内容已变化，请刷新后再操作")
                throw ApiException(if (error in listOf("invalidArguments","forbidden","accountReadOnly","unknownMethod")) 422 else 502,
                    "JMAP 服务未完成此操作，请检查账户权限与服务器能力")
            }
            return match.path(1)
        }
        fun call(method: String, arguments: Map<String,Any?> = emptyMap()): JsonNode {
            responses = exchangeCalls(encodeCalls(listOf(methodCall(method,arguments,"c")))).filter { it.path(2).asText("") == "c" }
            return callResult(method,responses)
        }
        private fun batchReadReplies(calls: List<Pair<String,Map<String,Any?>>>): List<List<JsonNode>> {
            val requests = calls.mapIndexed { index, (method,arguments) -> methodCall(method,arguments,index.toString()) }
            val body = encodeCalls(requests)
            if (body.size <= maxRequestBytes) {
                try {
                    val replies = exchangeCalls(body).groupBy { it.path(2).asText("") }
                    return calls.indices.map { replies[it.toString()].orEmpty() }
                } catch (error: ApiException) {
                    if (error.status != 413) throw error
                    // Each read may fit the response limit when sent on its own.
                }
            }
            return requests.mapIndexed { index, request ->
                exchangeCalls(encodeCalls(listOf(request))).filter { it.path(2).asText("") == index.toString() }
            }
        }
        private fun readBatch(method: String, arguments: List<Map<String,Any?>>): Sequence<JsonNode> =
            arguments.asSequence().chunked(maxBatchCalls).flatMap { batch ->
                if (batch.size == 1) listOf(call(method,batch.single()))
                else batchReadReplies(batch.map { method to it }).map { callResult(method,it) }
            }
        fun queryEmails(arguments: List<Map<String,Any?>>): List<JsonNode> = readBatch("Email/query",arguments).toList()
        fun getEmails(arguments: List<Map<String,Any?>>): Sequence<JsonNode> = readBatch("Email/get",arguments)
        fun boxes(): List<JsonNode> = call("Mailbox/get",boxArguments).path("list").toList()
        fun role(boxes: List<JsonNode>, role: String): JsonNode = boxes.singleOrNull { it.path("role").asText("") == role }
            ?: throw ApiException(422,"JMAP 服务未提供唯一的 $role 文件夹")
        private fun emailArguments(id: String, fields: List<String>, fetchBodyValues: Boolean) =
            mapOf("ids" to listOf(id),"properties" to fields,
                "bodyProperties" to listOf("partId","blobId","size","name","type","disposition","cid","subParts"),
                "fetchTextBodyValues" to fetchBodyValues,"fetchHTMLBodyValues" to fetchBodyValues,
                "maxBodyValueBytes" to 400_000)
        private fun firstEmail(result: JsonNode): JsonNode = result.path("list").firstOrNull()
                ?: throw ApiException(404,"邮件已被移动或删除，请刷新列表")
        fun email(id: String, fields: List<String>): JsonNode = firstEmail(call("Email/get",emailArguments(id,fields,false)))
        fun emailWithBoxes(id: String, fields: List<String>): Pair<JsonNode,() -> List<JsonNode>> {
            val arguments = emailArguments(id,fields,true)
            if (maxBatchCalls == 1) return firstEmail(call("Email/get",arguments)) to ::boxes
            val (emails,mailboxes) = batchReadReplies(listOf("Email/get" to arguments,"Mailbox/get" to boxArguments))
            val email = firstEmail(callResult("Email/get",emails))
            return email to { callResult("Mailbox/get",mailboxes).path("list").toList() }
        }
        fun update(id: String, patch: Map<String,Any?>) {
            val result = call("Email/set",mapOf("update" to mapOf(id to patch)))
            if (!result.path("updated").has(id)) throw ApiException(422,"JMAP 服务未接受邮件修改，请刷新后检查权限")
        }
        fun markRead(locators: List<MessageLocator>, report: (SeenBatch) -> Unit) {
            val trash = boxes().filter { it.path("role").asText() == "trash" }.map { it.path("id").asText() }
            val getLimit = core.path("maxObjectsInGet").asLong(100).coerceIn(1,100)
            val batchSize = core.path("maxObjectsInSet").asLong(getLimit).coerceIn(1,getLimit).toInt()
            for (batch in locators.chunked(batchSize)) {
                val byId = batch.associateBy { remote(it) }
                val current = call("Email/get",mapOf("ids" to byId.keys,"properties" to listOf("id","mailboxIds")))
                val missing = current.path("notFound").mapNotNull { byId[it.asText()] }
                if (missing.isNotEmpty()) report(SeenBatch(missing=missing))
                val updates = current.path("list").filter { email ->
                    val memberships = email.path("mailboxIds")
                    email.path("id").asText() in byId && memberships.isObject && memberships.size() > 0 &&
                        trash.none { memberships.path(it).asBoolean() }
                }.associate { it.path("id").asText() to mapOf("keywords/\$seen" to true) }
                if (updates.isEmpty()) continue
                val state = current.path("state").asText("").takeIf { it.isNotBlank() }
                    ?: throw ApiException(502,"JMAP 服务未返回可核对的邮件状态")
                val result = call("Email/set",mapOf("ifInState" to state,"update" to updates))
                val marked = updates.keys.filter { result.path("updated").has(it) }.map(byId::getValue)
                report(SeenBatch(marked=marked))
            }
        }
        fun permanentlyDelete(id: String, trash: String) {
            val current = call("Email/get",mapOf("ids" to listOf(id),"properties" to listOf("id","mailboxIds")))
            val email = firstEmail(current)
            val mailboxes = email.path("mailboxIds")
            if (!mailboxes.path(trash).asBoolean() || mailboxes.size() != 1)
                throw ApiException(409,"只能永久删除仅在垃圾箱中的邮件，请刷新列表")
            val state = current.path("state").takeIf { it.isTextual }?.asText()?.takeIf { it.isNotBlank() }
                ?: throw ApiException(502,"JMAP 服务未返回可核对的邮件状态")
            // Reject the delete if another client moved or restored this email since the read.
            val result = call("Email/set",mapOf("ifInState" to state,"destroy" to listOf(id)))
            if (result.path("destroyed").any { it.asText() == id }) return
            if (result.path("notDestroyed").has(id))
                throw ApiException(422,"JMAP 服务未接受永久删除，请检查原邮箱权限")
            throw ApiException(502,"永久删除结果待确认，请刷新并检查原邮箱")
        }
        fun download(blobId: String, name: String, type: String): ByteArray {
            val values = mapOf("accountId" to accountId,"blobId" to blobId,"name" to name,"type" to type)
            var template = document.path("downloadUrl").asText("")
            values.forEach { (key,value) -> template = template.replace("{$key}", URLEncoder.encode(value,Charsets.UTF_8).replace("+","%20")) }
            if (template.isBlank() || template.contains('{') || template.contains('}')) throw ApiException(502,"JMAP 附件地址无效")
            return exchange(destination(template),null,properties.maxAttachmentBytes)
        }
        fun upload(file: OutboundAttachment): String {
            val template = document.path("uploadUrl").asText("")
            val url = template.replace("{accountId}",URLEncoder.encode(accountId,Charsets.UTF_8).replace("+","%20"))
            val maximum = document.path("capabilities").path(JMAP_CORE).path("maxSizeUpload").asLong(Long.MAX_VALUE)
            if (url == template || url.contains('{') || file.bytes.size > maximum)
                throw ApiException(422,"JMAP 邮箱不支持该附件上传，邮件尚未提交")
            val result = try { json(exchange(destination(url),file.bytes,16*1024,file.contentType)) }
                catch (_: ApiException) { throw ApiException(422,"JMAP 附件上传失败，邮件尚未提交") }
            val blobId = result.path("blobId").asText("")
            if (result.path("accountId").asText() != accountId || blobId.isBlank() || blobId.length > 512 ||
                result.path("size").asLong(-1) != file.bytes.size.toLong())
                throw ApiException(422,"JMAP 附件上传未获确认，邮件尚未提交")
            return blobId
        }
    }
    private fun json(bytes: ByteArray): JsonNode = try { mapper.readTree(bytes) ?: throw IllegalArgumentException() }
        catch (_: Exception) { throw ApiException(502,"JMAP 服务返回了无法识别的数据") }
    private fun remote(locator: MessageLocator): String = locator.remoteId ?: throw ApiException(400,"邮件协议标识不匹配，请刷新列表")
    private fun addresses(node: JsonNode): List<MailAddress> = node.take(50).map { MailAddress(it.path("name").asText(""),it.path("email").asText("")) }
    private fun messageId(node: JsonNode): String? = node.firstOrNull()?.asText("")?.takeIf { it.isNotBlank() }?.let { "<${it.removeSurrounding("<",">")}>" }
    private fun summary(session: Session, node: JsonNode, boxes: List<JsonNode>): MessageSummary {
        val account = session.account.view
        val mailboxIds = node.path("mailboxIds")
        val sent = boxes.any { it.path("role").asText("") == "sent" && mailboxIds.path(it.path("id").asText("")).asBoolean() }
        val trash = boxes.any { it.path("role").asText("") == "trash" && mailboxIds.path(it.path("id").asText("")).asBoolean() }
        val id = node.path("id").asText("")
        if (id.length !in 1..512) throw ApiException(502,"JMAP 邮件标识无效")
        return MessageSummary(ids.encode(MessageLocator(account.id,"JMAP",1,1,id)),account.id,account.name,account.email,
            mailboxIds.fieldNames().asSequence().firstOrNull().orEmpty(),node.path("subject").asText("").take(998),
            addresses(node.path("from")).firstOrNull() ?: MailAddress("",""),
            runCatching { Instant.parse(node.path("receivedAt").asText("")).toEpochMilli() }.getOrDefault(0),
            !sent && !node.path("keywords").path("\$seen").asBoolean(),addresses(node.path("to")),addresses(node.path("cc")),
            messageId(node.path("messageId")),messageId(node.path("inReplyTo")),addresses(node.path("replyTo")),addresses(node.path("bcc")),sent,
            node.path("header:X-MailIsle-Request-ID:asText").asText("").takeIf { it.length in 1..100 },
            node.path("keywords").path("\$flagged").asBoolean(),trash)
    }
    private fun recentIds(session: Session, boxes: List<JsonNode>, limit: Int): List<String> {
        val pageSize = limit.coerceIn(1,100)
        val queries = boxes.map { box ->
            mapOf("filter" to mapOf("inMailbox" to box.path("id").asText("")),
                "sort" to listOf(mapOf("property" to "receivedAt","isAscending" to false)),"limit" to pageSize)
        }
        return session.queryEmails(queries).flatMap { it.path("ids").take(pageSize).map { id -> id.asText("") } }.distinct()
    }
    private fun readEmails(session: Session, emailIds: Collection<String>, properties: List<String>,
        bodyProperties: List<String>? = null): List<JsonNode> {
        val batches = emailIds.chunked(session.headerBatchSize)
        val arguments = batches.map { batch ->
            buildMap {
                put("ids",batch)
                put("properties",properties)
                if (bodyProperties != null) put("bodyProperties",bodyProperties)
            }
        }
        return batches.asSequence().zip(session.getEmails(arguments)).flatMap { (batch,result) ->
            val found = result.path("list").associateBy { it.path("id").asText() }
            // Email/get can return objects in a different order from Email/query.
            batch.mapNotNull(found::get)
        }.toList()
    }
    private fun readHeaders(session: Session, boxes: List<JsonNode>, emailIds: List<String>): List<MessageSummary> =
        readEmails(session,emailIds,jmapHeaders).map { summary(session,it,boxes) }
    override fun check(account: StoredAccount) {
        val session = Session(account)
        val identities = session.call("Identity/get").path("list")
        if (identities.none { it.path("email").asText("").equals(account.view.email,true) })
            throw ApiException(422,"JMAP 身份与所填邮箱不一致，请检查登录名和令牌")
        val boxes = session.boxes()
        session.role(boxes,"inbox"); session.role(boxes,"drafts"); session.role(boxes,"sent")
    }
    override fun folders(account: StoredAccount): List<FolderView> = Session(account).boxes().map {
        val role = it.path("role").asText("").takeIf { r -> r.isNotBlank() }
        FolderView(it.path("id").asText(""),it.path("name").asText(""),role == "trash",role)
    }
    override fun messages(account: StoredAccount, folder: String, limit: Int): List<MessageSummary> {
        val session = Session(account); val boxes = session.boxes()
        val box = if (folder == "INBOX") session.role(boxes,"inbox") else boxes.firstOrNull { it.path("id").asText("") == folder }
            ?: throw ApiException(404,"邮件文件夹不存在")
        return readHeaders(session,boxes,recentIds(session,listOf(box),limit))
    }
    override fun snapshot(account: StoredAccount, limit: Int): MailboxSnapshot {
        val session = Session(account); val boxes = session.boxes()
        val recentBoxes = listOf(session.role(boxes,"inbox"),session.role(boxes,"sent"))
        return MailboxSnapshot(readHeaders(session,boxes,recentIds(session,recentBoxes,limit)))
    }
    override fun snapshot(account: StoredAccount, limit: Int, publish: (List<MessageSummary>) -> Unit): MailboxSnapshot {
        val session = Session(account)
        val boxes = session.boxes()
        val messages = linkedMapOf<String,MessageSummary>()
        for (role in listOf("inbox","sent")) {
            val box = session.role(boxes,role)
            val headers = readHeaders(session,boxes,recentIds(session,listOf(box),limit))
            publish(headers)
            headers.forEach { messages[it.id] = it }
        }
        return MailboxSnapshot(messages.values.toList())
    }
    override fun history(account: StoredAccount, query: HistoryQuery): HistoryBatch {
        val session = Session(account)
        val boxes = session.boxes()
        val emailIds = linkedSetOf<String>()
        val cursor = query.cursor.toMutableMap()
        val warnings = mutableListOf<String>()
        val queries = linkedMapOf<String,Map<String,Any>>()
        for (role in listOf("inbox","sent")) {
            if (cursor[role] == "") continue
            val box = boxes.singleOrNull { it.path("role").asText("") == role }
            if (box == null) {
                warnings.add(if (role == "sent") "未找到已发送文件夹" else "未找到收件箱")
                cursor[role] = ""
                continue
            }
            val filter = mutableMapOf<String,Any>("inMailbox" to box.path("id").asText(""))
            query.since?.let { filter["after"] = Instant.ofEpochSecond(it/1000).toString() }
            query.before?.let { filter["before"] = Instant.ofEpochSecond((it+999)/1000).toString() }
            val textFields = listOf("from","to","cc","bcc") + if (query.contact == null) listOf("subject") else emptyList()
            val condition = if (query.attachmentName) filter else mapOf("operator" to "AND","conditions" to listOf(filter,
                mapOf("operator" to "OR","conditions" to textFields.map { mapOf(it to (query.contact ?: query.keyword)) })))
            val arguments = mutableMapOf<String,Any>("filter" to condition,"limit" to HISTORY_PAGE_SIZE+1,
                "sort" to listOf(mapOf("property" to "receivedAt","isAscending" to false)))
            cursor[role]?.let { arguments["anchor"] = it; arguments["anchorOffset"] = 1 }
            queries[role] = arguments
        }
        val results = session.queryEmails(queries.values.toList())
        for ((role,result) in queries.keys.zip(results)) {
            val page = result.path("ids").take(HISTORY_PAGE_SIZE+1).map { it.asText() }
            val selected = page.take(HISTORY_PAGE_SIZE)
            val more = page.size > HISTORY_PAGE_SIZE || (result.has("limit") && page.size == result.path("limit").asInt())
            cursor[role] = if (more) selected.lastOrNull().orEmpty() else ""
            emailIds.addAll(selected)
        }
        val fields = if (query.attachmentName) jmapHeaders + "attachments" else jmapHeaders
        val messages = readEmails(session,emailIds,fields,bodyProperties=listOf("name")).map { node ->
            val summary = summary(session,node,boxes)
            if (query.attachmentName) summary.copy(attachmentNames=node.path("attachments").take(500)
                .mapNotNull { it.path("name").asText("").take(512).takeIf(String::isNotBlank) }.distinct()) else summary
        }
        return HistoryBatch(messages,cursor,warnings)
    }
    private fun parts(email: JsonNode): List<JsonNode> {
        val found = mutableListOf<JsonNode>()
        fun visit(part: JsonNode, depth: Int) {
            if (depth > 30 || found.size >= 500) throw ApiException(413,"邮件结构过于复杂")
            found.add(part)
            part.path("subParts").forEach { visit(it,depth+1) }
        }
        visit(email.path("bodyStructure"),0)
        return found.filter { it.path("blobId").asText("").isNotBlank() &&
            (it.path("disposition").asText("") == "attachment" || it.path("name").asText("").isNotBlank() ||
                it.path("type").asText("").startsWith("image/")) }
    }
    override fun detail(account: StoredAccount, locator: MessageLocator): MessageDetail {
        val session = Session(account)
        val (email,boxes) = session.emailWithBoxes(
            remote(locator),
            jmapHeaders + listOf(
                "textBody","htmlBody","bodyStructure","bodyValues",
                "header:List-Unsubscribe:asText","header:List-Unsubscribe-Post:asText",
                "header:Authentication-Results:asText",
            ),
        )
        if (email.path("size").asLong() > 32*1024*1024) throw ApiException(413,"邮件超过在线解析大小限制")
        fun text(body: String, max: Int) = email.path(body).map { email.path("bodyValues").path(it.path("partId").asText("")) }
            .onEach { if (it.path("isTruncated").asBoolean()) throw ApiException(413,"邮件正文过长，请使用原邮箱查看完整内容") }
            .joinToString("\n") { it.path("value").asText("") }.take(max)
        val html = text("htmlBody",400_000).takeIf { it.isNotBlank() }?.let(::mailHtml)
        val attachments = parts(email).map { AttachmentView(it.path("partId").asText(""),it.path("name").asText("").ifBlank { "附件" },
            it.path("type").asText(""),it.path("size").asLong().coerceIn(0,Int.MAX_VALUE.toLong()).toInt(),
            it.path("cid").asText("").takeIf { v -> v.isNotBlank() }?.removeSurrounding("<",">"),it.path("disposition").asText("") != "attachment") }
        val unsub = MailMetadataParser.parseUnsubscribe(
            email.path("header:List-Unsubscribe:asText").asText("").takeIf { it.isNotBlank() },
            email.path("header:List-Unsubscribe-Post:asText").asText("").takeIf { it.isNotBlank() },
        )
        val authStatus = MailMetadataParser.parseAuthResults(
            listOfNotNull(email.path("header:Authentication-Results:asText").asText("").takeIf { it.isNotBlank() }),
        )
        val invite = run {
            val icsPart = parts(email).firstOrNull {
                it.path("type").asText("").startsWith("text/calendar", true) ||
                    it.path("name").asText("").lowercase().endsWith(".ics")
            }
            if (icsPart != null && icsPart.path("size").asLong() in 1..200_000) {
                runCatching {
                    val bytes = session.download(
                        icsPart.path("blobId").asText(""),
                        icsPart.path("name").asText("invite.ics"),
                        icsPart.path("type").asText("text/calendar"),
                    )
                    MailMetadataParser.parseCalendarInvite(bytes.toString(Charsets.UTF_8))
                }.getOrNull()
            } else null
        }
        return MessageDetail(summary(session,email,boxes()),addresses(email.path("to")),addresses(email.path("cc")),
            text("textBody",200_000).ifBlank { html?.let { Jsoup.parse(it).wholeText() }.orEmpty() },html,attachments,
            messageId(email.path("messageId")),MAIL_CONTENT_VERSION,
            unsubscribe=unsub,calendarInvite=invite,authStatus=authStatus)
    }
    override fun rawMessage(account: StoredAccount, locator: MessageLocator): AttachmentDownload {
        val session = Session(account)
        val email = session.email(remote(locator), listOf("blobId", "size", "subject"))
        if (email.path("size").asLong() > 32 * 1024 * 1024) throw ApiException(413, "邮件超过 32 MB 导出限制")
        val blobId = email.path("blobId").asText("")
        if (blobId.isBlank()) throw ApiException(422, "JMAP 服务未返回原始邮件 blobId")
        val subject = email.path("subject").asText("").replace(Regex("[^\\p{L}\\p{N}._-]+"), "_").take(60).ifBlank { "message" }
        return AttachmentDownload("$subject.eml", session.download(blobId, "$subject.eml", "message/rfc822"))
    }
    override fun attachment(account: StoredAccount, locator: MessageLocator, part: String): AttachmentDownload {
        val session = Session(account); val email = session.email(remote(locator),listOf("bodyStructure"))
        val selected = parts(email).firstOrNull { it.path("partId").asText("") == part } ?: throw ApiException(404,"附件不存在")
        if (selected.path("size").asLong() > properties.maxAttachmentBytes) throw ApiException(413,"附件超过大小限制")
        val name = selected.path("name").asText("").ifBlank { "附件" }
        return AttachmentDownload(name,session.download(selected.path("blobId").asText(""),name,selected.path("type").asText("")))
    }
    override fun setSeen(account: StoredAccount, locator: MessageLocator, seen: Boolean) {
        Session(account).update(remote(locator),mapOf("keywords/\$seen" to if (seen) true else null))
    }
    override fun markRead(account: StoredAccount, locators: List<MessageLocator>, report: (SeenBatch) -> Unit) {
        Session(account).markRead(locators,report)
    }
    override fun setStarred(account: StoredAccount, locator: MessageLocator, starred: Boolean) {
        Session(account).update(remote(locator),mapOf("keywords/\$flagged" to if (starred) true else null))
    }
    override fun trash(account: StoredAccount, locator: MessageLocator) {
        val session = Session(account); val id = remote(locator)
        val email = session.email(id,listOf("mailboxIds")); val trash = session.role(session.boxes(),"trash").path("id").asText("")
        if (email.path("mailboxIds").path(trash).asBoolean()) throw ApiException(409,"邮件已在垃圾箱中，请从邮件视图打开垃圾箱执行永久删除")
        session.update(id,mapOf("mailboxIds" to mapOf(trash to true)))
    }
    override fun archive(account: StoredAccount, locator: MessageLocator) {
        val session = Session(account); val id = remote(locator)
        val email = session.email(id,listOf("mailboxIds"))
        val boxes = session.boxes()
        val archive = boxes.firstOrNull { it.path("role").asText("") == "archive" }?.path("id")?.asText("")
            ?: throw ApiException(422,"JMAP 服务未配置归档文件夹，请使用“移动到文件夹”手动选择")
        if (email.path("mailboxIds").path(archive).asBoolean()) throw ApiException(409,"邮件已在归档文件夹中")
        session.update(id,mapOf("mailboxIds" to mapOf(archive to true)))
    }
    override fun markSpam(account: StoredAccount, locator: MessageLocator) {
        val session = Session(account); val id = remote(locator)
        val email = session.email(id,listOf("mailboxIds"))
        val boxes = session.boxes()
        val junk = boxes.firstOrNull { it.path("role").asText("") == "junk" }?.path("id")?.asText("")
            ?: throw ApiException(422,"JMAP 服务未配置垃圾邮件文件夹")
        if (email.path("mailboxIds").path(junk).asBoolean()) throw ApiException(409,"邮件已在垃圾邮件文件夹中")
        session.update(id,mapOf("mailboxIds" to mapOf(junk to true)))
    }
    override fun move(account: StoredAccount, locator: MessageLocator, targetFolder: String) {
        val session = Session(account); val id = remote(locator)
        val email = session.email(id,listOf("mailboxIds"))
        val boxes = session.boxes()
        val target = boxes.firstOrNull { it.path("id").asText("") == targetFolder || it.path("name").asText("") == targetFolder }
            ?.path("id")?.asText("")
            ?: throw ApiException(404,"目标文件夹不存在，请刷新文件夹列表")
        if (email.path("mailboxIds").path(target).asBoolean()) throw ApiException(409,"邮件已在该文件夹中")
        session.update(id,mapOf("mailboxIds" to mapOf(target to true)))
    }
    override fun createFolder(account: StoredAccount, name: String): FolderView {
        val clean = name.trim()
        if (clean.isEmpty() || clean.length > 128) throw ApiException(400, "文件夹名称无效")
        val session = Session(account)
        val created = session.call("Mailbox/set", mapOf("create" to mapOf("f1" to mapOf("name" to clean))))
            .path("created").path("f1")
        val id = created.path("id").asText("")
        if (id.isBlank()) throw ApiException(422, "JMAP 服务未能创建文件夹")
        return FolderView(id, clean, false, null)
    }
    override fun deleteFolder(account: StoredAccount, path: String) {
        val session = Session(account)
        val box = session.boxes().firstOrNull { it.path("id").asText("") == path || it.path("name").asText("") == path }
            ?: throw ApiException(404, "文件夹不存在")
        val role = box.path("role").asText("").lowercase()
        if (role in setOf("inbox", "sent", "drafts", "trash", "junk", "archive")) {
            throw ApiException(409, "系统文件夹不允许删除")
        }
        val id = box.path("id").asText("")
        val res = session.call("Mailbox/set", mapOf("destroy" to listOf(id)))
        if (!res.path("destroyed").any { it.asText("") == id }) {
            throw ApiException(422, "JMAP 服务拒绝删除该文件夹")
        }
    }
    override fun permanentlyDelete(account: StoredAccount, locator: MessageLocator) {
        val session = Session(account)
        val trash = session.role(session.boxes(),"trash").path("id").asText("")
        session.permanentlyDelete(remote(locator),trash)
    }
    override fun send(account: StoredAccount, input: SendInput, attachments: List<OutboundAttachment>): TransportSendResult {
        val session = Session(account); val boxes = session.boxes()
        val draft = session.role(boxes,"drafts").path("id").asText(""); val sent = session.role(boxes,"sent").path("id").asText("")
        val identity = session.call("Identity/get").path("list").firstOrNull { it.path("email").asText("").equals(input.from,true) }
            ?: throw ApiException(422,"JMAP 服务未授权该发信身份")
        val messageId = "${input.requestId}@${input.from.substringAfterLast('@')}"
        val safeBodyHtml = input.bodyHtml?.takeIf { it.isNotBlank() }?.let(::mailHtml)
        val bodyValues = mutableMapOf<String, Any>("text" to mapOf("value" to input.bodyText))
        val body = mutableMapOf<String,Any?>("mailboxIds" to mapOf(draft to true),"keywords" to mapOf("\$draft" to true),
            "messageId" to listOf(messageId),"from" to listOf(mapOf("email" to input.from,"name" to identity.path("name").asText(""))),
            "subject" to input.subject,"textBody" to listOf(mapOf("partId" to "text","type" to "text/plain")),
            "bodyValues" to bodyValues,"header:X-MailIsle-Request-ID:asText" to input.requestId)
        if (safeBodyHtml != null) {
            body["htmlBody"] = listOf(mapOf("partId" to "html", "type" to "text/html"))
            bodyValues["html"] = mapOf("value" to safeBodyHtml)
        }
        mapOf("to" to input.to,"cc" to input.cc,"bcc" to input.bcc).filterValues { it.isNotEmpty() }
            .forEach { (name,values) -> body[name] = values.map { mapOf("email" to it) } }
        input.inReplyTo?.let { body["inReplyTo"] = listOf(it.removeSurrounding("<",">")) }
        if (input.references.isNotEmpty()) body["references"] = input.references.map { it.removeSurrounding("<",">") }
        if (attachments.isNotEmpty()) body["attachments"] = attachments.map { file ->
            mapOf("blobId" to session.upload(file),"name" to file.name,"type" to file.contentType,"disposition" to "attachment")
        }
        val created = session.call("Email/set",mapOf("create" to mapOf("draft" to body))).path("created").path("draft").path("id").asText("")
        if (created.isBlank()) throw ApiException(422,"JMAP 服务未接受邮件草稿，请检查发信身份和权限")
        // Exactly one submission call. A lost acknowledgement is UNKNOWN and is never retried.
        val result = session.call("EmailSubmission/set",mapOf("create" to mapOf("submission" to mapOf("emailId" to created,
            "identityId" to identity.path("id").asText(""),"envelope" to mapOf("mailFrom" to mapOf("email" to input.from),
                "rcptTo" to (input.to+input.cc+input.bcc).distinct().map { mapOf("email" to it) }))),
            "onSuccessUpdateEmail" to mapOf("#submission" to mapOf("mailboxIds" to mapOf(sent to true),"keywords/\$draft" to null,"keywords/\$seen" to true))))
        if (!result.path("created").path("submission").hasNonNull("id")) {
            if (result.path("notCreated").has("submission")) throw ApiException(422,"JMAP 服务拒绝提交，请检查收件人及发送权限")
            throw ApiException(502,"JMAP 发信结果待确认，请检查原邮箱，勿重复发送")
        }
        val archived = session.responses.any { it.path(0).asText("") == "Email/set" && it.path(1).path("updated").has(created) }
        return TransportSendResult("<$messageId>",archived)
    }
}
