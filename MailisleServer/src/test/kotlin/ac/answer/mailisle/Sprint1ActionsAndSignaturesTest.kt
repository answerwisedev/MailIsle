package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import com.sun.net.httpserver.HttpServer
import jakarta.mail.Flags
import jakarta.mail.Folder
import jakarta.mail.Message
import org.assertj.core.api.Assertions.assertThat
import org.assertj.core.api.Assertions.assertThatThrownBy
import org.eclipse.angus.mail.imap.IMAPFolder
import org.junit.jupiter.api.Test
import org.mockito.Mockito.*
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
class Sprint1ActionsAndSignaturesTest {
    companion object {
        private val dataDir = Files.createTempDirectory("mailisle-sprint1-")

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

    @Test fun `moveMessageSafely uses IMAP MOVE when supported`() {
        val source = mock(IMAPFolder::class.java)
        val target = mock(Folder::class.java)
        val message = mock(Message::class.java)
        moveMessageSafely(source, target, message, move = true, uidPlus = false, targetLabel = "归档文件夹")
        verify(source).moveMessages(arrayOf(message), target)
        verify(source, never()).expunge()
    }

    @Test fun `JMAP archive, spam, move, folder roles, and account signatures work end-to-end`() {
        val boxes = mutableListOf(
            mapOf("id" to "mb-inbox", "name" to "Inbox", "role" to "inbox"),
            mapOf("id" to "mb-sent", "name" to "Sent", "role" to "sent"),
            mapOf("id" to "mb-drafts", "name" to "Drafts", "role" to "drafts"),
            mapOf("id" to "mb-trash", "name" to "Trash", "role" to "trash"),
            mapOf("id" to "mb-archive", "name" to "Archive", "role" to "archive"),
            mapOf("id" to "mb-junk", "name" to "Junk", "role" to "junk"),
            mapOf("id" to "mb-work", "name" to "Work", "role" to null),
        )
        val emailMailboxes = mutableMapOf("msg-1" to mutableMapOf("mb-inbox" to true))
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val port = server.address.port
        val baseUrl = "http://127.0.0.1:$port"

        server.createContext("/.well-known/jmap") { ex ->
            val body = mapper.writeValueAsBytes(mapOf(
                "capabilities" to mapOf(
                    "urn:ietf:params:jmap:core" to emptyMap<String, Any>(),
                    "urn:ietf:params:jmap:mail" to emptyMap<String, Any>(),
                    "urn:ietf:params:jmap:submission" to emptyMap<String, Any>(),
                ),
                "accounts" to mapOf("acc-1" to mapOf(
                    "name" to "me@jmap.test",
                    "isReadOnly" to false,
                    "accountCapabilities" to mapOf(
                        "urn:ietf:params:jmap:mail" to emptyMap<String, Any>(),
                        "urn:ietf:params:jmap:submission" to emptyMap<String, Any>(),
                    ),
                )),
                "primaryAccounts" to mapOf(
                    "urn:ietf:params:jmap:mail" to "acc-1",
                    "urn:ietf:params:jmap:submission" to "acc-1",
                ),
                "apiUrl" to "$baseUrl/jmap/api",
                "downloadUrl" to "$baseUrl/jmap/download/{accountId}/{blobId}/{name}?type={type}",
                "uploadUrl" to "$baseUrl/jmap/upload/{accountId}",
            ))
            ex.responseHeaders.add("Content-Type", "application/json")
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }

        server.createContext("/jmap/api") { ex ->
            val req = mapper.readTree(ex.requestBody.readAllBytes())
            val responses = mutableListOf<List<Any>>()
            for (call in req.path("methodCalls")) {
                val method = call.get(0).asText()
                val args = call.get(1)
                val callId = call.get(2).asText()
                when (method) {
                    "Identity/get" -> responses.add(listOf(method, mapOf("list" to listOf(mapOf("id" to "id-1", "email" to "me@jmap.test"))), callId))
                    "Mailbox/get" -> responses.add(listOf(method, mapOf("list" to boxes), callId))
                    "Email/query" -> {
                        val inBox = args.path("filter").path("inMailbox").asText("")
                        val matched = emailMailboxes.filter { (_, m) -> inBox.isBlank() || m[inBox] == true }.keys.toList()
                        responses.add(listOf(method, mapOf("ids" to matched), callId))
                    }
                    "Email/get" -> {
                        val ids = args.path("ids").map { it.asText() }
                        val list = ids.mapNotNull { id ->
                            emailMailboxes[id]?.let { mbs ->
                                mapOf(
                                    "id" to id,
                                    "mailboxIds" to mbs,
                                    "keywords" to emptyMap<String, Boolean>(),
                                    "subject" to "Sprint 1 Move Test",
                                    "from" to listOf(mapOf("name" to "Alice", "email" to "alice@example.test")),
                                    "to" to listOf(mapOf("name" to "Me", "email" to "me@jmap.test")),
                                    "cc" to emptyList<Any>(),
                                    "receivedAt" to "2026-12-11T00:00:00Z",
                                    "messageId" to listOf("<m1@example.test>"),
                                )
                            }
                        }
                        responses.add(listOf(method, mapOf("list" to list,"state" to "current"), callId))
                    }
                    "Email/set" -> {
                        check(args.path("ifInState").asText() == "current")
                        val update = args.path("update")
                        for ((id, patch) in update.properties()) {
                            val newMbs = mutableMapOf<String, Boolean>()
                            for ((k, v) in patch.path("mailboxIds").properties()) newMbs[k] = v.asBoolean()
                            if (newMbs.isNotEmpty()) emailMailboxes[id] = newMbs
                        }
                        responses.add(listOf(method, mapOf("updated" to mapOf("msg-1" to null)), callId))
                    }
                    else -> responses.add(listOf(method, emptyMap<String, Any>(), callId))
                }
            }
            val out = mapper.writeValueAsBytes(mapOf("methodResponses" to responses))
            ex.responseHeaders.add("Content-Type", "application/json")
            ex.sendResponseHeaders(200, out.size.toLong())
            ex.responseBody.use { it.write(out) }
        }
        server.start()

        try {
            val setupToken = Files.readString(dataDir.resolve("setup-token")).trim()
            val setupRes = mvc.perform(post("/api/v1/auth/setup")
                .contentType(MediaType.APPLICATION_JSON)
                .content(mapper.writeValueAsString(mapOf("username" to "admin", "password" to "secret123", "setupToken" to setupToken))))
                .andExpect(status().isOk)
                .andReturn().response.contentAsString
            val token = mapper.readTree(setupRes).path("data").path("token").asText()

            // Verify capabilities advertise Sprint 1 features
            mvc.perform(get("/api/v1/system/capabilities").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk)
                .andExpect(jsonPath("$.data.archive").value(true))
                .andExpect(jsonPath("$.data.spam").value(true))
                .andExpect(jsonPath("$.data.moveFolder").value(true))
                .andExpect(jsonPath("$.data.signatures").value(true))

            // Create JMAP account with primary signature and alias signature
            val accRes = mvc.perform(post("/api/v1/accounts")
                .header("Authorization", "Bearer $token")
                .contentType(MediaType.APPLICATION_JSON)
                .content(mapper.writeValueAsString(mapOf(
                    "name" to "Work JMAP",
                    "email" to "me@jmap.test",
                    "providerId" to "jmap",
                    "protocol" to "JMAP",
                    "jmapUrl" to "$baseUrl/.well-known/jmap",
                    "username" to "me@jmap.test",
                    "authType" to "PASSWORD",
                    "secret" to "jmap-secret",
                    "signature" to "Best regards,\nAnswer",
                    "identities" to listOf(mapOf("email" to "alias@jmap.test", "name" to "Alias", "signature" to "Cheers,\nAlias")),
                    "verifyConnection" to true,
                ))))
                .andExpect(status().isCreated)
                .andExpect(jsonPath("$.data.signature").value("Best regards,\nAnswer"))
                .andExpect(jsonPath("$.data.identities[0].signature").value("Best regards,\nAnswer"))
                .andExpect(jsonPath("$.data.identities[1].signature").value("Cheers,\nAlias"))
                .andReturn().response.contentAsString
            val accountId = mapper.readTree(accRes).path("data").path("id").asText()

            // Verify signature persisted on reload
            mvc.perform(get("/api/v1/accounts").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk)
                .andExpect(jsonPath("$.data[0].signature").value("Best regards,\nAnswer"))

            // Verify folders include role metadata
            val foldersRes = mvc.perform(get("/api/v1/accounts/$accountId/folders").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk)
                .andReturn().response.contentAsString
            val folderRoles = mapper.readTree(foldersRes).path("data").associate { it.path("id").asText(it.path("path").asText()) to it.path("role").asText("") }
            assertThat(folderRoles["mb-archive"]).isEqualTo("archive")
            assertThat(folderRoles["mb-junk"]).isEqualTo("junk")
            assertThat(folderRoles["mb-trash"]).isEqualTo("trash")

            // Read INBOX message id
            val inboxRes = mvc.perform(get("/api/v1/messages?accountId=$accountId&folder=INBOX").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk)
                .andReturn().response.contentAsString
            val msgId = mapper.readTree(inboxRes).path("data").path("messages").get(0).path("id").asText()

            // An independent project membership must survive removing the inbox label.
            emailMailboxes.getValue("msg-1")["mb-work"] = true
            // Archive message
            mvc.perform(post("/api/v1/messages/$msgId/archive").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk)
                .andExpect(jsonPath("$.data").value(true))
            assertThat(emailMailboxes["msg-1"]).containsExactlyInAnyOrderEntriesOf(mapOf("mb-work" to true,"mb-archive" to true))
            mvc.perform(get("/api/v1/messages/search?q=Sprint").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk).andExpect(jsonPath("$.data[0].id").value(msgId))
                .andExpect(jsonPath("$.data[0].folder").value("mb-archive"))

            // Mark spam
            mvc.perform(post("/api/v1/messages/$msgId/spam").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk)
            assertThat(emailMailboxes["msg-1"]).containsExactlyEntriesOf(mapOf("mb-junk" to true))

            // Move to custom folder Work
            mvc.perform(post("/api/v1/messages/$msgId/move")
                .header("Authorization", "Bearer $token")
                .contentType(MediaType.APPLICATION_JSON)
                .content(mapper.writeValueAsString(mapOf("folder" to "mb-work"))))
                .andExpect(status().isOk)
            assertThat(emailMailboxes["msg-1"]).containsExactlyEntriesOf(mapOf("mb-work" to true))

            // Move to trash via /messages/{id}/trash
            mvc.perform(post("/api/v1/messages/$msgId/trash").header("Authorization", "Bearer $token"))
                .andExpect(status().isOk)
            assertThat(emailMailboxes["msg-1"]).containsExactlyEntriesOf(mapOf("mb-trash" to true))
        } finally {
            server.stop(0)
        }
    }
}
