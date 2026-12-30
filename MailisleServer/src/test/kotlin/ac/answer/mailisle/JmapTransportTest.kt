package ac.answer.mailisle

import com.fasterxml.jackson.databind.JsonNode
import com.fasterxml.jackson.module.kotlin.jacksonObjectMapper
import com.sun.net.httpserver.HttpServer
import org.assertj.core.api.Assertions.assertThat
import org.assertj.core.api.Assertions.assertThatThrownBy
import org.junit.jupiter.api.AfterEach
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test
import org.mockito.Mockito.clearInvocations
import org.mockito.Mockito.mockingDetails
import org.mockito.Mockito.spy
import org.springframework.core.io.ClassPathResource
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.datasource.DriverManagerDataSource
import org.springframework.jdbc.datasource.init.ResourceDatabasePopulator
import java.net.InetSocketAddress
import java.net.URI
import java.nio.file.Files
import java.util.Base64
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Real HTTP, JSON, JDBC and crypto; all remote traffic stays on an isolated loopback fixture. */
class JmapTransportTest {
    private val mapper = jacksonObjectMapper()
    private lateinit var server: HttpServer
    private lateinit var properties: MailProperties
    private lateinit var jdbc: JdbcTemplate
    private lateinit var accounts: AccountRepository
    private lateinit var service: AccountService
    private lateinit var gateway: JmapGateway
    private lateinit var cache: MailCache
    private lateinit var endpointPolicy: EndpointPolicy
    private lateinit var send: SendService
    private lateinit var account: StoredAccount
    private lateinit var origin: String
    private val core = "urn:ietf:params:jmap:core"
    private val mail = "urn:ietf:params:jmap:mail"
    private val submission = "urn:ietf:params:jmap:submission"
    private var eventsUrl: String? = null
    private var eventsPayloadOverride: String? = null
    private var expired = false
    private var createdPages: List<List<String>> = emptyList()
    private var incomplete = false
    private var omitState = false
    private var breakPage = false
    private var wrongId = false
    private var conflictingDelete = false
    private val cursors = mutableListOf<String>()
    private var apiOverride: String? = null
    private var downloadOverride: String? = null
    private var uploadOverride: String? = null
    private var wellKnownRedirectTarget: String? = "/session"
    private var uploaded: ByteArray? = null
    private var createdDraft: com.fasterxml.jackson.databind.JsonNode? = null
    private var dropSubmission = false
    private var rejectSubmission = false
    private var rejectUpdate = false
    private var submissionCount = 0
    private var downloadCount = 0
    private var content = "image".toByteArray()
    private var includeTextAttachment = false
    private val headers = mutableListOf<String>()
    private var keywords = mutableMapOf<String,Any>()
    private var mailboxIds = mapOf("inbox" to true)
    private var queriedIds = mapOf("inbox" to listOf("m1"))
    private val destroyedIds = mutableListOf<String>()
    private val bulkReadIds = mutableSetOf<String>()
    private var changeStateBeforeDestroy = false
    private var maxCallsInRequest = 2
    private var maxSizeRequest = 10_000_000
    private val apiBatches = mutableListOf<List<String>>()
    private val queryBatchSizes get() = apiBatches.filter { "Email/query" in it }.map { it.size }
    private var maxObjectsInGet = 500
    private val fetchedIds = mutableListOf<List<String>>()
    private lateinit var lastEmailGet: JsonNode
    private val boxes = listOf("inbox","sent","drafts","trash").map { mapOf("id" to it,"name" to it,"role" to it) }
    private fun email(id: String, arguments: JsonNode) = mapOf("id" to id,
        "mailboxIds" to if (id == "m1") mailboxIds else queriedIds.filterValues { id in it }.keys.associateWith { true },
        "keywords" to if (id in bulkReadIds) keywords + ("\$seen" to true) else keywords,"size" to 200,
        "subject" to "JMAP test","from" to listOf(mapOf("name" to "Sender","email" to "sender@example.test")),
        "to" to listOf(mapOf("email" to "alice@example.test")),"receivedAt" to "2026-11-04T10:00:00Z",
        "messageId" to listOf(if (id == "m1") "remote@example.test" else "$id@example.test"),
        "inReplyTo" to null,"header:X-MailIsle-Request-ID:asText" to null,
        "textBody" to listOf(mapOf("partId" to "1")),"htmlBody" to listOf(mapOf("partId" to "2")),
        "bodyValues" to bodyValues(arguments),
        "attachments" to listOf(mapOf("name" to "照片.png")),
        "bodyStructure" to mapOf("type" to "multipart/mixed","subParts" to buildList {
            add(mapOf("partId" to "1","blobId" to "body","type" to "text/plain","name" to null))
            add(mapOf("partId" to "2","blobId" to "html","type" to "text/html","name" to null))
            add(mapOf("partId" to "3","blobId" to "image","type" to "image/png","size" to 5,"name" to "照片.png","cid" to "photo","disposition" to "inline"))
            if (includeTextAttachment) add(mapOf("partId" to "4","blobId" to "notes","type" to "text/plain","size" to 9,
                "name" to "notes.txt","disposition" to "attachment"))
        }))

    private fun bodyValues(arguments: JsonNode) = buildMap {
        val all = arguments.path("fetchAllBodyValues").asBoolean()
        if (all || arguments.path("fetchTextBodyValues").asBoolean()) put("1",mapOf("value" to "hello"))
        if (all || arguments.path("fetchHTMLBodyValues").asBoolean())
            put("2",mapOf("value" to "<p>hello</p><script>bad()</script><img src='cid:photo'>"))
        if (all && includeTextAttachment) put("4",mapOf("value" to "file text"))
    }

