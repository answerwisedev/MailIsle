package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import com.sun.net.httpserver.HttpServer
import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.http.MediaType
import org.springframework.test.context.DynamicPropertyRegistry
import org.springframework.test.context.DynamicPropertySource
import org.springframework.test.web.servlet.MockMvc
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*
import org.springframework.test.web.servlet.result.MockMvcResultMatchers.*
import java.net.InetSocketAddress
import java.nio.file.Files
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger

@SpringBootTest
@AutoConfigureMockMvc
class Wave1ProductivityFeaturesTest {
    companion object {
        private val dataDir = Files.createTempDirectory("mailisle-wave1-")

        @JvmStatic
        @DynamicPropertySource
        fun props(registry: DynamicPropertyRegistry) {
            registry.add("mailisle.data-directory") { dataDir.toAbsolutePath().toString() }
            registry.add("mailisle.allow-private-mail-hosts") { "true" }
            registry.add("mailisle.allow-insecure-mail") { "true" }
            registry.add("mailisle.allowed-jmap-hosts") { "127.0.0.1,localhost" }
        }
    }

    @Autowired lateinit var mvc: MockMvc
    @Autowired lateinit var mapper: ObjectMapper
    @Autowired lateinit var scheduledSendService: ScheduledSendService

    @Test fun `MailMetadataParser parses unsubscribe, auth results, and ICS calendar invites`() {
        val unsub = MailMetadataParser.parseUnsubscribe(
            "<mailto:unsub@news.test>, <https://news.test/unsub?id=42>",
            "List-Unsubscribe=One-Click",
        )
        assertThat(unsub).isNotNull
        assertThat(unsub!!.url).isEqualTo("https://news.test/unsub?id=42")
        assertThat(unsub.mailto).isEqualTo("mailto:unsub@news.test")
        assertThat(unsub.oneClick).isTrue()

        val auth = MailMetadataParser.parseAuthResults(
            listOf("mx.example.test; spf=pass smtp.mailfrom=news.test; dkim=pass header.d=news.test; dmarc=pass"),
        )
        assertThat(auth).isEqualTo(MailAuthStatus(spf = "pass", dkim = "pass", dmarc = "pass"))

        val ics = """
            BEGIN:VCALENDAR
            VERSION:2.0
            METHOD:REQUEST
            BEGIN:VEVENT
            UID:evt-123@example.test
            SUMMARY:MailIsle Architecture
             Review
            DTSTART;TZID=Asia/Shanghai:20261215T140000
            DTEND;TZID=Asia/Shanghai:20261215T150000
            LOCATION:Room 404
            ORGANIZER;CN="Alice Chen":mailto:alice@example.test
            DESCRIPTION:Discuss Q1\nroadmap\, bring notes.
            END:VEVENT
            END:VCALENDAR
        """.trimIndent()
        val invite = MailMetadataParser.parseCalendarInvite(ics)
        assertThat(invite).isNotNull
        assertThat(invite!!.summary).isEqualTo("MailIsle ArchitectureReview")
        assertThat(invite.start).isEqualTo("2026-12-15 14:00 Asia/Shanghai")
        assertThat(invite.end).isEqualTo("2026-12-15 15:00 Asia/Shanghai")
        assertThat(invite.location).isEqualTo("Room 404")
        assertThat(invite.organizer).isEqualTo("Alice Chen <alice@example.test>")
        assertThat(invite.method).isEqualTo("REQUEST")
        assertThat(invite.description).isEqualTo("Discuss Q1\nroadmap, bring notes.")
    }

