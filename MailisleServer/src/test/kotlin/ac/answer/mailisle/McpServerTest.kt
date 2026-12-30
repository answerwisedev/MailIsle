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
    @Autowired lateinit var jdbc: org.springframework.jdbc.core.JdbcTemplate
    @Autowired lateinit var properties: MailProperties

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
        assertThat(anonToolNames).contains(
            "list_accounts",
            "list_inbox",
            "list_folders",
            "sync_folder",
            "read_attachment_text",
            "create_draft",
            "create_reply_draft",
            "send_email",
        )
        assertThat(anonToolNames).hasSize(18)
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
            .andExpect(header().string("WWW-Authenticate", org.hamcrest.Matchers.containsString("oauth-protected-resource")))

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
        val callReadResult = mapper.readTree(callReadRes).path("result")
        assertThat(callReadResult.path("isError").asBoolean()).isFalse()
        assertThat(callReadResult.path("content")[0].path("text").asText()).isEqualTo("[]")
        assertThat(callReadResult.path("content").size()).isEqualTo(2)
        assertThat(callReadResult.path("content")[1].path("text").asText()).contains("/app")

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

        // 8b. Audit log captured all tool calls (SUCCESS, ERROR, DENIED) without leaking private bodies.
        val auditRes = mvc.perform(
            get("/api/v1/api-tokens/audit?limit=20").header("Authorization", "Bearer $sessionToken"),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val auditEntries = mapper.readTree(auditRes).path("data")
        assertThat(auditEntries.size()).isGreaterThanOrEqualTo(3)
        assertThat(auditEntries.map { it.path("toolName").asText() to it.path("outcome").asText() })
            .contains("list_accounts" to "SUCCESS", "sync_folder" to "ERROR", "send_email" to "DENIED")
        assertThat(auditRes).doesNotContain(plainToken)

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

    @Test
    fun `MCP OAuth 2_1 discovery, DCR, PKCE S256 token flow, refresh rotation, and grant revocation work end-to-end`() {
        val sessionToken = registerSession("mcp_oauth_user")

        // 1. Well-known discovery endpoints (RFC 9728, RFC 8414, OIDC fallback, and strict /api/v1/mcp/oauth 401 contract)
        val resourceMeta = mvc.perform(get("/.well-known/oauth-protected-resource"))
            .andExpect(status().isOk).andReturn().response.contentAsString
        assertThat(mapper.readTree(resourceMeta).path("resource").asText()).endsWith("/api/v1/mcp")

        val oauthResourceMeta = mvc.perform(get("/.well-known/oauth-protected-resource/api/v1/mcp/oauth"))
            .andExpect(status().isOk).andReturn().response.contentAsString
        assertThat(mapper.readTree(oauthResourceMeta).path("resource").asText()).endsWith("/api/v1/mcp/oauth")

        mvc.perform(
            post("/api/v1/mcp/oauth")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"""),
        ).andExpect(status().isUnauthorized)
            .andExpect(header().string("WWW-Authenticate", org.hamcrest.Matchers.containsString("/.well-known/oauth-protected-resource/api/v1/mcp/oauth")))

        val authMeta = mvc.perform(get("/.well-known/oauth-authorization-server"))
            .andExpect(status().isOk).andReturn().response.contentAsString
        val authMetaJson = mapper.readTree(authMeta)
        assertThat(authMetaJson.path("registration_endpoint").asText()).endsWith("/api/v1/oauth/mcp/register")
        assertThat(authMetaJson.path("code_challenge_methods_supported").map { it.asText() }).containsExactly("S256")

        // OpenAI domain challenge endpoint returns 404 when unconfigured and exact plain text when configured
        mvc.perform(get("/.well-known/openai-apps-challenge"))
            .andExpect(status().isNotFound)
        val challengeController = WellKnownGlamaController(MailProperties(openaiAppsChallenge = "  oai-verify-token-123  "))
        val challengeResp = challengeController.openaiAppsChallenge()
        assertThat(challengeResp.statusCode.value()).isEqualTo(200)
        assertThat(challengeResp.body).isEqualTo("oai-verify-token-123")

        // 2. Dynamic Client Registration rejects unsafe redirect URIs and accepts https/localhost
        mvc.perform(
            post("/api/v1/oauth/mcp/register")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"client_name":"Evil","redirect_uris":["http://evil.example.com/cb"]}"""),
        ).andExpect(status().isBadRequest)

        val regRes = mvc.perform(
            post("/api/v1/oauth/mcp/register")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"client_name":"Claude Connector","redirect_uris":["https://claude.ai/api/mcp/auth_callback"]}"""),
        ).andExpect(status().isCreated).andReturn().response.contentAsString
        val clientId = mapper.readTree(regRes).path("client_id").asText()
        assertThat(clientId).startsWith("mi_cli_")

        // 3. PKCE S256 challenge & approve flow
        val codeVerifier = "a".repeat(64)
        val digest = java.security.MessageDigest.getInstance("SHA-256").digest(codeVerifier.toByteArray(Charsets.US_ASCII))
        val codeChallenge = java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(digest)

        val approveRes = mvc.perform(
            post("/api/v1/oauth/mcp/approve")
                .header("Authorization", "Bearer $sessionToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content(
                    mapper.writeValueAsString(
                        mapOf(
                            "clientId" to clientId,
                            "redirectUri" to "https://claude.ai/api/mcp/auth_callback",
                            "scopes" to listOf("read", "draft"),
                            "codeChallenge" to codeChallenge,
                            "codeChallengeMethod" to "S256",
                            "state" to "xyz123",
                        ),
                    ),
                ),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val redirectUrl = mapper.readTree(approveRes).path("data").path("redirectUrl").asText()
        assertThat(redirectUrl).startsWith("https://claude.ai/api/mcp/auth_callback?code=mi_code_")
        assertThat(redirectUrl).contains("&state=xyz123")
        val code = redirectUrl.substringAfter("code=").substringBefore("&")

        // 4. Wrong PKCE verifier is rejected
        mvc.perform(
            post("/api/v1/oauth/mcp/token")
                .contentType(MediaType.APPLICATION_FORM_URLENCODED)
                .param("grant_type", "authorization_code")
                .param("client_id", clientId)
                .param("redirect_uri", "https://claude.ai/api/mcp/auth_callback")
                .param("code", code)
                .param("code_verifier", "b".repeat(64)),
        ).andExpect(status().isBadRequest)

        // 5. Valid PKCE verifier exchanges code for access_token & refresh_token
        val tokenRes = mvc.perform(
            post("/api/v1/oauth/mcp/token")
                .contentType(MediaType.APPLICATION_FORM_URLENCODED)
                .param("grant_type", "authorization_code")
                .param("client_id", clientId)
                .param("redirect_uri", "https://claude.ai/api/mcp/auth_callback")
                .param("code", code)
                .param("code_verifier", codeVerifier),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val tokenJson = mapper.readTree(tokenRes)
        val accessToken = tokenJson.path("access_token").asText()
        val refreshToken = tokenJson.path("refresh_token").asText()
        assertThat(accessToken).startsWith("mi_mcp_")
        assertThat(refreshToken).startsWith("mi_mcpr_")

        // 6. Access token authenticates MCP calls & respects scopes
        val mcpCall = mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $accessToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_accounts","arguments":{}}}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        assertThat(mapper.readTree(mcpCall).path("result").path("isError").asBoolean()).isFalse()

        // 7. Refresh token rotates both tokens & invalidates old access token
        val refreshedRes = mvc.perform(
            post("/api/v1/oauth/mcp/token")
                .contentType(MediaType.APPLICATION_FORM_URLENCODED)
                .param("grant_type", "refresh_token")
                .param("client_id", clientId)
                .param("refresh_token", refreshToken),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val newAccessToken = mapper.readTree(refreshedRes).path("access_token").asText()
        assertThat(newAccessToken).startsWith("mi_mcp_").isNotEqualTo(accessToken)

        mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $accessToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":2,"method":"ping"}"""),
        ).andExpect(status().isUnauthorized)

        // 8. Listing & revoking OAuth grant immediately blocks new access token
        val grantsRes = mvc.perform(
            get("/api/v1/oauth/mcp/grants").header("Authorization", "Bearer $sessionToken"),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val grantId = mapper.readTree(grantsRes).path("data")[0].path("id").asText()

        mvc.perform(
            delete("/api/v1/oauth/mcp/grants/$grantId").header("Authorization", "Bearer $sessionToken"),
        ).andExpect(status().isOk)

        mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $newAccessToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":3,"method":"ping"}"""),
        ).andExpect(status().isUnauthorized)
    }

    @Test
    fun `AttachmentTextExtractor safely extracts plain text, HTML, ICS, and FlateDecode PDFs`() {
        val plain = AttachmentTextExtractor.extract(AttachmentDownload("notes.txt", "Invoice #42\nTotal: $99".toByteArray()))
        assertThat(plain.text).contains("Invoice #42").contains("Total: $99")

        val html = AttachmentTextExtractor.extract(AttachmentDownload("receipt.html", "<html><body><h1>Paid</h1><script>evil()</script><p>Order 7</p></body></html>".toByteArray()))
        assertThat(html.text).contains("Paid").contains("Order 7").doesNotContain("evil")

        // Build a minimal FlateDecode PDF stream containing BT (Hello MailIsle PDF) Tj ET
        val pdfOps = "BT /F1 12 Tf (Hello MailIsle PDF) Tj [( Total ) (120.00)] TJ ET".toByteArray(Charsets.ISO_8859_1)
        val deflater = java.util.zip.Deflater()
        deflater.setInput(pdfOps)
        deflater.finish()
        val compBuf = ByteArray(512)
        val compLen = deflater.deflate(compBuf)
        deflater.end()
        val pdfStream = ("%PDF-1.4\n1 0 obj << /Filter /FlateDecode >>\nstream\n".toByteArray(Charsets.ISO_8859_1)) +
            compBuf.copyOf(compLen) +
            "\nendstream\nendobj\n%%EOF".toByteArray(Charsets.ISO_8859_1)

        val pdf = AttachmentTextExtractor.extract(AttachmentDownload("invoice.pdf", pdfStream))
        assertThat(pdf.text).contains("Hello MailIsle PDF").contains("Total 120.00")

        org.assertj.core.api.Assertions.assertThatThrownBy {
            AttachmentTextExtractor.extract(AttachmentDownload("archive.zip", byteArrayOf(0x50, 0x4B, 0x03, 0x04)))
        }.isInstanceOf(ApiException::class.java)
    }

    @Test
    fun `read-only Live Demo sandbox issues stateless demo token and blocks mutations and sensitive endpoints`() {
        registerSession("sandbox_demo_user")
        val demoProps = properties.copy(demoUsername = "sandbox_demo_user")
        val demoAuth = AuthService(jdbc, demoProps)
        assertThat(demoAuth.demoEnabled()).isTrue()

        val view = demoAuth.loginDemo("127.0.0.1")
        assertThat(view.token).startsWith("mi_demo_")
        assertThat(view.owner.username).isEqualTo("sandbox_demo_user")
        assertThat(demoAuth.validate(view.token)?.username).isEqualTo("sandbox_demo_user")
        assertThat(demoAuth.validate(view.token + "tampered")).isNull()

        val interceptor = AuthInterceptor(demoAuth, mapper)
        val getReq = org.springframework.mock.web.MockHttpServletRequest("GET", "/api/v1/messages")
        getReq.addHeader("Authorization", "Bearer ${view.token}")
        assertThat(interceptor.preHandle(getReq, org.springframework.mock.web.MockHttpServletResponse(), Any())).isTrue()
        assertThat(getReq.getAttribute("mailisleDemo")).isEqualTo(true)

        val trReq = org.springframework.mock.web.MockHttpServletRequest("POST", "/api/v1/translate")
        trReq.addHeader("Authorization", "Bearer ${view.token}")
        assertThat(interceptor.preHandle(trReq, org.springframework.mock.web.MockHttpServletResponse(), Any())).isTrue()

        val tokReq = org.springframework.mock.web.MockHttpServletRequest("GET", "/api/v1/api-tokens")
        tokReq.addHeader("Authorization", "Bearer ${view.token}")
        val tokResp = org.springframework.mock.web.MockHttpServletResponse()
        assertThat(interceptor.preHandle(tokReq, tokResp, Any())).isFalse()
        assertThat(tokResp.status).isEqualTo(403)

        for (blockedPath in listOf("/api/v1/send", "/api/v1/accounts", "/api/v1/auth/password", "/api/v1/auth/account/delete")) {
            val req = org.springframework.mock.web.MockHttpServletRequest("POST", blockedPath)
            req.addHeader("Authorization", "Bearer ${view.token}")
            req.addHeader("Accept-Language", "en")
            val resp = org.springframework.mock.web.MockHttpServletResponse()
            assertThat(interceptor.preHandle(req, resp, Any())).isFalse()
            assertThat(resp.status).isEqualTo(403)
            assertThat(resp.contentAsString).contains("Read-only demo mode")
        }
    }
}