    @BeforeEach fun start() {
        server = HttpServer.create(InetSocketAddress("localhost",0),0)
        origin = "http://localhost:${server.address.port}"
        server.createContext("/") { exchange ->
            headers.add(exchange.requestHeaders.getFirst("Authorization").orEmpty())
            fun respond(value: Any) {
                val bytes = mapper.writeValueAsBytes(value)
                exchange.responseHeaders.add("Content-Type","application/json")
                exchange.sendResponseHeaders(200,bytes.size.toLong())
                exchange.responseBody.use { it.write(bytes) }
            }
            when (exchange.requestURI.path) {
                "/.well-known/jmap" -> {
                    val target = wellKnownRedirectTarget
                    if (target != null) {
                        exchange.responseHeaders.add("Location", target)
                        exchange.sendResponseHeaders(307, -1)
                        exchange.close()
                    } else {
                        exchange.sendResponseHeaders(404, -1)
                        exchange.close()
                    }
                }
                "/session" -> respond(mapOf("capabilities" to mapOf(core to mapOf("maxObjectsInGet" to maxObjectsInGet,
                    "maxCallsInRequest" to maxCallsInRequest,"maxSizeRequest" to maxSizeRequest),
                    mail to emptyMap<String,Any>(),submission to emptyMap<String,Any>()),
                    "accounts" to mapOf("a" to mapOf("isReadOnly" to false,"accountCapabilities" to mapOf(mail to emptyMap<String,Any>(),submission to emptyMap<String,Any>()))),
                    "primaryAccounts" to mapOf(mail to "a",submission to "a"),"apiUrl" to (apiOverride ?: "$origin/api"),
                    "eventSourceUrl" to eventsUrl,
                    "uploadUrl" to (uploadOverride ?: "$origin/upload/{accountId}"),
                    "downloadUrl" to (downloadOverride ?: "$origin/download/{accountId}/{blobId}/{name}?type={type}")))
                "/events" -> {
                    check(exchange.requestURI.query == "types=Email&closeafter=no&ping=30")
                    val data = (eventsPayloadOverride ?: listOf("other","a").joinToString("") {
                        "event: state\ndata: {\"changed\":{\"$it\":{\"Email\":\"new\"}}}\n\n"
                    }).toByteArray()
                    exchange.responseHeaders.add("Content-Type","text/event-stream")
                    exchange.sendResponseHeaders(200,data.size.toLong())
                    exchange.responseBody.use { it.write(data) }
                }
                "/upload/a" -> {
                    val bytes = exchange.requestBody.readAllBytes()
                    uploaded = bytes
                    respond(mapOf("accountId" to "a","blobId" to "uploaded-blob","size" to bytes.size))
                }
                "/api" -> {
                    val request = exchange.requestBody.readAllBytes()
                    check(request.size <= maxSizeRequest)
                    val calls = mapper.readTree(request).path("methodCalls").toList()
                    check(calls.size <= maxCallsInRequest)
                    apiBatches.add(calls.map { it[0].asText() })
                    val responses = calls.flatMap { call ->
                        val method = call[0].asText(); val arguments = call[1]; val callId = call[2].asText()
                        if (method == "EmailSubmission/set") {
                            submissionCount++
                            if (dropSubmission) { exchange.close(); return@createContext }
                        }
                        val result: Any = when (method) {
                            "Identity/get" -> mapOf("list" to listOf(mapOf("id" to "identity","email" to "alice@example.test","name" to "Alice")))
                            "Mailbox/get" -> mapOf("list" to boxes)
                            "Email/changes" -> {
                                val since = arguments.path("sinceState").asText()
                                cursors.add(since)
                                if (expired) return@flatMap listOf(listOf("error",mapOf("type" to "cannotCalculateChanges"),callId))
                                if (createdPages.isNotEmpty()) {
                                    val page = if (since == "email-state") 0 else since.removePrefix("page-").toInt()
                                    val created = createdPages.getOrNull(page).orEmpty()
                                    check(created.size <= arguments.path("maxChanges").asInt())
                                    return@flatMap listOf(listOf("Email/changes",mapOf("oldState" to since,
                                        "newState" to "page-${page+1}","created" to created,"updated" to emptyList<String>(),
                                        "destroyed" to emptyList<String>(),"hasMoreChanges" to (page+1 < createdPages.size)),callId))
                                }
                                val first = since == "email-state"
                                mapOf("oldState" to since, "newState" to if (first) "second" else "third",
                                    "created" to if (first) listOf("m2") else emptyList(),
                                    "updated" to emptyList<String>(),"destroyed" to if (first) emptyList() else listOf("m1"),
                                    "hasMoreChanges" to first)
                            }
                            "Email/query" -> {
                                val filter = arguments.path("filter")
                                val mailbox = filter.path("inMailbox").asText(filter.path("conditions").path(0).path("inMailbox").asText())
                                val ids = queriedIds[mailbox].orEmpty().filterNot(destroyedIds::contains)
                                val anchor = arguments.path("anchor").asText("")
                                val start = if (anchor.isEmpty()) arguments.path("position").asInt() else ids.indexOf(anchor) + arguments.path("anchorOffset").asInt()
                                mapOf("ids" to ids.drop(start).take(arguments.path("limit").asInt()),
                                    "queryState" to if (breakPage && start>0) "changed" else "stable",
                                    "position" to start,"total" to ids.size)
                            }
                            "Email/get" -> {
                                lastEmailGet = arguments
                                val ids = arguments.path("ids").map { it.asText() }
                                fetchedIds.add(ids)
                                val known = queriedIds.values.flatten().toSet() + "m1"
                                val requested = arguments.path("properties").map { it.asText() }.toSet() + "id"
                                if (incomplete) return@flatMap listOf(listOf("Email/get",mapOf("list" to emptyList<String>()),callId))
                                val found = ids.filter { it in known && it !in destroyedIds }
                                mapOf("state" to (if (omitState) "" else "email-state"),"notFound" to ids - found.toSet(),"list" to found.asReversed().map { id ->
                                    email(id,arguments).filterKeys(requested::contains).let { if (wrongId) it + ("id" to "unrequested") else it }
                                })
                            }
                            "Email/set" -> if (arguments.has("create")) {
                                createdDraft = arguments.path("create").path("draft")
                                mapOf("created" to mapOf("draft" to mapOf("id" to "draft1")))
                            } else if (arguments.has("destroy")) {
                                val state = if (changeStateBeforeDestroy) "changed" else "email-state"
                                if (arguments.path("ifInState").asText() != state)
                                    return@flatMap listOf(listOf("error",mapOf("type" to "stateMismatch"),callId))
                                val ids = arguments.path("destroy").map { it.asText() }
                                destroyedIds.addAll(ids)
                                if (conflictingDelete) mapOf("destroyed" to ids,"notDestroyed" to mapOf(ids.first() to mapOf("type" to "forbidden")))
                                else mapOf("destroyed" to ids)
                            } else if (arguments.has("ifInState") && !arguments.path("update").path("m1").has("mailboxIds")) {
                                check(arguments.path("ifInState").asText() == "email-state")
                                val updates = arguments.path("update")
                                val marked = updates.fieldNames().asSequence()
                                    .filter { updates.path(it).path("keywords/\$seen").asBoolean() }.toList()
                                bulkReadIds.addAll(marked)
                                mapOf("updated" to marked.associateWith { null })
                            } else {
                                val patch = arguments.path("update").path("m1")
                                if (!rejectUpdate) {
                                    listOf("\$seen","\$flagged").forEach { keyword ->
                                        if (patch.has("keywords/$keyword")) {
                                            if (patch.path("keywords/$keyword").isNull) keywords.remove(keyword) else keywords[keyword] = true
                                        }
                                    }
                                    if (patch.has("mailboxIds")) {
                                        check(arguments.path("ifInState").asText() == "email-state")
                                        mailboxIds = patch.path("mailboxIds").fieldNames().asSequence().associateWith { true }
                                    }
                                }
                                if (rejectUpdate) mapOf("notUpdated" to mapOf("m1" to mapOf("type" to "forbidden"))) else mapOf("updated" to mapOf("m1" to null))
                            }
                            "EmailSubmission/set" -> if (rejectSubmission) mapOf("notCreated" to mapOf("submission" to mapOf("type" to "forbiddenToSend")))
                                else mapOf("created" to mapOf("submission" to mapOf("id" to "s1")))
                            else -> error("Unexpected JMAP method")
                        }
                        val responses = mutableListOf(listOf(method,result,callId))
                        if (method == "EmailSubmission/set" && !rejectSubmission) responses.add(listOf("Email/set",mapOf("updated" to mapOf("draft1" to null)),callId))
                        responses
                    }
                    respond(mapOf("methodResponses" to responses))
                }
                else -> {
                    downloadCount++
                    exchange.sendResponseHeaders(200,content.size.toLong()); exchange.responseBody.use { it.write(content) }
                }
            }
        }
        server.start()
        val ds = DriverManagerDataSource("jdbc:h2:mem:jmap_${UUID.randomUUID()};MODE=MySQL;DB_CLOSE_DELAY=-1","sa","")
        ResourceDatabasePopulator(ClassPathResource("schema.sql")).execute(ds)
        jdbc = JdbcTemplate(ds)
        properties = MailProperties(dataDirectory=Files.createTempDirectory("jmap-fixture-").toString(),allowedJmapHosts=listOf("localhost"),
            allowPrivateMailHosts=true,allowInsecureMail=true,maxAttachmentBytes=1024)
        val vault = SecretVault(properties,jdbc)
        endpointPolicy = spy(EndpointPolicy(properties))
        cache = MailCache(jdbc,mapper)
        gateway = JmapGateway(mapper,vault,endpointPolicy,properties,MessageIds(mapper),cache)
        accounts = AccountRepository(jdbc,mapper)
        val registry = GatewayRegistry(listOf(gateway))
        service = AccountService(accounts,vault,EndpointPolicy(properties),registry)
        val view = service.save("owner",AccountInput("JMAP","alice@example.test",protocol=MailProtocol.JMAP,username="alice@example.test",
            secret="fixture-password",jmapUrl="$origin/session"))
        account = accounts.get("owner",view.id)
        send = SendService(accounts,registry,jdbc,mapper,cache)
    }
    @AfterEach fun stop() { server.stop(0) }
    @Test fun `JMAP check and encrypted account persistence work without IMAP placeholders being validated`() {
        assertThat(account.view.protocol).isEqualTo(MailProtocol.JMAP)
        assertThat(account.view.jmapUrl).isEqualTo("$origin/session")
        assertThat(account.encryptedSecret).doesNotContain("fixture-password")
        assertThat(mapper.writeValueAsString(account.view)).doesNotContain("fixture-password","encryptedSecret")
        assertThat(headers).allMatch { it.startsWith("Basic ") }
        assertThat(gateway.folders(account)).hasSize(4)
    }
    @Test fun `JMAP snapshot fetches overlapping Inbox and Sent headers in one batch`() {
        queriedIds = mapOf("inbox" to listOf("m1","m2"),"sent" to listOf("m1","m3"))
        mailboxIds = mapOf("inbox" to true,"sent" to true)

        val snapshot = gateway.snapshot(account,100)

        assertThat(queryBatchSizes).containsExactly(2)
        assertThat(fetchedIds).containsExactly(listOf("m1","m2","m3"))
        val codec = MessageIds(mapper)
        assertThat(snapshot.messages.map { codec.decode(it.id).remoteId }).containsExactly("m1","m2","m3")
        assertThat(snapshot.messages.map { it.outgoing }).containsExactly(true,false,true)

        maxObjectsInGet = 2
        fetchedIds.clear()
        assertThat(gateway.snapshot(account,100)).isEqualTo(snapshot)
        assertThat(fetchedIds).containsExactly(listOf("m1","m2"),listOf("m3"))

        maxCallsInRequest = 1
        apiBatches.clear()
        assertThat(gateway.snapshot(account,100)).isEqualTo(snapshot)
        assertThat(queryBatchSizes).containsExactly(1,1)
        assertThat(apiBatches.filter { "Email/get" in it }).containsExactly(listOf("Email/get"),listOf("Email/get"))
    }
    @Test fun `JMAP detail reads body and mailbox roles in one request when supported`() {
        val locator = MessageLocator(account.view.id,"JMAP",1,1,"m1")
        mailboxIds = mapOf("sent" to true,"trash" to true)
        apiBatches.clear()

        val detail = gateway.detail(account,locator)

        assertThat(apiBatches).containsExactly(listOf("Email/get","Mailbox/get"))
        assertThat(detail.bodyText).isEqualTo("hello")
        assertThat(detail.summary.outgoing).isTrue()
        assertThat(detail.summary.inTrash).isTrue()

        maxCallsInRequest = 1
        apiBatches.clear()
        assertThat(gateway.detail(account,locator)).isEqualTo(detail)
        assertThat(apiBatches).containsExactly(listOf("Email/get"),listOf("Mailbox/get"))
    }
    @Test fun `read body CID images attachments flags and safe trash use real JMAP HTTP calls`() {
        val snapshot = gateway.snapshot(account,100)
        assertThat(snapshot.messages).hasSize(1)
        val summary = snapshot.messages.single()
        assertThat(summary.messageId).isEqualTo("<remote@example.test>")
        assertThat(summary.attachmentNames).containsExactly("照片.png")
        assertThat(summary.inReplyTo).isNull(); assertThat(summary.clientRequestId).isNull()
        val locator = MessageIds(mapper).decode(summary.id)
        assertThat(locator.remoteId).isEqualTo("m1")
        includeTextAttachment = true
        val detail = gateway.detail(account,locator)
        assertThat(detail.bodyText).isEqualTo("hello")
        assertThat(detail.bodyHtml).contains("hello","cid:photo").doesNotContain("script","bad()")
        assertThat(detail.attachments.map { it.name }).containsExactly("照片.png","notes.txt")
        assertThat(detail.attachments.first().contentId).isEqualTo("photo")
        assertThat(lastEmailGet.path("fetchAllBodyValues").asBoolean()).isFalse()
        assertThat(lastEmailGet.path("fetchTextBodyValues").asBoolean()).isTrue()
        assertThat(lastEmailGet.path("fetchHTMLBodyValues").asBoolean()).isTrue()
        clearInvocations(endpointPolicy)
        assertThat(gateway.attachment(account,locator,"3").bytes).isEqualTo(content)
        val checkedPaths = mockingDetails(endpointPolicy).invocations.filter { it.method.name == "jmapUrl" }
            .map { URI(it.arguments[0] as String).path }
        assertThat(checkedPaths).containsExactly("/session","/api","/download/a/image/照片.png")
        assertThat(lastEmailGet.path("properties").map { it.asText() }).containsExactly("bodyStructure")
        assertThat(lastEmailGet.path("fetchAllBodyValues").asBoolean()).isFalse()
        assertThat(lastEmailGet.path("fetchTextBodyValues").asBoolean()).isFalse()
        assertThat(lastEmailGet.path("fetchHTMLBodyValues").asBoolean()).isFalse()
        assertThat(downloadCount).isEqualTo(1)
        gateway.setStarred(account,locator,true); gateway.setSeen(account,locator,true)
        val updated = gateway.messages(account,"INBOX",1).single()
        assertThat(updated.starred).isTrue(); assertThat(updated.unread).isFalse()
        assertThat(updated.id).isEqualTo(summary.id)
        gateway.trash(account,locator)
        assertThat(mailboxIds).containsOnlyKeys("trash")
        assertThatThrownBy { gateway.trash(account,locator) }.isInstanceOf(ApiException::class.java)
        assertThatThrownBy { gateway.attachment(account,locator,"unrelated-blob") }.isInstanceOf(ApiException::class.java)
        assertThat(downloadCount).isEqualTo(1)
    }
    @Test fun `JMAP advances durable cursors page by page and rebaselines expired state`() {
        val registry = GatewayRegistry(listOf(gateway))
        val service = ConversationService(accounts,registry,cache,MailService(accounts,registry,MessageIds(mapper),cache))
        fun sync() { assertThat(service.sync("owner").failures).isEmpty() }
        sync()
        assertThat(cache.list("owner")).hasSize(1)
        queriedIds = mapOf("inbox" to listOf("m2"))
        fetchedIds.clear()
        apiBatches.clear()
        sync()
        assertThat(cursors).containsExactly("email-state","second")
        assertThat(fetchedIds.flatten()).containsExactly("m2")
        assertThat(apiBatches.flatten()).doesNotContain("Email/query")
        assertThat(cache.list("owner").single().summary.messageId).isEqualTo("<m2@example.test>")
        expired = true
        sync()
        assertThat(cursors.last()).isEqualTo("third")
        assertThat(apiBatches.flatten()).contains("Email/query")
        service.stopSyncWorkers()
    }