    @Test fun `HTML compose, scheduled send, snooze, mute, unsubscribe, folders, and local search work end-to-end`() {
        val boxes = mutableListOf(
            mutableMapOf<String, Any?>("id" to "mb-inbox", "name" to "Inbox", "role" to "inbox"),
            mutableMapOf<String, Any?>("id" to "mb-sent", "name" to "Sent", "role" to "sent"),
            mutableMapOf<String, Any?>("id" to "mb-drafts", "name" to "Drafts", "role" to "drafts"),
            mutableMapOf<String, Any?>("id" to "mb-trash", "name" to "Trash", "role" to "trash"),
            mutableMapOf<String, Any?>("id" to "mb-archive", "name" to "Archive", "role" to "archive"),
            mutableMapOf<String, Any?>("id" to "mb-junk", "name" to "Junk", "role" to "junk"),
        )
        val submittedHtml = mutableListOf<String?>()
        val submissionCount = AtomicInteger(0)
        val unsubCalls = AtomicInteger(0)

        val icsBytes = """
            BEGIN:VCALENDAR
            METHOD:REQUEST
            BEGIN:VEVENT
            UID:sync-1@studio.test
            SUMMARY:Product Sync
            DTSTART:20261220T090000Z
            LOCATION:Zoom
            END:VEVENT
            END:VCALENDAR
        """.trimIndent().toByteArray(Charsets.UTF_8)

        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val port = server.address.port
        val baseUrl = "http://127.0.0.1:$port"

        val sampleEmail = mapOf(
            "id" to "e-invite",
            "mailboxIds" to mapOf("mb-inbox" to true),
            "keywords" to emptyMap<String, Boolean>(),
            "size" to 4096,
            "subject" to "Weekly Product Sync Invite",
            "from" to listOf(mapOf("name" to "Alice", "email" to "alice@studio.test")),
            "to" to listOf(mapOf("name" to "Me", "email" to "me@example.test")),
            "cc" to emptyList<Any>(),
            "receivedAt" to "2026-12-11T08:00:00Z",
            "messageId" to listOf("invite@studio.test"),
            "textBody" to listOf(mapOf("partId" to "t1")),
            "htmlBody" to emptyList<Any>(),
            "bodyValues" to mapOf("t1" to mapOf("value" to "See attached calendar invite for roadmap milestone.")),
            "bodyStructure" to mapOf(
                "type" to "multipart/mixed",
                "subParts" to listOf(
                    mapOf("partId" to "ics1", "blobId" to "blob-ics", "name" to "invite.ics", "type" to "text/calendar", "size" to icsBytes.size, "disposition" to "attachment"),
                ),
            ),
            "header:List-Unsubscribe" to " <$baseUrl/unsub-hook>",
            "header:List-Unsubscribe-Post:asText" to "List-Unsubscribe=One-Click",
            "header:Authentication-Results:asText" to "mx.test; spf=pass; dkim=pass; dmarc=pass",
        )

        server.createContext("/unsub-hook") { ex ->
            unsubCalls.incrementAndGet()
            ex.sendResponseHeaders(200, 0)
            ex.responseBody.close()
        }
        server.createContext("/download/acc1/blob-ics/invite.ics") { ex ->
            ex.responseHeaders.add("Content-Type", "text/calendar")
            ex.sendResponseHeaders(200, icsBytes.size.toLong())
            ex.responseBody.use { it.write(icsBytes) }
        }
        server.createContext("/.well-known/jmap") { ex ->
            val body = mapper.writeValueAsBytes(
                mapOf(
                    "apiUrl" to "$baseUrl/jmap",
                    "downloadUrl" to "$baseUrl/download/{accountId}/{blobId}/{name}?type={type}",
                    "uploadUrl" to "$baseUrl/upload/{accountId}",
                    "accounts" to mapOf(
                        "acc1" to mapOf(
                            "name" to "me@example.test",
                            "isReadOnly" to false,
                            "accountCapabilities" to mapOf(
                                "urn:ietf:params:jmap:mail" to emptyMap<String, Any>(),
                                "urn:ietf:params:jmap:submission" to emptyMap<String, Any>(),
                            ),
                        ),
                    ),
                    "primaryAccounts" to mapOf(
                        "urn:ietf:params:jmap:mail" to "acc1",
                        "urn:ietf:params:jmap:submission" to "acc1",
                    ),
                    "capabilities" to mapOf(
                        "urn:ietf:params:jmap:core" to emptyMap<String, Any>(),
                        "urn:ietf:params:jmap:mail" to emptyMap<String, Any>(),
                        "urn:ietf:params:jmap:submission" to emptyMap<String, Any>(),
                    ),
                ),
            )
            ex.responseHeaders.add("Content-Type", "application/json")
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }
        server.createContext("/jmap") { ex ->
            val req = mapper.readTree(ex.requestBody.readAllBytes())
            val responses = mutableListOf<List<Any>>()
            for (call in req["methodCalls"]) {
                val name = call[0].asText()
                val args = call[1]
                val cid = call[2].asText()
                when (name) {
                    "Identity/get" -> responses += listOf(name, mapOf("list" to listOf(mapOf("id" to "id-1", "email" to "me@example.test", "name" to "Me"))), cid)
                    "Mailbox/get" -> responses += listOf(name, mapOf("list" to boxes), cid)
                    "Mailbox/set" -> {
                        val created = mutableMapOf<String, Any>()
                        val destroyed = mutableListOf<String>()
                        args["create"]?.properties()?.forEach { (k, v) ->
                            val newId = "mb-custom-${boxes.size + 1}"
                            boxes += mutableMapOf("id" to newId, "name" to v["name"].asText(), "role" to null)
                            created[k] = mapOf("id" to newId)
                        }
                        args["destroy"]?.forEach { node ->
                            val targetId = node.asText()
                            if (boxes.removeIf { it["id"] == targetId }) destroyed += targetId
                        }
                        responses += listOf(name, mapOf("created" to created, "destroyed" to destroyed), cid)
                    }
                    "Email/query" -> {
                        val mb = args["filter"]?.get("inMailbox")?.asText()
                        val ids = if (mb == null || mb == "mb-inbox") listOf("e-invite") else emptyList()
                        responses += listOf(name, mapOf("ids" to ids), cid)
                    }
                    "Email/get" -> {
                        val props = args["properties"]?.map { it.asText() }.orEmpty()
                        if (props.any { it.equals("header:List-Unsubscribe:asText", ignoreCase = true) }) {
                            responses += listOf("error", mapOf("type" to "invalidArguments"), cid)
                        } else {
                            val requested = args["ids"]?.map { it.asText() } ?: listOf("e-invite")
                            val list = if ("e-invite" in requested) listOf(sampleEmail) else emptyList()
                            responses += listOf(name, mapOf("list" to list), cid)
                        }
                    }
                    "Email/set" -> {
                        val created = mutableMapOf<String, Any>()
                        args["create"]?.properties()?.forEach { (k, v) ->
                            submittedHtml += v.path("bodyValues").path("html").path("value").asText("").takeIf { it.isNotBlank() }
                            created[k] = mapOf("id" to "sent-${submissionCount.incrementAndGet()}")
                        }
                        responses += listOf(name, mapOf("created" to created), cid)
                    }
                    "EmailSubmission/set" -> {
                        responses += listOf(name, mapOf("created" to mapOf("submission" to mapOf("id" to "sub-1"))), cid)
                    }
                }
            }
            val body = mapper.writeValueAsBytes(mapOf("methodResponses" to responses))
            ex.responseHeaders.add("Content-Type", "application/json")
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }
        server.start()
        try {
            val setupToken = Files.readString(dataDir.resolve("setup-token")).trim()
            val setupRes = mvc.perform(
                post("/api/v1/auth/setup")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(mapper.writeValueAsString(mapOf("setupToken" to setupToken, "username" to "admin", "password" to "StrongPass123!"))),
            ).andExpect(status().isOk).andReturn()
            val token = mapper.readTree(setupRes.response.contentAsString)["data"]["token"].asText()

            val accRes = mvc.perform(
                post("/api/v1/accounts")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(
                        mapper.writeValueAsString(
                            mapOf(
                                "name" to "Work",
                                "email" to "me@example.test",
                                "providerId" to "jmap",
                                "protocol" to "JMAP",
                                "jmapUrl" to "$baseUrl/.well-known/jmap",
                                "username" to "me@example.test",
                                "authType" to "PASSWORD",
                                "secret" to "secret-token",
                                "verifyConnection" to true,
                            ),
                        ),
                    ),
            ).andExpect(status().isCreated).andReturn()
            val accountId = mapper.readTree(accRes.response.contentAsString)["data"]["id"].asText()

            // 1. Folder create + delete (and reject system folder deletion)
            val createdFolder = mvc.perform(
                post("/api/v1/accounts/$accountId/folders")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(mapper.writeValueAsString(mapOf("name" to "VIP Clients"))),
            ).andExpect(status().isCreated).andReturn()
            val customFolderPath = mapper.readTree(createdFolder.response.contentAsString)["data"]["path"].asText()
            assertThat(customFolderPath).startsWith("mb-custom-")

            mvc.perform(
                delete("/api/v1/accounts/$accountId/folders?path=mb-inbox")
                    .header("Authorization", "Bearer $token"),
            ).andExpect(status().isConflict)

            mvc.perform(
                delete("/api/v1/accounts/$accountId/folders?path=$customFolderPath")
                    .header("Authorization", "Bearer $token"),
            ).andExpect(status().isOk)

            // 2. Sync & verify detail metadata (calendarInvite, authStatus, unsubscribe) + unsubscribe execution
            mvc.perform(post("/api/v1/conversations/sync").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk)
            val inboxRes = mvc.perform(
                get("/api/v1/messages?accountId=$accountId&folder=mb-inbox").header("Authorization", "Bearer $token"),
            ).andExpect(status().isOk).andReturn()
            val msgId = mapper.readTree(inboxRes.response.contentAsString)["data"]["messages"][0]["id"].asText()

            val detailRes = mvc.perform(
                get("/api/v1/messages/$msgId").header("Authorization", "Bearer $token"),
            ).andExpect(status().isOk).andReturn()
            val detail = mapper.readTree(detailRes.response.contentAsString)["data"]
            assertThat(detail["calendarInvite"]["summary"].asText()).isEqualTo("Product Sync")
            assertThat(detail["authStatus"]["spf"].asText()).isEqualTo("pass")
            assertThat(detail["unsubscribe"]["url"].asText()).isEqualTo("$baseUrl/unsub-hook")

            // Unsubscribe endpoint returns URL fallback (since test URL is http:// not https:// for one-click)
            val unsubRes = mvc.perform(
                post("/api/v1/messages/$msgId/unsubscribe").header("Authorization", "Bearer $token"),
            ).andExpect(status().isOk).andReturn()
            assertThat(mapper.readTree(unsubRes.response.contentAsString)["data"]["target"].asText()).isEqualTo("$baseUrl/unsub-hook")

            // 3. Snooze & Mute conversation
            val convRes = mvc.perform(get("/api/v1/conversations").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk).andReturn()
            val convId = mapper.readTree(convRes.response.contentAsString)["data"][0]["id"].asText()
            val snoozeUntil = System.currentTimeMillis() + 3_600_000L

            mvc.perform(
                patch("/api/v1/conversations/$convId/snooze")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(mapper.writeValueAsString(mapOf("until" to snoozeUntil))),
            ).andExpect(status().isOk)
            mvc.perform(
                patch("/api/v1/conversations/$convId/mute")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(mapper.writeValueAsString(mapOf("muted" to true))),
            ).andExpect(status().isOk)

            val updatedConvs = mapper.readTree(
                mvc.perform(get("/api/v1/conversations").header("Authorization", "Bearer $token"))
                    .andExpect(status().isOk).andReturn().response.contentAsString,
            )["data"]
            assertThat(updatedConvs[0]["snoozedUntil"].asLong()).isEqualTo(snoozeUntil)
            assertThat(updatedConvs[0]["muted"].asBoolean()).isTrue()

            // 4. Local full-text search with operator
            val searchRes = mvc.perform(
                get("/api/v1/messages/search?q=from:alice Product").header("Authorization", "Bearer $token"),
            ).andExpect(status().isOk).andReturn()
            val hits = mapper.readTree(searchRes.response.contentAsString)["data"]
            assertThat(hits.size()).isEqualTo(1)
            assertThat(hits[0]["subject"].asText()).isEqualTo("Weekly Product Sync Invite")

            // 5. HTML Compose send (strips script tag cleanly)
            mvc.perform(
                post("/api/v1/send")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(
                        mapper.writeValueAsString(
                            mapOf(
                                "requestId" to UUID.randomUUID().toString(),
                                "accountId" to accountId,
                                "from" to "me@example.test",
                                "to" to listOf("alice@studio.test"),
                                "subject" to "Rich HTML Hello",
                                "bodyText" to "Hello bold world",
                                "bodyHtml" to "<p>Hello <strong>bold</strong> world</p><script>alert(1)</script>",
                            ),
                        ),
                    ),
            ).andExpect(status().isOk)
            assertThat(submittedHtml.last()).contains("<strong")
            assertThat(submittedHtml.last()).contains("bold")
            assertThat(submittedHtml.last()).doesNotContain("<script")

            // 6. Scheduled Send: schedule -> list -> due execution -> cancel another
            val dueSendAt = System.currentTimeMillis() + 60_000L
            val schedRes = mvc.perform(
                post("/api/v1/scheduled-sends")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(
                        mapper.writeValueAsString(
                            mapOf(
                                "sendAt" to dueSendAt,
                                "message" to mapOf(
                                    "requestId" to UUID.randomUUID().toString(),
                                    "accountId" to accountId,
                                    "from" to "me@example.test",
                                    "to" to listOf("alice@studio.test"),
                                    "subject" to "Scheduled Note",
                                    "bodyText" to "Delivered later",
                                ),
                            ),
                        ),
                    ),
            ).andExpect(status().isCreated).andReturn()
            val schedId = mapper.readTree(schedRes.response.contentAsString)["data"]["id"].asText()

            val listSched = mapper.readTree(
                mvc.perform(get("/api/v1/scheduled-sends").header("Authorization", "Bearer $token"))
                    .andExpect(status().isOk).andReturn().response.contentAsString,
            )["data"]
            assertThat(listSched.size()).isEqualTo(1)
            assertThat(listSched[0]["id"].asText()).isEqualTo(schedId)

            val processed = scheduledSendService.processDueAt(dueSendAt + 1_000L)
            assertThat(processed).isEqualTo(1)
            assertThat(submissionCount.get()).isEqualTo(2)

            // Cancelling an already-sent scheduled item returns 409
            mvc.perform(delete("/api/v1/scheduled-sends/$schedId").header("Authorization", "Bearer $token"))
                .andExpect(status().isConflict)

            // Scheduling and cancelling before due time succeeds
            val sched2Res = mvc.perform(
                post("/api/v1/scheduled-sends")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(
                        mapper.writeValueAsString(
                            mapOf(
                                "sendAt" to (System.currentTimeMillis() + 120_000L),
                                "message" to mapOf(
                                    "requestId" to UUID.randomUUID().toString(),
                                    "accountId" to accountId,
                                    "from" to "me@example.test",
                                    "to" to listOf("alice@studio.test"),
                                    "subject" to "Will Cancel",
                                    "bodyText" to "Cancel me",
                                ),
                            ),
                        ),
                    ),
            ).andExpect(status().isCreated).andReturn()
            val sched2Id = mapper.readTree(sched2Res.response.contentAsString)["data"]["id"].asText()
            mvc.perform(delete("/api/v1/scheduled-sends/$sched2Id").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk)
        } finally {
            server.stop(0)
        }
    }
}
