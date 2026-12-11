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

@SpringBootTest
@AutoConfigureMockMvc
class WaveAFlagshipServerTest {
    companion object {
        private val dataDir = Files.createTempDirectory("mailisle-wavea-")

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

    @Test fun `RFC 5546 RSVP, raw eml export, labels, automation rules, and templates work end-to-end`() {
        val boxes = listOf(
            mapOf("id" to "mb-inbox", "name" to "Inbox", "role" to "inbox"),
            mapOf("id" to "mb-sent", "name" to "Sent", "role" to "sent"),
            mapOf("id" to "mb-drafts", "name" to "Drafts", "role" to "drafts"),
            mapOf("id" to "mb-trash", "name" to "Trash", "role" to "trash"),
            mapOf("id" to "mb-archive", "name" to "Archive", "role" to "archive"),
        )
        val rawEml = "From: Alice <alice@studio.test>\r\nTo: Me <me@example.test>\r\nSubject: Q1 Architecture Review\r\n\r\nHello raw world.\r\n"
            .toByteArray(Charsets.UTF_8)
        val icsBytes = """
            BEGIN:VCALENDAR
            METHOD:REQUEST
            BEGIN:VEVENT
            UID:sync-rsvp@studio.test
            SUMMARY:Q1 Architecture Review
            DTSTART:20261221T100000Z
            ORGANIZER;CN="Alice":mailto:alice@studio.test
            END:VEVENT
            END:VCALENDAR
        """.trimIndent().toByteArray(Charsets.UTF_8)
        val uploadedBlobs = mutableListOf<String>()
        val keywords = mutableMapOf<String, Boolean>()

        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val port = server.address.port
        val baseUrl = "http://127.0.0.1:$port"

        val emailObj = mapOf(
            "id" to "e-1",
            "blobId" to "blob-raw-1",
            "mailboxIds" to mapOf("mb-inbox" to true),
            "keywords" to keywords,
            "size" to rawEml.size,
            "subject" to "Q1 Architecture Review",
            "from" to listOf(mapOf("name" to "Alice", "email" to "alice@studio.test")),
            "to" to listOf(mapOf("name" to "Me", "email" to "me@example.test")),
            "cc" to emptyList<Any>(),
            "receivedAt" to "2026-12-11T09:00:00Z",
            "messageId" to listOf("rev@studio.test"),
            "textBody" to listOf(mapOf("partId" to "t1")),
            "htmlBody" to emptyList<Any>(),
            "bodyValues" to mapOf("t1" to mapOf("value" to "Please review Q1 architecture.")),
            "bodyStructure" to mapOf(
                "type" to "multipart/mixed",
                "subParts" to listOf(
                    mapOf("partId" to "ics1", "blobId" to "blob-ics-1", "name" to "invite.ics", "type" to "text/calendar", "size" to icsBytes.size, "disposition" to "attachment"),
                ),
            ),
        )

        server.createContext("/download/acc1/blob-raw-1/") { ex ->
            ex.responseHeaders.add("Content-Type", "message/rfc822")
            ex.sendResponseHeaders(200, rawEml.size.toLong())
            ex.responseBody.use { it.write(rawEml) }
        }
        server.createContext("/download/acc1/blob-ics-1/") { ex ->
            ex.responseHeaders.add("Content-Type", "text/calendar")
            ex.sendResponseHeaders(200, icsBytes.size.toLong())
            ex.responseBody.use { it.write(icsBytes) }
        }
        server.createContext("/upload/acc1") { ex ->
            val raw = ex.requestBody.readAllBytes()
            uploadedBlobs += raw.toString(Charsets.UTF_8)
            val body = mapper.writeValueAsBytes(mapOf("accountId" to "acc1", "blobId" to "uploaded-${uploadedBlobs.size}", "type" to "text/calendar", "size" to raw.size))
            ex.responseHeaders.add("Content-Type", "application/json")
            ex.sendResponseHeaders(201, body.size.toLong())
            ex.responseBody.use { it.write(body) }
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
                    "Email/query" -> {
                        val mb = args["filter"]?.get("inMailbox")?.asText()
                        responses += listOf(name, mapOf("ids" to if (mb == null || mb == "mb-inbox") listOf("e-1") else emptyList<String>()), cid)
                    }
                    "Email/get" -> responses += listOf(name, mapOf("list" to listOf(emailObj)), cid)
                    "Email/set" -> {
                        val created = mutableMapOf<String, Any>()
                        args["create"]?.properties()?.forEach { (k, _) -> created[k] = mapOf("id" to "sent-rsvp-1") }
                        val updated = mutableMapOf<String, Any?>()
                        args["update"]?.properties()?.forEach { (id, patch) ->
                            patch.properties().forEach { (pk, pv) ->
                                if (pk.startsWith("keywords/")) {
                                    val kw = pk.removePrefix("keywords/")
                                    if (pv.isNull) keywords.remove(kw) else keywords[kw] = pv.asBoolean()
                                }
                            }
                            updated[id] = null
                        }
                        responses += listOf(name, mapOf("created" to created, "updated" to updated), cid)
                    }
                    "EmailSubmission/set" -> responses += listOf(name, mapOf("created" to mapOf("submission" to mapOf("id" to "sub-rsvp-1"))), cid)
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

            mvc.perform(post("/api/v1/conversations/sync").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk)
            val inboxRes = mvc.perform(
                get("/api/v1/messages?accountId=$accountId&folder=mb-inbox").header("Authorization", "Bearer $token"),
            ).andExpect(status().isOk).andReturn()
            val msgId = mapper.readTree(inboxRes.response.contentAsString)["data"]["messages"][0]["id"].asText()

            // 1. Raw .eml export & inline headers
            val rawRes = mvc.perform(get("/api/v1/messages/$msgId/raw").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk).andReturn()
            assertThat(rawRes.response.contentAsString).contains("Subject: Q1 Architecture Review")
            assertThat(rawRes.response.getHeader("Content-Disposition")).contains(".eml")

            // 2. Real RFC 5546 Calendar RSVP (uploads METHOD:REPLY .ics with PARTSTAT=ACCEPTED)
            mvc.perform(
                post("/api/v1/messages/$msgId/rsvp")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(
                        mapper.writeValueAsString(
                            mapOf(
                                "status" to "ACCEPTED",
                                "comment" to "See you there!",
                                "requestId" to UUID.randomUUID().toString(),
                            ),
                        ),
                    ),
            ).andExpect(status().isOk)
            assertThat(uploadedBlobs).hasSize(1)
            assertThat(uploadedBlobs[0]).contains("METHOD:REPLY")
            assertThat(uploadedBlobs[0]).contains("UID:sync-rsvp@studio.test")
            assertThat(uploadedBlobs[0]).contains("PARTSTAT=ACCEPTED")

            // 3. Labels CRUD & message tagging
            val labelRes = mvc.perform(
                post("/api/v1/labels")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(mapper.writeValueAsString(mapOf("name" to "待办", "color" to "#a84b34"))),
            ).andExpect(status().isCreated).andReturn()
            val labelId = mapper.readTree(labelRes.response.contentAsString)["data"]["id"].asText()

            mvc.perform(
                put("/api/v1/messages/$msgId/labels")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(mapper.writeValueAsString(mapOf("labelIds" to listOf(labelId)))),
            ).andExpect(status().isOk)

            val assignments = mapper.readTree(
                mvc.perform(get("/api/v1/labels/assignments").header("Authorization", "Bearer $token"))
                    .andExpect(status().isOk).andReturn().response.contentAsString,
            )["data"]
            assertThat(assignments[msgId][0].asText()).isEqualTo(labelId)

            val taggedMsgs = mapper.readTree(
                mvc.perform(get("/api/v1/labels/$labelId/messages").header("Authorization", "Bearer $token"))
                    .andExpect(status().isOk).andReturn().response.contentAsString,
            )["data"]
            assertThat(taggedMsgs.size()).isEqualTo(1)

            // 4. Automation Rule: match from alice -> mark read + attach label
            val ruleRes = mvc.perform(
                post("/api/v1/rules")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(
                        mapper.writeValueAsString(
                            mapOf(
                                "name" to "Auto-read Alice",
                                "matchFrom" to "alice@studio.test",
                                "actionMarkRead" to true,
                                "actionLabelId" to labelId,
                            ),
                        ),
                    ),
            ).andExpect(status().isCreated).andReturn()
            val ruleId = mapper.readTree(ruleRes.response.contentAsString)["data"]["id"].asText()

            val runRes = mapper.readTree(
                mvc.perform(post("/api/v1/rules/run").header("Authorization", "Bearer $token"))
                    .andExpect(status().isOk).andReturn().response.contentAsString,
            )["data"]
            assertThat(runRes["matched"].asInt()).isEqualTo(1)
            assertThat(runRes["applied"].asInt()).isEqualTo(1)
            assertThat(keywords["\$seen"]).isTrue()

            mvc.perform(delete("/api/v1/rules/$ruleId").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk)

            // 5. Templates CRUD
            val tplRes = mvc.perform(
                post("/api/v1/templates")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(
                        mapper.writeValueAsString(
                            mapOf(
                                "name" to "收到确认",
                                "shortcut" to "/ack",
                                "subject" to "收到，感谢",
                                "bodyText" to "您好，邮件已收到，我将尽快处理并回复。",
                            ),
                        ),
                    ),
            ).andExpect(status().isCreated).andReturn()
            val tplId = mapper.readTree(tplRes.response.contentAsString)["data"]["id"].asText()
            assertThat(mapper.readTree(tplRes.response.contentAsString)["data"]["shortcut"].asText()).isEqualTo("ack")

            mvc.perform(delete("/api/v1/templates/$tplId").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk)

            // 6. Contact history lookup (cross-mailbox sent + received + sameSubject matching)
            val historyRes = mapper.readTree(
                mvc.perform(
                    get("/api/v1/contacts/history")
                        .param("email", "alice@studio.test")
                        .param("subject", "Re: Q1 Architecture Review")
                        .header("Authorization", "Bearer $token"),
                ).andExpect(status().isOk).andReturn().response.contentAsString,
            )["data"]
            assertThat(historyRes["email"].asText()).isEqualTo("alice@studio.test")
            assertThat(historyRes["entries"].size()).isGreaterThanOrEqualTo(1)
            assertThat(historyRes["entries"].any { it["sameSubject"].asBoolean() }).isTrue()

            // 7. Media proxy blocks SSRF loopback & metadata targets, and unknown routes return 404
            mvc.perform(
                get("/api/v1/media/proxy")
                    .param("url", "http://127.0.0.1:$port/secret")
                    .header("Authorization", "Bearer $token"),
            ).andExpect(status().isForbidden)
            mvc.perform(
                get("/api/v1/media/proxy")
                    .param("url", "http://169.254.169.254/latest/meta-data/")
                    .header("Authorization", "Bearer $token"),
            ).andExpect(status().isForbidden)
            mvc.perform(
                get("/api/v1/nonexistent-endpoint")
                    .header("Authorization", "Bearer $token"),
            ).andExpect(status().isNotFound)

            // 8. Cache-first inbox & detail endpoints serve persisted cache and reflect seen flag mutations
            val cachedInboxRes = mapper.readTree(
                mvc.perform(
                    get("/api/v1/messages")
                        .param("cached", "true")
                        .header("Authorization", "Bearer $token"),
                ).andExpect(status().isOk).andReturn().response.contentAsByteArray,
            )["data"]
            assertThat(cachedInboxRes["messages"].size()).isGreaterThanOrEqualTo(1)
            val cachedMsgId = cachedInboxRes["messages"][0]["id"].asText()

            val detailRes = mapper.readTree(
                mvc.perform(
                    get("/api/v1/messages/$cachedMsgId")
                        .param("cached", "true")
                        .header("Authorization", "Bearer $token"),
                ).andExpect(status().isOk).andReturn().response.contentAsByteArray,
            )["data"]
            assertThat(detailRes["summary"]["id"].asText()).isEqualTo(cachedMsgId)
            // Second cached detail read hits DB cache cleanly
            mvc.perform(
                get("/api/v1/messages/$cachedMsgId")
                    .param("cached", "true")
                    .header("Authorization", "Bearer $token"),
            ).andExpect(status().isOk)

            // Marking seen updates the cached inbox flag immediately
            mvc.perform(
                patch("/api/v1/messages/$cachedMsgId/seen")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content("""{"seen":true}"""),
            ).andExpect(status().isOk)
            val afterSeenRes = mapper.readTree(
                mvc.perform(
                    get("/api/v1/messages")
                        .param("cached", "true")
                        .header("Authorization", "Bearer $token"),
                ).andExpect(status().isOk).andReturn().response.contentAsByteArray,
            )["data"]
            val updatedRow = afterSeenRes["messages"].first { it["id"].asText() == cachedMsgId }
            assertThat(updatedRow["unread"].asBoolean()).isFalse()
        } finally {
            server.stop(0)
        }
    }
}
