package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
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
import java.nio.file.Files

@SpringBootTest
@AutoConfigureMockMvc
class McpServerTest {
    companion object {
        private val dataDir = Files.createTempDirectory("mailisle-mcp-test-")

        @JvmStatic
        @DynamicPropertySource
        fun props(registry: DynamicPropertyRegistry) {
            registry.add("mailisle.data-directory") { dataDir.toAbsolutePath().toString() }
            registry.add("mailisle.allow-registration") { "true" }
            registry.add("mailisle.background-sync-seconds") { "0" }
            registry.add("mailisle.body-prewarm-count") { "0" }
        }
    }

    @Autowired lateinit var mvc: MockMvc
    @Autowired lateinit var mapper: ObjectMapper

    private fun registerSession(username: String): String {
        val body = mvc.perform(
            post("/api/v1/auth/register")
                .contentType(MediaType.APPLICATION_JSON)
                .content(mapper.writeValueAsString(mapOf("username" to username, "password" to "StrongPass123!"))),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        return mapper.readTree(body).path("data").path("token").asText()
    }

    @Test
    fun `API token lifecycle, scope isolation, and MCP initialize + tools work end-to-end`() {
        val sessionToken = registerSession("mcp_user_1")

        // 1. Create a read+draft API token (no triage, no send).
        val createRes = mvc.perform(
            post("/api/v1/api-tokens")
                .header("Authorization", "Bearer $sessionToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content(mapper.writeValueAsString(mapOf("name" to "Claude Desktop", "scopes" to listOf("read", "draft")))),
        ).andExpect(status().isCreated).andReturn().response.contentAsString
        val created = mapper.readTree(createRes).path("data")
        val tokenId = created.path("token").path("id").asText()
        val plainToken = created.path("plainToken").asText()
        assertThat(plainToken).startsWith("mi_pat_")
        assertThat(created.path("token").path("tokenPrefix").asText()).isEqualTo(plainToken.take(14))

        // 2. API token MUST NOT be accepted on session-only management endpoints.
        mvc.perform(
            get("/api/v1/api-tokens").header("Authorization", "Bearer $plainToken"),
        ).andExpect(status().isUnauthorized)

        // 3. Unauthenticated MCP discovery (initialize, notifications/initialized, ping, tools/list) succeeds for health checks,
        //    while unauthenticated tools/call and invalid Bearer tokens return 401.
        val anonInitRes = mvc.perform(
            post("/api/v1/mcp")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        assertThat(mapper.readTree(anonInitRes).path("result").path("serverInfo").path("name").asText()).isEqualTo("mailisle-mcp")

        mvc.perform(
            post("/api/v1/mcp")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","method":"notifications/initialized"}"""),
        ).andExpect(status().isAccepted)

        mvc.perform(
            post("/api/v1/mcp")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":10,"method":"ping"}"""),
        ).andExpect(status().isOk)

        val anonToolsRes = mvc.perform(
            post("/api/v1/mcp")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":11,"method":"tools/list"}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val anonTools = mapper.readTree(anonToolsRes).path("result").path("tools")
        val anonToolNames = anonTools.map { it.path("name").asText() }
        assertThat(anonToolNames).contains("list_accounts", "list_inbox", "sync_folder", "create_draft", "send_email")
        assertThat(anonTools).allSatisfy { tool ->
            assertThat(tool.path("title").asText()).isNotBlank()
            val ann = tool.path("annotations")
            assertThat(ann.path("title").asText()).isEqualTo(tool.path("title").asText())
            assertThat(ann.has("readOnlyHint")).isTrue()
            assertThat(ann.has("destructiveHint")).isTrue()
            assertThat(ann.has("idempotentHint")).isTrue()
            assertThat(ann.has("openWorldHint")).isTrue()
        }
        val listInboxTool = anonTools.first { it.path("name").asText() == "list_inbox" }
        assertThat(listInboxTool.path("annotations").path("readOnlyHint").asBoolean()).isTrue()
        val sendEmailTool = anonTools.first { it.path("name").asText() == "send_email" }
        assertThat(sendEmailTool.path("annotations").path("readOnlyHint").asBoolean()).isFalse()
        assertThat(sendEmailTool.path("annotations").path("destructiveHint").asBoolean()).isTrue()
        assertThat(sendEmailTool.path("annotations").path("openWorldHint").asBoolean()).isTrue()

        mvc.perform(
            post("/api/v1/mcp")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"list_accounts","arguments":{}}}"""),
        ).andExpect(status().isUnauthorized)

        mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer mi_pat_invalid_token")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":13,"method":"initialize","params":{}}"""),
        ).andExpect(status().isUnauthorized)

        // 4. MCP initialize succeeds with API token.
        val initRes = mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $plainToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val initJson = mapper.readTree(initRes)
        assertThat(initJson.path("result").path("serverInfo").path("name").asText()).isEqualTo("mailisle-mcp")

        // 5. tools/list ONLY exposes read & draft tools (hides send_email, trash_email, archive_email).
        val listToolsRes = mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $plainToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":2,"method":"tools/list"}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val toolNames = mapper.readTree(listToolsRes).path("result").path("tools").map { it.path("name").asText() }
        assertThat(toolNames).contains("list_accounts", "list_inbox", "sync_folder", "search_emails", "read_email", "create_draft")
        assertThat(toolNames).doesNotContain("send_email", "trash_email", "archive_email", "mark_read")

        // 6. Calling a permitted tool (list_accounts) succeeds.
        val callReadRes = mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $plainToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_accounts","arguments":{}}}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        assertThat(mapper.readTree(callReadRes).path("result").path("isError").asBoolean()).isFalse()

        // 6b. sync_folder validates accountId and fails cleanly on missing accountId.
        val callSyncMissingRes = mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $plainToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":31,"method":"tools/call","params":{"name":"sync_folder","arguments":{"folder":"Archive"}}}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        assertThat(mapper.readTree(callSyncMissingRes).path("result").path("isError").asBoolean()).isTrue()

        // 7. Calling an ungranted tool (send_email) returns isError=true permission denied.
        val callDeniedRes = mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $plainToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"send_email","arguments":{"accountId":"x","to":["a@b.com"],"subject":"hi","bodyText":"hi"}}}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val deniedResult = mapper.readTree(callDeniedRes).path("result")
        assertThat(deniedResult.path("isError").asBoolean()).isTrue()
        assertThat(deniedResult.path("content")[0].path("text").asText()).contains("Permission denied")

        // 8. List tokens shows lastUsedAt populated and never returns plainToken.
        val listRes = mvc.perform(
            get("/api/v1/api-tokens").header("Authorization", "Bearer $sessionToken"),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        assertThat(listRes).doesNotContain(plainToken)
        assertThat(mapper.readTree(listRes).path("data")[0].path("lastUsedAt").asLong()).isGreaterThan(0L)

        // 9. Revoking the token immediately blocks subsequent MCP calls.
        mvc.perform(
            delete("/api/v1/api-tokens/$tokenId").header("Authorization", "Bearer $sessionToken"),
        ).andExpect(status().isOk)

        mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $plainToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":5,"method":"ping"}"""),
        ).andExpect(status().isUnauthorized)
    }
}
