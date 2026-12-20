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

@SpringBootTest
@AutoConfigureMockMvc
class Sprint2TriageContactsBatchTest {
    companion object {
        private val dataDir = Files.createTempDirectory("mailisle-sprint2-")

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

    @Test fun `ContactClassifier distinguishes people from automated notifications`() {
        assertThat(ContactClassifier.classify("alice@company.com", "Lunch tomorrow?", false)).isEqualTo(ContactClassifier.PEOPLE)
        assertThat(ContactClassifier.classify("no-reply@github.com", "PR merged", false)).isEqualTo(ContactClassifier.NOTIFICATIONS)
        assertThat(ContactClassifier.classify("team@notifications.stripe.com", "Payout sent", false)).isEqualTo(ContactClassifier.NOTIFICATIONS)
        assertThat(ContactClassifier.classify("hello@bank.com", "您的登录验证码是 482910", false)).isEqualTo(ContactClassifier.NOTIFICATIONS)
        // Once the owner replies or writes to an address, treat it as PEOPLE.
        assertThat(ContactClassifier.classify("support@vendor.com", "Ticket #42", true)).isEqualTo(ContactClassifier.PEOPLE)
    }

    @Test fun `conversations triage, contacts autocomplete, and batch actions work end-to-end`() {
        val boxes = listOf(
            mapOf("id" to "mb-inbox", "name" to "Inbox", "role" to "inbox"),
            mapOf("id" to "mb-sent", "name" to "Sent", "role" to "sent"),
            mapOf("id" to "mb-drafts", "name" to "Drafts", "role" to "drafts"),
            mapOf("id" to "mb-trash", "name" to "Trash", "role" to "trash"),
            mapOf("id" to "mb-archive", "name" to "Archive", "role" to "archive"),
            mapOf("id" to "mb-junk", "name" to "Junk", "role" to "junk"),
            mapOf("id" to "mb-work", "name" to "Work", "role" to null),
        )
        val emails = linkedMapOf(
            "e-human" to mutableMapOf<String, Any?>(
                "id" to "e-human",
                "mailboxIds" to mutableMapOf("mb-inbox" to true),
                "keywords" to mutableMapOf<String, Boolean>(),
                "subject" to "Coffee this Friday?",
                "from" to listOf(mapOf("name" to "Alice Chen", "email" to "alice@studio.test")),
                "to" to listOf(mapOf("name" to "Me", "email" to "me@example.test")),
                "receivedAt" to "2026-12-10T10:00:00Z",
                "messageId" to listOf("human@studio.test"),
            ),
            "e-bot" to mutableMapOf<String, Any?>(
                "id" to "e-bot",
                "mailboxIds" to mutableMapOf("mb-inbox" to true),
                "keywords" to mutableMapOf<String, Boolean>(),
                "subject" to "您的验证码是 739104",
                "from" to listOf(mapOf("name" to "Security Bot", "email" to "noreply@alerts.service.test")),
                "to" to listOf(mapOf("name" to "Me", "email" to "me@example.test")),
                "receivedAt" to "2026-12-10T11:00:00Z",
                "messageId" to listOf("bot@alerts.service.test"),
            ),
        )

        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val port = server.address.port
        val baseUrl = "http://127.0.0.1:$port"
        server.createContext("/.well-known/jmap") { ex ->
            val body = mapper.writeValueAsBytes(
                mapOf(
                    "apiUrl" to "$baseUrl/jmap",
                    "downloadUrl" to "$baseUrl/download/{accountId}/{blobId}/{name}?type={type}",
                    "uploadUrl" to "$baseUrl/upload/{accountId}",
                    "accounts" to mapOf(
                        "acc1" to mapOf(
                            "name" to "me@example.test",
                            "isPersonal" to true,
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
                    "Identity/get" -> responses += listOf("Identity/get", mapOf("list" to listOf(mapOf("id" to "id-1", "email" to "me@example.test"))), cid)
                    "Mailbox/get" -> responses += listOf("Mailbox/get", mapOf("list" to boxes), cid)
                    "Email/query" -> {
                        val mb = args["filter"]?.get("inMailbox")?.asText()
                        val ids = emails.values.filter {
                            mb == null || (it["mailboxIds"] as Map<*, *>).containsKey(mb)
                        }.map { it["id"] as String }
                        responses += listOf("Email/query", mapOf("ids" to ids), cid)
                    }
                    "Email/get" -> {
                        val requested = args["ids"]?.map { it.asText() } ?: emails.keys.toList()
                        val list = requested.mapNotNull { emails[it] }
                        responses += listOf("Email/get", mapOf("state" to "v1","list" to list), cid)
                    }
                    "Email/set" -> {
                        check(args["ifInState"].asText() == "v1")
                        val updated = mutableMapOf<String, Any?>()
                        args["update"]?.properties()?.forEach { (id, patch) ->
                            val target = emails[id]
                            if (target != null) {
                                patch.properties().forEach { (k, v) ->
                                    if (k == "mailboxIds") {
                                        val next = mutableMapOf<String, Boolean>()
                                        v.properties().forEach { (mk, mv) -> if (mv.asBoolean()) next[mk] = true }
                                        target["mailboxIds"] = next
                                    } else if (k.startsWith("keywords/")) {
                                        val kw = k.removePrefix("keywords/")
                                        @Suppress("UNCHECKED_CAST")
                                        val keywords = target["keywords"] as MutableMap<String, Boolean>
                                        if (v.isNull) keywords.remove(kw) else keywords[kw] = v.asBoolean()
                                    }
                                }
                                updated[id] = null
                            }
                        }
                        responses += listOf("Email/set", mapOf("updated" to updated), cid)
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

            // Capabilities expose Sprint 2 flags
            val capsRes = mvc.perform(get("/api/v1/system/capabilities").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk).andReturn()
            val caps = mapper.readTree(capsRes.response.contentAsString)["data"]
            assertThat(caps["contacts"].asBoolean()).isTrue()
            assertThat(caps["smartTriage"].asBoolean()).isTrue()
            assertThat(caps["batchActions"].asBoolean()).isTrue()
            assertThat(caps["undoSend"].asBoolean()).isTrue()

            // Add JMAP account
            val accRes = mvc.perform(
                post("/api/v1/accounts")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(
                        mapper.writeValueAsString(
                            mapOf(
                                "name" to "Work JMAP",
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

            // Sync conversations & inspect triage categories
            mvc.perform(post("/api/v1/conversations/sync").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk)
            val convRes = mvc.perform(get("/api/v1/conversations").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk).andReturn()
            val conversations = mapper.readTree(convRes.response.contentAsString)["data"]
            val byEmail = conversations.associateBy { it["participants"][0]["email"].asText() }
            assertThat(byEmail["alice@studio.test"]!!["category"].asText()).isEqualTo("PEOPLE")
            assertThat(byEmail["noreply@alerts.service.test"]!!["category"].asText()).isEqualTo("NOTIFICATIONS")

            // Contacts autocomplete ranks PEOPLE before NOTIFICATIONS and supports query filtering
            val allContactsRes = mvc.perform(get("/api/v1/contacts").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk).andReturn()
            val allContacts = mapper.readTree(allContactsRes.response.contentAsString)["data"]
            assertThat(allContacts.size()).isEqualTo(2)
            assertThat(allContacts[0]["email"].asText()).isEqualTo("alice@studio.test")
            assertThat(allContacts[0]["category"].asText()).isEqualTo("PEOPLE")

            val filteredRes = mvc.perform(get("/api/v1/contacts?q=alice").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk).andReturn()
            val filtered = mapper.readTree(filteredRes.response.contentAsString)["data"]
            assertThat(filtered.size()).isEqualTo(1)
            assertThat(filtered[0]["name"].asText()).isEqualTo("Alice Chen")

            // Fetch inbox message IDs and test batch MARK_READ + ARCHIVE + partial failure reporting
            val inboxRes = mvc.perform(
                get("/api/v1/messages?accountId=$accountId&folder=mb-inbox").header("Authorization", "Bearer $token"),
            ).andExpect(status().isOk).andReturn()
            val msgs = mapper.readTree(inboxRes.response.contentAsString)["data"]["messages"]
            val msgIds = msgs.map { it["id"].asText() }
            assertThat(msgIds).hasSize(2)

            val readRes = mvc.perform(
                post("/api/v1/messages/batch")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(
                        mapper.writeValueAsString(
                            mapOf("ids" to listOf(msgIds[0], "invalid-locator"), "action" to "MARK_READ"),
                        ),
                    ),
            ).andExpect(status().isOk).andReturn()
            val readData = mapper.readTree(readRes.response.contentAsString)["data"]
            assertThat(readData["succeeded"].map { it.asText() }).containsExactly(msgIds[0])
            assertThat(readData["failed"].size()).isEqualTo(1)
            assertThat(readData["failed"][0]["id"].asText()).isEqualTo("invalid-locator")

            // Batch MOVE to Work folder
            val moveRes = mvc.perform(
                post("/api/v1/messages/batch")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(
                        mapper.writeValueAsString(
                            mapOf("ids" to msgIds, "action" to "MOVE", "folder" to "mb-work"),
                        ),
                    ),
            ).andExpect(status().isOk).andReturn()
            val moveData = mapper.readTree(moveRes.response.contentAsString)["data"]
            assertThat(moveData["succeeded"].map { it.asText() }).containsExactlyElementsOf(msgIds)
            assertThat(moveData["failed"].size()).isEqualTo(0)
            assertThat((emails["e-human"]!!["mailboxIds"] as Map<*, *>).keys).containsExactly("mb-work")
            assertThat((emails["e-bot"]!!["mailboxIds"] as Map<*, *>).keys).containsExactly("mb-work")

            val undo = moveData["undoToken"].asText()
            assertThat(moveData["undoCount"].asInt()).isEqualTo(2)
            mvc.perform(post("/api/v1/messages/undo/$undo").header("Authorization","Bearer $token"))
                .andExpect(status().isOk)
            assertThat((emails["e-human"]!!["mailboxIds"] as Map<*, *>).keys).containsExactly("mb-inbox")
            mvc.perform(post("/api/v1/messages/undo/$undo").header("Authorization","Bearer $token"))
                .andExpect(status().isConflict)
            // Reject MOVE without folder
            mvc.perform(
                post("/api/v1/messages/batch")
                    .header("Authorization", "Bearer $token")
                    .contentType(MediaType.APPLICATION_JSON)
                    .content(mapper.writeValueAsString(mapOf("ids" to msgIds, "action" to "MOVE"))),
            ).andExpect(status().isBadRequest)
        } finally {
            server.stop(0)
        }
    }
}