    @Test fun `large JMAP burst survives a lost cursor with old moves and deletions beyond the recent window`() {
        val registry = GatewayRegistry(listOf(gateway))
        val service = ConversationService(accounts,registry,cache,MailService(accounts,registry,MessageIds(mapper),cache))
        val arrivals = (2..1251).map { "m$it" }
        fun sync() { assertThat(service.sync("owner").failures).isEmpty() }
        try {
            maxObjectsInGet = 75
            sync()
            queriedIds = mapOf("inbox" to arrivals + "m1")
            createdPages = arrivals.chunked(500)
            fetchedIds.clear()
            sync()
            assertThat(cursors).containsExactly("email-state","page-1","page-2")
            assertThat(fetchedIds.flatten()).containsExactlyInAnyOrderElementsOf(arrivals)
            assertThat(fetchedIds.all { it.size <= 75 }).isTrue()
            assertThat(cache.list("owner")).hasSize(1251)
            expired = true
            val gone = arrivals.takeLast(301)
            destroyedIds.addAll(gone)
            val moved = arrivals.dropLast(301).takeLast(250)
            queriedIds = mapOf("inbox" to arrivals.dropLast(551) + "m1","trash" to moved)
            sync()
            val remaining = cache.list("owner").map { it.summary }
            assertThat(remaining).hasSize(950)
            assertThat(remaining.filter { it.inTrash }.map { it.messageId })
                .containsExactlyInAnyOrderElementsOf(moved.map { "<$it@example.test>" })
            assertThat(remaining.map { it.messageId }).doesNotContainAnyElementsOf(gone.map { "<$it@example.test>" })
        } finally { service.stopSyncWorkers() }
    }

    @Test fun `incomplete Email get leaves the durable cursor unchanged for replay`() {
        val registry = GatewayRegistry(listOf(gateway))
        val service = ConversationService(accounts,registry,cache,MailService(accounts,registry,MessageIds(mapper),cache))
        try {
            service.sync("owner")
            queriedIds = mapOf("inbox" to listOf("m2"))
            incomplete = true
            assertThat(service.sync("owner").failures).hasSize(1)
            incomplete = false
            assertThat(service.sync("owner").failures).isEmpty()
            assertThat(cursors).containsExactly("email-state","email-state","second")
            assertThat(cache.list("owner").single().summary.messageId).isEqualTo("<m2@example.test>")
        } finally { service.stopSyncWorkers() }
    }

    @Test fun `undo restores all JMAP memberships and refuses a concurrent move`() {
        val mail = MailService(accounts,GatewayRegistry(listOf(gateway)),MessageIds(mapper),cache)
        mailboxIds = mapOf("inbox" to true,"sent" to true)
        val original = mail.inbox("owner",account.view.id,"INBOX",10).messages.single()
        val receipt = mail.trash("owner",original.id)
        assertThat(mailboxIds).containsOnlyKeys("trash")
        assertThat(mail.undo("owner",requireNotNull(receipt.undoToken)).failed).isEmpty()
        assertThat(mailboxIds).containsOnlyKeys("inbox","sent")
        val again = mail.trash("owner",original.id)
        mailboxIds = mapOf("drafts" to true)
        assertThat(mail.undo("owner",requireNotNull(again.undoToken)).failed).hasSize(1)
        assertThat(mailboxIds).containsOnlyKeys("drafts")
    }

    @Test fun `SSE validates origin and dispatches only the selected JMAP account`() {
        eventsUrl = "/events?types={types}&closeafter={closeafter}&ping={ping}"
        var ready = false
        var changes = 0
        assertThat(gateway.listen(account,{ready=true},{changes++},{true},{})).isTrue()
        assertThat(ready).isTrue()
        assertThat(changes).isEqualTo(1)
        eventsUrl = "https://other.example.test/events"
        assertThatThrownBy { gateway.listen(account,{},{},{true},{}) }.isInstanceOf(ApiException::class.java)
    }

    @Test fun `full JMAP pages recheck displaced IDs and distinguish external moves from destruction`() {
        fun sync() = gateway.snapshot(account,1) { cache.upsertSummaries(account,it) }.also {
            cache.removeMissing("owner",account.view.id,it.missingLocators)
        }
        val original = sync().messages.single()
        val key = cache.locations.find("owner",account.view.id,listOf(original.id)).getValue(original.id)
        // Force the newly published row ahead of the original in the recent window.
        jdbc.update("UPDATE mail_membership SET received_at=0 WHERE cache_id=?",key)
        queriedIds = mapOf("inbox" to listOf("m2"))
        mailboxIds = mapOf("projects" to true)
        val moved = sync()
        assertThat(moved.missingLocators).isEmpty()
        assertThat(cache.get("owner",key).summary.folderRoles).containsOnlyKeys("projects")
        assertThat(moved.checkpoints.single().jmapState).isEqualTo("email-state")
        queriedIds = mapOf("inbox" to listOf("m1"))
        mailboxIds = mapOf("inbox" to true)
        sync()
        destroyedIds.add("m1")
        val deleted = sync()
        assertThat(deleted.missingLocators).containsExactly(original.id)
    }

    @Test fun `progressive JMAP snapshot publishes inbox before querying sent`() {
        queriedIds = mapOf("inbox" to listOf("m1"),"sent" to listOf("m2"))
        apiBatches.clear()
        val published = mutableListOf<List<MessageSummary>>()
        val result = gateway.snapshot(account,100) { messages ->
            published.add(messages)
            if (published.size == 1) {
                assertThat(messages.single().folder).isEqualTo("inbox")
                assertThat(apiBatches.flatten().count { it == "Email/query" }).isEqualTo(1)
            }
        }
        assertThat(published).hasSize(2)
        assertThat(published.last().single().folder).isEqualTo("sent")
        assertThat(result.messages).hasSize(2)
    }

    @Test fun `bulk JMAP read updates selected messages and leaves trash unchanged`() {
        queriedIds = mapOf("inbox" to listOf("m1","m2"),"trash" to listOf("trashed"))
        fun locator(id: String) = MessageLocator(account.view.id,"JMAP",1,1,id)
        val selected = listOf(locator("m1"),locator("m2"))
        val missing = locator("missing")
        val reports = mutableListOf<SeenBatch>()

        gateway.markRead(account,selected+missing+locator("trashed"),reports::add)

        assertThat(reports.flatMap { it.marked }).containsExactlyInAnyOrderElementsOf(selected)
        assertThat(reports.flatMap { it.missing }).containsExactly(missing)
        assertThat(gateway.messages(account,"inbox",10).none { it.unread }).isTrue()
        assertThat(gateway.messages(account,"trash",10).single().unread).isTrue()
    }

    @Test fun `no JMAP move or trash confirmation on missing state or inconsistent pagination`() {
        omitState = true
        val target = MessageLocator(account.view.id,"JMAP",1,1,"m1")
        assertThatThrownBy { gateway.trash(account,target) }.isInstanceOf(ApiException::class.java)
        omitState = false
        breakPage = true
        queriedIds = mapOf("trash" to (1..102).map { "m$it" })
        assertThatThrownBy { gateway.trashSnapshot(account) }.isInstanceOf(ApiException::class.java)
        assertThat(apiBatches.flatten()).doesNotContain("Email/set")
    }

    @Test fun `JMAP rebaseline rechecks cached archive outside inbox and sent`() {
        val original = gateway.messages(account,"INBOX",10).single()
        val archived = original.copy(folder="projects",folderRoles=mapOf("projects" to "custom"))
        cache.upsert(account,archived)
        queriedIds = emptyMap()
        destroyedIds.add("m1")
        val page = gateway.syncPage(account,100) {}
        assertThat(page.missingLocators).containsExactly(archived.id)
    }

    @Test fun `JMAP trash pages protect shared memberships and stop on concurrent change`() {
        queriedIds = mapOf("trash" to (1..103).map { "m$it" })
        mailboxIds = mapOf("sent" to true,"trash" to true)
        val preview = gateway.trashSnapshot(account)
        assertThat(preview.protectedCount).isOne()
        assertThat(preview.messages).hasSize(102)
        changeStateBeforeDestroy = true
        assertThatThrownBy { gateway.deleteTrash(account,preview.messages,false) }.isInstanceOf(ApiException::class.java)
        assertThat(destroyedIds).isEmpty()
        changeStateBeforeDestroy = false
        assertThat(gateway.deleteTrash(account,preview.messages,false)).hasSize(102)
        assertThat(destroyedIds).doesNotContain("m1")
    }

    @Test fun `JMAP wrong read identity and conflicting destroy receipts cannot purge the cache`() {
        val service = MailService(accounts,GatewayRegistry(listOf(gateway)),MessageIds(mapper),cache)
        mailboxIds = mapOf("trash" to true)
        queriedIds = mapOf("trash" to listOf("m1","m2"))
        val targets = service.inbox("owner",account.view.id,"trash",10).messages.map { it.id }
        wrongId = true
        assertThatThrownBy { service.permanentlyDelete("owner",targets.first()) }.isInstanceOf(ApiException::class.java)
        assertThat(destroyedIds).isEmpty()
        wrongId = false
        conflictingDelete = true
        assertThatThrownBy { service.permanentlyDelete("owner",targets.first()) }.isInstanceOf(ApiException::class.java)
        val result = service.batch("owner",BatchMailInput(listOf(targets.last()),BatchMailAction.PERMANENT_DELETE))
        assertThat(result.succeeded).isEmpty()
        assertThat(result.failed).hasSize(1)
        assertThat(cache.list("owner")).hasSize(2)
        assertThat(destroyedIds).containsExactly("m1","m2")
    }

    @Test fun `permanent JMAP deletion requires exclusive trash membership and unchanged state`() {
        val target = MessageLocator(account.view.id,"JMAP",1,1,"m1")
        val ids = MessageIds(mapper)
        assertThat(gateway.folders(account).filter { it.inTrash }.map { it.path }).containsExactly("trash")
        assertThatThrownBy { gateway.permanentlyDelete(account,target) }
            .isInstanceOf(ApiException::class.java).hasMessageContaining("仅在垃圾箱")
        mailboxIds = mapOf("inbox" to true,"trash" to true)
        assertThatThrownBy { gateway.permanentlyDelete(account,target) }
            .isInstanceOf(ApiException::class.java).hasMessageContaining("仅在垃圾箱")
        assertThat(apiBatches.flatten()).doesNotContain("Email/set")
        mailboxIds = mapOf("trash" to true)
        queriedIds = mapOf("trash" to listOf("m1","m2"))
        changeStateBeforeDestroy = true
        assertThatThrownBy { gateway.permanentlyDelete(account,target) }
            .isInstanceOf(ApiException::class.java).hasMessageContaining("邮箱内容已变化")
        assertThat(gateway.messages(account,"trash",10)).hasSize(2)

        changeStateBeforeDestroy = false
        gateway.permanentlyDelete(account,target)

        assertThat(destroyedIds).containsExactly("m1")
        assertThat(gateway.messages(account,"trash",10).map { ids.decode(it.id).remoteId }).containsExactly("m2")
    }
    @Test fun `foreign metadata URLs and oversized downloads are rejected before leaking authorization`() {
        apiOverride = "https://attacker.example/api"
        assertThatThrownBy { gateway.check(account) }.isInstanceOf(ApiException::class.java).hasMessageContaining("不同来源")
        apiOverride = null
        val locator = MessageLocator(account.view.id,"JMAP",1,1,"m1")
        downloadOverride = "http://attacker.example/{blobId}"
        assertThatThrownBy { gateway.attachment(account,locator,"3") }.isInstanceOf(ApiException::class.java).hasMessageContaining("不同来源")
        assertThat(downloadCount).isZero()
        downloadOverride = null; content = ByteArray(1025)
        assertThatThrownBy { gateway.attachment(account,locator,"3") }.isInstanceOf(ApiException::class.java).hasMessageContaining("大小限制")
    }
    @Test fun `attachment failures return before a stalled JMAP response body`() {
        val locator = MessageLocator(account.view.id,"JMAP",1,1,"m1")
        for ((status,expected) in listOf(403 to 422,200 to 413)) {
            val release = CountDownLatch(1)
            val path = "/slow-download/$status"
            downloadOverride = "$origin$path"
            server.createContext(path) { exchange ->
                try {
                    exchange.sendResponseHeaders(status,if (status == 200) 1025 else 16)
                    check(release.await(8,TimeUnit.SECONDS))
                } finally {
                    exchange.close()
                }
            }
            val result = CompletableFuture.supplyAsync {
                runCatching { gateway.attachment(account,locator,"3") }.exceptionOrNull()
            }
            try {
                val error = result.get(3,TimeUnit.SECONDS)
                assertThat(error).isInstanceOf(ApiException::class.java)
                assertThat((error as ApiException).status).isEqualTo(expected)
            } finally {
                release.countDown()
                result.get(5,TimeUnit.SECONDS)
            }
        }
    }
    @Test fun `bearer accounts do not bypass endpoint policy or credential reentry`() {
        service.save("owner",AccountInput("JMAP","alice@example.test",protocol=MailProtocol.JMAP,username="alice@example.test",
            authType=MailAuthType.OAUTH2,secret="fixture-token",jmapUrl="$origin/session"),account.view.id)
        assertThat(headers.last()).isEqualTo("Bearer fixture-token")
        assertThatThrownBy { service.save("owner",AccountInput("JMAP","alice@example.test",protocol=MailProtocol.JMAP,
            username="alice@example.test",jmapUrl="$origin/another"),account.view.id) }.isInstanceOf(ApiException::class.java)
        assertThatThrownBy { EndpointPolicy(properties.copy(allowInsecureMail=false)).jmapUrl("$origin/session") }.isInstanceOf(ApiException::class.java)
        assertThatThrownBy { EndpointPolicy(properties.copy(allowedJmapHosts=emptyList())).jmapUrl("$origin/session") }.isInstanceOf(ApiException::class.java)
        rejectUpdate = true
        assertThatThrownBy { gateway.setStarred(account,MessageLocator(account.view.id,"JMAP",1,1,"m1"),true) }.isInstanceOf(ApiException::class.java)
    }
    private fun input() = SendInput(UUID.randomUUID().toString(),account.view.id,"alice@example.test",listOf("friend@example.test"),
        bcc=listOf("private@example.test"),subject="test",bodyText="JMAP message",inReplyTo="<earlier@example.test>")
    @Test fun `submission persists a single accepted attempt and never replays the same request`() {
        val input = input()
        val result = send.send("owner",input)
        assertThat(result.status).isEqualTo("SENT"); assertThat(result.sentCopySaved).isTrue()
        assertThat(result.messageId).isEqualTo("<${input.requestId}@example.test>")
        assertThat(send.send("owner",input).status).isEqualTo("SENT")
        assertThat(submissionCount).isEqualTo(1)
    }
    @Test fun `a lost submission acknowledgement remains unknown and is never replayed`() {
        dropSubmission = true
        val input = input()
        assertThat(send.send("owner",input).status).isEqualTo("UNKNOWN")
        assertThat(send.send("owner",input).status).isEqualTo("UNKNOWN")
        assertThat(submissionCount).isEqualTo(1)
    }
    @Test fun `an explicit submission rejection is a definite failure`() {
        rejectSubmission = true
        assertThat(send.send("owner",input()).status).isEqualTo("FAILED")
        assertThat(submissionCount).isEqualTo(1)
    }
    @Test fun `history reads subject and attachment names without marking messages seen`() {
        val subject = gateway.history(account,HistoryQuery(account.view.id,keyword="JMAP test"))
        assertThat(subject.messages.single().subject).isEqualTo("JMAP test")
        assertThat(subject.cursor.values).containsOnly("")
        queriedIds = mapOf("inbox" to listOf("m1"),"sent" to listOf("m1"))
        mailboxIds = mapOf("inbox" to true,"sent" to true)
        fetchedIds.clear()
        val attachment = gateway.history(account,HistoryQuery(account.view.id,keyword="照片",attachmentName=true))
        assertThat(attachment.messages.single().attachmentNames).containsExactly("照片.png")
        assertThat(fetchedIds).containsExactly(listOf("m1"))
        assertThat(keywords).isEmpty()
        assertThat(downloadCount).isZero()
    }
    @Test fun `history batches queries and headers to provider limits and keeps independent folder cursors`() {
        val candidates = HISTORY_PAGE_SIZE+1
        val inbox = (1..candidates).map { "inbox-$it" }
        val sent = listOf(inbox.first()) + (2..candidates).map { "sent-$it" }
        queriedIds = mapOf("inbox" to inbox,"sent" to sent)
        maxObjectsInGet = 7
        val query = HistoryQuery(account.view.id,keyword="JMAP test")
        val codec = MessageIds(mapper)

        val first = gateway.history(account,query)

        val expected = (inbox.dropLast(1) + sent.dropLast(1)).distinct()
        assertThat(queryBatchSizes).containsExactly(2)
        assertThat(apiBatches.filter { "Email/get" in it }.map { it.size }).containsExactly(2,2,2,1)
        assertThat(fetchedIds).containsExactlyElementsOf(expected.chunked(maxObjectsInGet))
        assertThat(first.messages.map { codec.decode(it.id).remoteId }).containsExactlyElementsOf(expected)
        assertThat(first.cursor).containsExactlyEntriesOf(mapOf("inbox" to inbox[inbox.lastIndex-1],"sent" to sent[sent.lastIndex-1]))

        fetchedIds.clear()
        apiBatches.clear()
        val next = gateway.history(account,query.copy(cursor=first.cursor))
        assertThat(queryBatchSizes).containsExactly(2)
        assertThat(fetchedIds).containsExactly(listOf(inbox.last(),sent.last()))
        assertThat(next.messages.map { codec.decode(it.id).remoteId }).containsExactly(inbox.last(),sent.last())
        assertThat(next.cursor).containsExactlyEntriesOf(mapOf("inbox" to "","sent" to ""))

        apiBatches.clear()
        val sentOnly = gateway.history(account,query.copy(cursor=first.cursor + ("inbox" to "")))
        assertThat(queryBatchSizes).containsExactly(1)
        assertThat(sentOnly.messages.map { codec.decode(it.id).remoteId }).containsExactly(sent.last())
        assertThat(sentOnly.cursor).isEqualTo(next.cursor)
    }
    @Test fun `history splits read calls that exceed the provider request size together`() {
        val ids = (1..4).map { "long-${"a".repeat(140)}-$it" }
        queriedIds = mapOf("inbox" to ids)
        maxObjectsInGet = 2
        maxSizeRequest = 850

        val result = gateway.history(account,HistoryQuery(account.view.id,keyword="JMAP test",cursor=mapOf("sent" to "")))

        assertThat(apiBatches.filter { "Email/get" in it }).containsExactly(listOf("Email/get"),listOf("Email/get"))
        assertThat(fetchedIds).containsExactlyElementsOf(ids.chunked(2))
        val codec = MessageIds(mapper)
        assertThat(result.messages.map { codec.decode(it.id).remoteId }).containsExactlyElementsOf(ids)
    }
    @Test fun `attachment upload is scoped to the JMAP origin and submission stays single-shot`() {
        val file = OutboundAttachment("报告.txt",byteArrayOf(1,2,3))
        uploadOverride = "http://attacker.example/{accountId}"
        assertThat(send.send("owner",input(),listOf(file)).status).isEqualTo("FAILED")
        assertThat(submissionCount).isZero()
        assertThat(uploaded).isNull()
        uploadOverride = null
        val input = input()
        assertThat(send.send("owner",input,listOf(file)).status).isEqualTo("SENT")
        assertThat(uploaded).isEqualTo(file.bytes)
        assertThat(createdDraft!!.path("attachments")[0].path("blobId").asText()).isEqualTo("uploaded-blob")
        assertThat(createdDraft!!.path("attachments")[0].path("name").asText()).isEqualTo("报告.txt")
        assertThat(send.send("owner",input,listOf(file)).status).isEqualTo("SENT")
        assertThat(submissionCount).isEqualTo(1)
    }
    @Test fun `additive migration preserves old database records and legacy IMAP message identifiers`() {
        val ds = DriverManagerDataSource("jdbc:h2:mem:old_${UUID.randomUUID()};MODE=MySQL;DB_CLOSE_DELAY=-1","sa","")
        val old = JdbcTemplate(ds)
        old.execute("CREATE TABLE mail_account(id VARCHAR(36) PRIMARY KEY)")
        old.update("INSERT INTO mail_account(id) VALUES('keep-me')")
        AccountRepository(old,mapper); AccountRepository(old,mapper)
        assertThat(old.queryForObject("SELECT id FROM mail_account",String::class.java)).isEqualTo("keep-me")
        assertThat(old.queryForList("SELECT jmap_url FROM mail_account")).hasSize(1)
        val locator = MessageLocator("account","INBOX",3,8)
        val encoded = MessageIds(mapper).encode(locator)
        assertThat(String(Base64.getUrlDecoder().decode(encoded))).isEqualTo("""{"accountId":"account","folder":"INBOX","uidValidity":3,"uid":8}""")
    }
    @Test fun `SSE comment keepalive refreshes heartbeat without requiring a blank line`() {
        eventsUrl = "$origin/events?types={types}&closeafter={closeafter}&ping={ping}"
        eventsPayloadOverride = ": ping\n"
        var heartbeats = 0
        var changed = 0
        val supported = gateway.listen(account,
            ready={},
            changed={ changed++ },
            active={ true },
            register={},
            heartbeat={ heartbeats++ })
        assertThat(supported).isTrue()
        assertThat(heartbeats).isEqualTo(1)
        assertThat(changed).isZero()
    }
    @Test fun `bare JMAP origin auto-discovers well-known jmap on same origin and rejects cross-origin redirect`() {
        val bareAccount = StoredAccount(account.ownerId, account.view.copy(jmapUrl = origin), account.encryptedSecret)
        wellKnownRedirectTarget = "/session"
        val folders = gateway.folders(bareAccount)
        assertThat(folders.map { it.path }).contains("inbox", "sent", "drafts", "trash")

        // Cross-origin redirect from /.well-known/jmap must be rejected to protect credentials.
        wellKnownRedirectTarget = "http://evil.example/session"
        assertThatThrownBy { gateway.folders(bareAccount) }
            .isInstanceOf(ApiException::class.java)
            .hasMessageContaining("不同来源")
    }
}
