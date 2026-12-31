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
        private val registerIpSeq = java.util.concurrent.atomic.AtomicInteger(10)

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
    @Autowired lateinit var secretVault: SecretVault
    @Autowired lateinit var mailCache: MailCache

    private fun registerSession(username: String): String {
        val ip = "10.0.1.${registerIpSeq.incrementAndGet()}"
        val body = mvc.perform(
            post("/api/v1/auth/register")
                .with { it.remoteAddr = ip; it }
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
            "read_thread",
            "list_saved_searches",
            "create_draft",
            "create_reply_draft",
            "send_email",
        )
        assertThat(anonToolNames).hasSize(20)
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

    @Test
    fun `AttachmentTextExtractor extracts DOCX paragraphs and tables, XLSX sheets, and blocks XXE`() {
        fun zipBytes(entries: Map<String, String>): ByteArray {
            val baos = java.io.ByteArrayOutputStream()
            java.util.zip.ZipOutputStream(baos).use { zos ->
                for ((name, content) in entries) {
                    zos.putNextEntry(java.util.zip.ZipEntry(name))
                    zos.write(content.toByteArray(Charsets.UTF_8))
                    zos.closeEntry()
                }
            }
            return baos.toByteArray()
        }

        val docxBytes = zipBytes(
            mapOf(
                "word/document.xml" to """<?xml version="1.0" encoding="UTF-8"?>
                    <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
                      <w:body>
                        <w:p><w:r><w:t>Quarterly Review</w:t></w:r></w:p>
                        <w:tbl><w:tr>
                          <w:tc><w:p><w:r><w:t>Item</w:t></w:r></w:p></w:tc>
                          <w:tc><w:p><w:r><w:t>Amount</w:t></w:r></w:p></w:tc>
                        </w:tr><w:tr>
                          <w:tc><w:p><w:r><w:t>Hosting</w:t></w:r></w:p></w:tc>
                          <w:tc><w:p><w:r><w:t>$420</w:t></w:r></w:p></w:tc>
                        </w:tr></w:tbl>
                      </w:body>
                    </w:document>""",
            ),
        )
        val docx = AttachmentTextExtractor.extract(AttachmentDownload("report.docx", docxBytes))
        assertThat(docx.text).contains("Quarterly Review").contains("Item | Amount").contains("Hosting | $420")

        val xlsxBytes = zipBytes(
            mapOf(
                "xl/workbook.xml" to """<?xml version="1.0" encoding="UTF-8"?>
                    <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
                      <sheets><sheet name="Budget" sheetId="1"/></sheets>
                    </workbook>""",
                "xl/sharedStrings.xml" to """<?xml version="1.0" encoding="UTF-8"?>
                    <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
                      <si><t>Vendor</t></si>
                      <si><t>Acme Cloud</t></si>
                    </sst>""",
                "xl/worksheets/sheet1.xml" to """<?xml version="1.0" encoding="UTF-8"?>
                    <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
                      <sheetData>
                        <row r="1"><c t="s"><v>0</v></c><c t="inlineStr"><is><t>Cost</t></is></c></row>
                        <row r="2"><c t="s"><v>1</v></c><c><v>199.50</v></c></row>
                      </sheetData>
                    </worksheet>""",
            ),
        )
        val xlsx = AttachmentTextExtractor.extract(AttachmentDownload("budget.xlsx", xlsxBytes))
        assertThat(xlsx.text).contains("## Budget").contains("Vendor\tCost").contains("Acme Cloud\t199.50")

        // XXE payload must be rejected cleanly (returns empty text / note, never resolves entity)
        val xxeDocx = zipBytes(
            mapOf(
                "word/document.xml" to """<?xml version="1.0"?>
                    <!DOCTYPE foo [ <!ENTITY xxe SYSTEM "file:///etc/passwd"> ]>
                    <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
                      <w:body><w:p><w:r><w:t>&xxe;</w:t></w:r></w:p></w:body>
                    </w:document>""",
            ),
        )
        val xxeRes = AttachmentTextExtractor.extract(AttachmentDownload("evil.docx", xxeDocx))
        assertThat(xxeRes.text).doesNotContain("root:").isEmpty()
    }

    @Test
    fun `MCP per-account isolation restricts PAT and OAuth tokens strictly to allowed mailboxes`() {
        val sessionToken = registerSession("iso_user")
        val ownerId = jdbc.queryForObject("SELECT id FROM app_owner WHERE username=?", String::class.java, "iso_user")!!
        val now = System.currentTimeMillis()
        val workId = "acc-work-${java.util.UUID.randomUUID().toString().take(8)}"
        val personalId = "acc-pers-${java.util.UUID.randomUUID().toString().take(8)}"
        for ((id, name, email) in listOf(
            Triple(workId, "Work", "work@example.com"),
            Triple(personalId, "Personal", "personal@example.com"),
        )) {
            jdbc.update(
                """INSERT INTO mail_account(id,owner_id,name,email,provider_id,protocol,imap_host,imap_port,imap_security,smtp_host,smtp_port,smtp_security,username,auth_type,secret_cipher,identities_json,save_sent_copy,created_at,updated_at)
                   VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,FALSE,?,?)""",
                id, ownerId, name, email, "custom", "IMAP_SMTP",
                "imap.example.com", 993, "TLS", "smtp.example.com", 465, "TLS",
                email, "PASSWORD", secretVault.encrypt("dummy-pass"), "[]", now, now,
            )
        }

        // Create a PAT restricted strictly to the Work mailbox
        val createdJson = mvc.perform(
            post("/api/v1/api-tokens")
                .header("Authorization", "Bearer $sessionToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"name":"Work Claude","scopes":["read","draft"],"allowedAccountIds":["$workId"]}"""),
        ).andExpect(status().isCreated).andReturn().response.contentAsString
        val createdNode = mapper.readTree(createdJson).path("data")
        val pat = createdNode.path("plainToken").asText()
        assertThat(createdNode.path("token").path("allowedAccountIds").map { it.asText() }).containsExactly(workId)

        // Rejects unknown/unowned account IDs
        mvc.perform(
            post("/api/v1/api-tokens")
                .header("Authorization", "Bearer $sessionToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"name":"Bad","scopes":["read"],"allowedAccountIds":["not-owned-id"]}"""),
        ).andExpect(status().isBadRequest)

        // list_accounts returns ONLY Work, hiding Personal completely
        val listAccountsRes = mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $pat")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_accounts","arguments":{}}}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val accountsPayload = mapper.readTree(listAccountsRes).path("result").path("content")[0].path("text").asText()
        assertThat(accountsPayload).contains("work@example.com").doesNotContain("personal@example.com")

        // Attempting to list_inbox or create_draft on Personal is DENIED
        val deniedInboxRes = mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $pat")
                .header("Accept-Language", "en")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_inbox","arguments":{"accountId":"$personalId"}}}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val deniedInboxNode = mapper.readTree(deniedInboxRes).path("result")
        assertThat(deniedInboxNode.path("isError").asBoolean()).isTrue()
        assertThat(deniedInboxNode.path("content")[0].path("text").asText()).contains("not authorized")

        val deniedDraftRes = mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $pat")
                .header("Accept-Language", "en")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"create_draft","arguments":{"accountId":"$personalId","to":"bob@example.com","subject":"Hi","bodyText":"Test"}}}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        assertThat(mapper.readTree(deniedDraftRes).path("result").path("isError").asBoolean()).isTrue()

        // OAuth 2.1 grant with allowedAccountIds enforces the same mailbox isolation across code -> token -> refresh
        val regRes = mvc.perform(
            post("/api/v1/oauth/mcp/register")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"client_name":"Isolated Claude","redirect_uris":["https://claude.ai/api/mcp/auth_callback"]}"""),
        ).andExpect(status().isCreated).andReturn().response.contentAsString
        val clientId = mapper.readTree(regRes).path("client_id").asText()
        val verifier = "verifier-isolation-test-abcdefghijklmnopqrstuvwxyz-0123456789"
        val challenge = java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(
            java.security.MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray()),
        )
        val approveRes = mvc.perform(
            post("/api/v1/oauth/mcp/approve")
                .header("Authorization", "Bearer $sessionToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content(
                    mapper.writeValueAsString(
                        mapOf(
                            "clientId" to clientId,
                            "redirectUri" to "https://claude.ai/api/mcp/auth_callback",
                            "scopes" to listOf("read"),
                            "allowedAccountIds" to listOf(workId),
                            "codeChallenge" to challenge,
                            "codeChallengeMethod" to "S256",
                            "state" to "st-iso",
                        ),
                    ),
                ),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val redirectUrl = mapper.readTree(approveRes).path("data").path("redirectUrl").asText()
        val code = Regex("[?&]code=([^&]+)").find(redirectUrl)!!.groupValues[1]
        val tokRes = mvc.perform(
            post("/api/v1/oauth/mcp/token")
                .contentType(MediaType.APPLICATION_FORM_URLENCODED)
                .param("grant_type", "authorization_code")
                .param("client_id", clientId)
                .param("redirect_uri", "https://claude.ai/api/mcp/auth_callback")
                .param("code", code)
                .param("code_verifier", verifier),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val oauthAccessToken = mapper.readTree(tokRes).path("access_token").asText()
        val oauthAccountsRes = mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $oauthAccessToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"list_accounts","arguments":{}}}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val oauthAccountsText = mapper.readTree(oauthAccountsRes).path("result").path("content")[0].path("text").asText()
        assertThat(oauthAccountsText).contains("work@example.com").doesNotContain("personal@example.com")
    }

    @Test
    fun `SecretVault supports legacy v1 decryption, v2 key versioning with AAD, online rotation, and v3 KMS envelope encryption`() {
        val tempDir = java.nio.file.Files.createTempDirectory("mailisle-vault-test")
        val ds = org.springframework.jdbc.datasource.DriverManagerDataSource(
            "jdbc:h2:mem:vault_test_${java.util.UUID.randomUUID().toString().replace("-", "")};DB_CLOSE_DELAY=-1",
            "sa",
            "",
        )
        val isolatedJdbc = org.springframework.jdbc.core.JdbcTemplate(ds)
        isolatedJdbc.execute("CREATE TABLE mail_account(id VARCHAR(64) PRIMARY KEY, secret_cipher TEXT NOT NULL)")
        isolatedJdbc.execute("CREATE TABLE oauth_grant(account_id VARCHAR(64) PRIMARY KEY, access_cipher TEXT NOT NULL, refresh_cipher TEXT)")
        isolatedJdbc.execute("CREATE TABLE oauth_flow(id VARCHAR(64) PRIMARY KEY, verifier_cipher TEXT NOT NULL)")
        isolatedJdbc.execute("CREATE TABLE social_auth_flow(id VARCHAR(64) PRIMARY KEY, verifier_cipher TEXT NOT NULL, auth_json_cipher TEXT)")
        isolatedJdbc.execute("CREATE TABLE mobile_push_device(id VARCHAR(64) PRIMARY KEY, token_cipher TEXT NOT NULL)")
        isolatedJdbc.execute("CREATE TABLE push_webhook(id VARCHAR(64) PRIMARY KEY, url_cipher TEXT NOT NULL, token_cipher TEXT)")
        try {
            // 1. Simulate legacy v1 local credentials.key + raw AES-GCM ciphertext in DB
            val legacyBytes = ByteArray(32) { (it + 11).toByte() }
            java.nio.file.Files.write(tempDir.resolve("credentials.key"), legacyBytes)
            val nonce = ByteArray(12) { (it + 1).toByte() }
            val legacyCipher = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding")
            legacyCipher.init(javax.crypto.Cipher.ENCRYPT_MODE, javax.crypto.spec.SecretKeySpec(legacyBytes, "AES"), javax.crypto.spec.GCMParameterSpec(128, nonce))
            val legacyV1Encoded = java.util.Base64.getEncoder().encodeToString(nonce + legacyCipher.doFinal("legacy-imap-pass".toByteArray()))

            val localVault = SecretVault(properties.copy(dataDirectory = tempDir.toString()), isolatedJdbc)
            assertThat(localVault.decrypt(legacyV1Encoded)).isEqualTo("legacy-imap-pass")
            assertThat(localVault.needsRotation(legacyV1Encoded)).isTrue()

            val v2Encoded = localVault.encrypt("new-secret-value")
            assertThat(v2Encoded).startsWith("v2:local:")
            assertThat(localVault.decrypt(v2Encoded)).isEqualTo("new-secret-value")
            // Tampering with the key ID prefix breaks AAD verification
            val tampered = v2Encoded.replaceFirst("v2:local:", "v2:evil:")
            org.assertj.core.api.Assertions.assertThatThrownBy { localVault.decrypt(tampered) }
                .isInstanceOf(Exception::class.java)

            // 2. Insert legacy v1 rows into isolated mail_account + oauth_grant, then rotate to env keyring k2
            isolatedJdbc.update("INSERT INTO mail_account(id,secret_cipher) VALUES(?,?)", "rot-acc-1", legacyV1Encoded)
            isolatedJdbc.update(
                "INSERT INTO oauth_grant(account_id,access_cipher,refresh_cipher) VALUES(?,?,?)",
                "rot-acc-1",
                localVault.encrypt("access-tok"),
                localVault.encrypt("refresh-tok"),
            )

            val k2Bytes = ByteArray(32) { (it + 77).toByte() }
            val k2B64 = java.util.Base64.getEncoder().encodeToString(k2Bytes)
            val envVault = SecretVault(
                properties.copy(
                    dataDirectory = tempDir.toString(),
                    keyProvider = "env",
                    activeKeyId = "k2",
                    masterKeys = "k2:$k2B64",
                ),
                isolatedJdbc,
            )
            val statusBefore = envVault.statusSummary()
            assertThat(statusBefore["pendingRotationValues"]).isEqualTo(3)

            val rotation = envVault.rotateAllSecrets()
            assertThat(rotation.rotatedValues).isEqualTo(3)
            val rotatedCipher = isolatedJdbc.queryForObject("SELECT secret_cipher FROM mail_account WHERE id=?", String::class.java, "rot-acc-1")!!
            assertThat(rotatedCipher).startsWith("v2:k2:")
            assertThat(envVault.decrypt(rotatedCipher)).isEqualTo("legacy-imap-pass")
            assertThat(envVault.decrypt(isolatedJdbc.queryForObject("SELECT refresh_cipher FROM oauth_grant WHERE account_id=?", String::class.java, "rot-acc-1")!!))
                .isEqualTo("refresh-tok")

            // Idempotent re-run rotates 0 rows
            val secondPass = envVault.rotateAllSecrets()
            assertThat(secondPass.rotatedValues).isEqualTo(0)

            // 3. Envelope KMS (v3) round-trip and rotation from v2:k2 -> v3:mock-kms
            val mockKms = object : EnvelopeKmsProvider {
                override val providerId = "mock-kms"
                override fun wrapDataKey(rawDek: ByteArray): String =
                    "wrapped:" + java.util.Base64.getEncoder().encodeToString(rawDek.reversedArray())
                override fun unwrapDataKey(wrappedDek: String): ByteArray =
                    java.util.Base64.getDecoder().decode(wrappedDek.removePrefix("wrapped:")).reversedArray()
            }
            val kmsVault = SecretVault(
                properties.copy(
                    dataDirectory = tempDir.toString(),
                    keyProvider = "vault",
                    masterKeys = "k2:$k2B64",
                ),
                isolatedJdbc,
                kmsProviderOverride = mockKms,
            )
            val kmsRotation = kmsVault.rotateAllSecrets()
            assertThat(kmsRotation.rotatedValues).isEqualTo(3)
            val kmsCipher = isolatedJdbc.queryForObject("SELECT secret_cipher FROM mail_account WHERE id=?", String::class.java, "rot-acc-1")!!
            assertThat(kmsCipher).startsWith("v3:mock-kms:")
            assertThat(kmsVault.decrypt(kmsCipher)).isEqualTo("legacy-imap-pass")

            // 4. Operator-only HTTP endpoints enforce loopback/token auth and never leak raw keys
            mvc.perform(
                get("/api/v1/system/keys/status").with { it.remoteAddr = "203.0.113.5"; it },
            ).andExpect(status().isForbidden)

            val statusRes = mvc.perform(
                get("/api/v1/system/keys/status").with { it.remoteAddr = "127.0.0.1"; it },
            ).andExpect(status().isOk).andReturn().response.contentAsString
            assertThat(statusRes).contains("local-file").doesNotContain(k2B64)

            mvc.perform(
                post("/api/v1/system/keys/rotate").with { it.remoteAddr = "127.0.0.1"; it },
            ).andExpect(status().isOk)
        } finally {
            tempDir.toFile().deleteRecursively()
        }
    }

    @Test
    fun `MailQueryParser and MailCache search support quotes, negation, date ranges, filename, and labels`() {
        val fixedNow = java.time.LocalDate.of(2026, 6, 15).atStartOfDay(java.time.ZoneOffset.UTC).toInstant().toEpochMilli()
        val parsed = MailQueryParser.parse(
            """subject:"Q2 Invoice" "cloud hosting" filename:pdf newer_than:7d label:Finance -from:noreply -promo""",
            nowMs = fixedNow,
        )
        assertThat(parsed.subjectTerms).containsExactly("q2 invoice")
        assertThat(parsed.terms).containsExactly("cloud hosting")
        assertThat(parsed.filenameTerms).containsExactly("pdf")
        assertThat(parsed.requireAttachment).isTrue()
        assertThat(parsed.labelTerms).containsExactly("finance")
        assertThat(parsed.excludedFromTerms).containsExactly("noreply")
        assertThat(parsed.excludedTerms).containsExactly("promo")
        assertThat(parsed.afterMs).isEqualTo(fixedNow - 7L * 86_400_000L)

        // Invalid date degrades cleanly to literal term
        val invalidDate = MailQueryParser.parse("after:hours", nowMs = fixedNow)
        assertThat(invalidDate.afterMs).isNull()
        assertThat(invalidDate.terms).containsExactly("after:hours")

        // End-to-end DB query check in MailCache
        val ownerId = "search-owner-${java.util.UUID.randomUUID().toString().take(8)}"
        val accId = "search-acc-${java.util.UUID.randomUUID().toString().take(8)}"
        val recentAt = java.time.LocalDate.of(2026, 6, 12).atStartOfDay(java.time.ZoneOffset.UTC).toInstant().toEpochMilli()
        val oldAt = java.time.LocalDate.of(2026, 1, 10).atStartOfDay(java.time.ZoneOffset.UTC).toInstant().toEpochMilli()
        val recentSummary = MessageSummary(
            id = "msg-recent-1",
            accountId = accId,
            accountName = "Work",
            accountEmail = "me@work.com",
            folder = "INBOX",
            subject = "Q2 Invoice for Acme",
            from = MailAddress("billing@stripe.com", "Stripe Billing"),
            to = listOf(MailAddress("me@work.com", "Me")),
            receivedAt = recentAt,
            unread = true,
            starred = true,
            snippet = "Your cloud hosting invoice is attached.",
            attachmentNames = listOf("invoice-2026-q2.pdf"),
            messageId = "<inv-1@stripe.com>",
        )
        val oldSummary = recentSummary.copy(
            id = "msg-old-2",
            subject = "Old Digest Newsletter",
            from = MailAddress("noreply@digest.test", "No Reply"),
            receivedAt = oldAt,
            unread = false,
            starred = false,
            snippet = "Weekly promo digest.",
            attachmentNames = listOf("banner.png"),
            messageId = "<old-2@digest.test>",
        )
        for (s in listOf(recentSummary, oldSummary)) {
            jdbc.update(
                """INSERT INTO mail_cache(id,owner_id,account_id,conversation_id,received_at,outgoing,blind_copy,detached,search_ready,summary_json,participants_json)
                   VALUES(?,?,?,?,?,FALSE,FALSE,FALSE,FALSE,?,?)""",
                s.id, ownerId, accId, "conv-${s.id}", s.receivedAt,
                mapper.writeValueAsString(s), "[]",
            )
            jdbc.update(
                """INSERT INTO mail_membership(cache_id,owner_id,account_id,folder_key,folder_path,folder_role,locator_hash,locator_id,received_at,unread,starred)
                   VALUES(?,?,?,?,?,'inbox',?,?,?,?,?)""",
                s.id, ownerId, accId, sha256("INBOX"), "INBOX", sha256(s.id), s.id, s.receivedAt, s.unread, s.starred,
            )
        }
        val labelId = "lbl-fin-${java.util.UUID.randomUUID().toString().take(8)}"
        jdbc.update("INSERT INTO mail_label(id,owner_id,name,color,created_at) VALUES(?,?,?,'#145a46',?)", labelId, ownerId, "Finance", recentAt)
        jdbc.update("INSERT INTO mail_message_label(owner_id,message_key,label_id,created_at) VALUES(?,?,?,?)", ownerId, recentSummary.id, labelId, recentAt)

        val matched = mailCache.search(
            ownerId = ownerId,
            rawQuery = """"cloud hosting" filename:pdf after:2026-06-01 before:2026-06-30 label:Finance -from:noreply""",
        )
        assertThat(matched.map { it.id }).containsExactly("msg-recent-1")

        val excludedByLabel = mailCache.search(ownerId = ownerId, rawQuery = """-label:Finance""")
        assertThat(excludedByLabel.map { it.id }).containsExactly("msg-old-2")
    }

    @Test
    fun `SavedSearch CRUD syncs per-owner Smart Views and enforces isolation`() {
        val alice = registerSession("sv_alice")
        val bob = registerSession("sv_bob")

        val createdRes = mvc.perform(
            post("/api/v1/saved-searches")
                .header("Authorization", "Bearer $alice")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"name":"Recent PDFs","query":"filename:pdf newer_than:30d","icon":"attachment"}"""),
        ).andExpect(status().isCreated).andReturn().response.contentAsString
        val viewId = mapper.readTree(createdRes).path("data").path("id").asText()
        assertThat(viewId).isNotBlank()

        // Alice sees her smart view; Bob does not and cannot delete Alice's view
        val aliceList = mvc.perform(
            get("/api/v1/saved-searches").header("Authorization", "Bearer $alice"),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        assertThat(aliceList).contains("Recent PDFs").contains("filename:pdf newer_than:30d")

        val bobList = mvc.perform(
            get("/api/v1/saved-searches").header("Authorization", "Bearer $bob"),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        assertThat(bobList).doesNotContain("Recent PDFs")

        mvc.perform(
            delete("/api/v1/saved-searches/$viewId").header("Authorization", "Bearer $bob"),
        ).andExpect(status().isNotFound)

        mvc.perform(
            delete("/api/v1/saved-searches/$viewId").header("Authorization", "Bearer $alice"),
        ).andExpect(status().isOk)
    }

    @Test
    fun `MCP read_thread and list_saved_searches work end-to-end with per-account isolation`() {
        val sessionToken = registerSession("thread_user")
        val ownerId = jdbc.queryForObject("SELECT id FROM app_owner WHERE username=?", String::class.java, "thread_user")!!
        val now = System.currentTimeMillis()
        val accId = "acc-thr-${java.util.UUID.randomUUID().toString().take(8)}"
        jdbc.update(
            """INSERT INTO mail_account(id,owner_id,name,email,provider_id,protocol,imap_host,imap_port,imap_security,smtp_host,smtp_port,smtp_security,username,auth_type,secret_cipher,identities_json,save_sent_copy,created_at,updated_at)
               VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,FALSE,?,?)""",
            accId, ownerId, "Work", "me@acme.com", "custom", "IMAP_SMTP",
            "imap.acme.com", 993, "TLS", "smtp.acme.com", 465, "TLS",
            "me@acme.com", "PASSWORD", secretVault.encrypt("pw"), "[]", now, now,
        )
        // Save a Smart View
        mvc.perform(
            post("/api/v1/saved-searches")
                .header("Authorization", "Bearer $sessionToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"name":"Acme Invoices","query":"from:billing filename:pdf"}"""),
        ).andExpect(status().isCreated)

        val patRes = mvc.perform(
            post("/api/v1/api-tokens")
                .header("Authorization", "Bearer $sessionToken")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"name":"Thread AI","scopes":["read"]}"""),
        ).andExpect(status().isCreated).andReturn().response.contentAsString
        val pat = mapper.readTree(patRes).path("data").path("plainToken").asText()

        // tools/list includes read_thread and list_saved_searches
        val toolsRes = mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $pat")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val names = mapper.readTree(toolsRes).path("result").path("tools").map { it.path("name").asText() }
        assertThat(names).contains("read_thread", "list_saved_searches")

        // list_saved_searches returns the synced Smart View
        val svRes = mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $pat")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_saved_searches","arguments":{}}}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val svText = mapper.readTree(svRes).path("result").path("content")[0].path("text").asText()
        assertThat(svText).contains("Acme Invoices").contains("from:billing filename:pdf")

        // Insert a 2-message cached thread and verify read_thread returns both in chronological order
        val loc1 = MessageLocator(accId, "INBOX", 1L, 101L)
        val loc2 = MessageLocator(accId, "INBOX", 1L, 102L)
        val codec = MessageIds(mapper)
        val id1 = codec.encode(loc1)
        val id2 = codec.encode(loc2)
        val m1 = MessageSummary(
            id = id1, accountId = accId, accountName = "Work", accountEmail = "me@acme.com",
            folder = "INBOX", subject = "Q3 Architecture Plan",
            from = MailAddress("alice@acme.com", "Alice"), to = listOf(MailAddress("me@acme.com", "Me")),
            receivedAt = now - 60_000L, unread = false, starred = false, snippet = "First draft attached.",
        )
        val m2 = MessageSummary(
            id = id2, accountId = accId, accountName = "Work", accountEmail = "me@acme.com",
            folder = "INBOX", subject = "Re: Q3 Architecture Plan",
            from = MailAddress("bob@acme.com", "Bob"), to = listOf(MailAddress("me@acme.com", "Me")),
            receivedAt = now - 10_000L, unread = true, starred = false, snippet = "Looks great, approved!",
        )
        for ((m, body) in listOf(m1 to "First draft of Q3 plan.", m2 to "Looks great, approved!")) {
            val cacheId = sha256(m.id)
            val detail = MessageDetail(
                summary = m,
                to = m.to,
                cc = emptyList(),
                bodyText = body,
                bodyHtml = null,
                attachments = emptyList(),
                contentVersion = MAIL_CONTENT_VERSION,
            )
            jdbc.update(
                """INSERT INTO mail_cache(id,owner_id,account_id,conversation_id,received_at,outgoing,blind_copy,detached,search_ready,summary_json,detail_json,participants_json)
                   VALUES(?,?,?,?,?,FALSE,FALSE,FALSE,FALSE,?,?,?)""",
                cacheId, ownerId, accId, "conv-thr", m.receivedAt,
                mapper.writeValueAsString(m), mapper.writeValueAsString(detail), "[]",
            )
            jdbc.update(
                """INSERT INTO mail_membership(cache_id,owner_id,account_id,folder_key,folder_path,folder_role,locator_hash,locator_id,received_at,unread,starred)
                   VALUES(?,?,?,?,?,'inbox',?,?,?,?,?)""",
                cacheId, ownerId, accId, sha256("INBOX"), "INBOX", sha256(m.id), m.id, m.receivedAt, m.unread, m.starred,
            )
        }

        val threadRes = mvc.perform(
            post("/api/v1/mcp")
                .header("Authorization", "Bearer $pat")
                .contentType(MediaType.APPLICATION_JSON)
                .content("""{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"read_thread","arguments":{"id":"$id2"}}}"""),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        val threadJson = mapper.readTree(mapper.readTree(threadRes).path("result").path("content")[0].path("text").asText())
        assertThat(threadJson.path("threadSubject").asText()).isEqualTo("Q3 Architecture Plan")
        assertThat(threadJson.path("messageCount").asInt()).isEqualTo(2)
        val msgs = threadJson.path("messages")
        assertThat(msgs[0].path("bodyText").asText()).contains("First draft of Q3 plan.")
        assertThat(msgs[1].path("bodyText").asText()).contains("Looks great, approved!")
    }

    @Test
    fun `GET attachments zip bundles non-inline attachments with safe deduplicated filenames and returns 404 when empty`() {
        val sessionToken = registerSession("zip_user")
        val ownerId = jdbc.queryForObject("SELECT id FROM app_owner WHERE username=?", String::class.java, "zip_user")!!
        val now = System.currentTimeMillis()
        val accId = "acc-zip-${java.util.UUID.randomUUID().toString().take(8)}"
        jdbc.update(
            """INSERT INTO mail_account(id,owner_id,name,email,provider_id,protocol,imap_host,imap_port,imap_security,smtp_host,smtp_port,smtp_security,username,auth_type,secret_cipher,identities_json,save_sent_copy,created_at,updated_at)
               VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,FALSE,?,?)""",
            accId, ownerId, "Work", "zip@acme.com", "custom", "IMAP_SMTP",
            "imap.acme.com", 993, "TLS", "smtp.acme.com", 465, "TLS",
            "zip@acme.com", "PASSWORD", secretVault.encrypt("pw"), "[]", now, now,
        )

        val codec = MessageIds(mapper)
        val withAttId = codec.encode(MessageLocator(accId, "INBOX", 1L, 201L))
        val noAttId = codec.encode(MessageLocator(accId, "INBOX", 1L, 202L))
        val reqId = java.util.UUID.randomUUID().toString()

        val summaryWithAtt = MessageSummary(
            id = withAttId, accountId = accId, accountName = "Work", accountEmail = "zip@acme.com",
            folder = "INBOX", subject = "Q4 Reports: Draft/Final",
            from = MailAddress("alice@acme.com", "Alice"), to = listOf(MailAddress("zip@acme.com", "Zip")),
            receivedAt = now, unread = false, starred = false, snippet = "Two reports attached.",
            attachmentNames = listOf("report.txt", "report.txt"),
        )
        val detailWithAtt = MessageDetail(
            summary = summaryWithAtt,
            to = summaryWithAtt.to,
            cc = emptyList(),
            bodyText = "See attached.",
            bodyHtml = null,
            attachments = listOf(
                AttachmentView(part = "0", name = "report.txt", contentType = "text/plain", size = 11, inline = false, contentId = null, downloadMessageId = "local:$reqId"),
                AttachmentView(part = "1", name = "../report.txt", contentType = "text/plain", size = 12, inline = false, contentId = null, downloadMessageId = "local:$reqId"),
                AttachmentView(part = "2", name = "logo.png", contentType = "image/png", size = 5, inline = true, contentId = "cid-logo", downloadMessageId = "local:$reqId"),
            ),
            contentVersion = MAIL_CONTENT_VERSION,
        )
        val cacheIdWith = sha256(withAttId)
        jdbc.update(
            """INSERT INTO mail_cache(id,owner_id,account_id,conversation_id,received_at,outgoing,blind_copy,detached,search_ready,summary_json,detail_json,participants_json)
               VALUES(?,?,?,?,?,FALSE,FALSE,FALSE,FALSE,?,?,?)""",
            cacheIdWith, ownerId, accId, "conv-zip-1", now,
            mapper.writeValueAsString(summaryWithAtt), mapper.writeValueAsString(detailWithAtt), "[]",
        )
        jdbc.update(
            """INSERT INTO mail_membership(cache_id,owner_id,account_id,folder_key,folder_path,folder_role,locator_hash,locator_id,received_at,unread,starred)
               VALUES(?,?,?,?,?,'inbox',?,?,?,?,?)""",
            cacheIdWith, ownerId, accId, sha256("INBOX"), "INBOX", sha256(withAttId), withAttId, now, false, false,
        )
        jdbc.update(
            "INSERT INTO sent_attachment(request_id,part_index,cache_id,file_name,file_content) VALUES(?,?,?,?,?)",
            reqId, 0, cacheIdWith, "report.txt", "first-file!".toByteArray(),
        )
        jdbc.update(
            "INSERT INTO sent_attachment(request_id,part_index,cache_id,file_name,file_content) VALUES(?,?,?,?,?)",
            reqId, 1, cacheIdWith, "../report.txt", "second-file!".toByteArray(),
        )

        val zipBytes = mvc.perform(
            get("/api/v1/messages/$withAttId/attachments/zip")
                .header("Authorization", "Bearer $sessionToken"),
        )
            .andExpect(status().isOk)
            .andExpect(header().string("Content-Type", "application/zip"))
            .andExpect(header().string("X-Content-Type-Options", "nosniff"))
            .andReturn().response.contentAsByteArray

        val entries = linkedMapOf<String, String>()
        java.util.zip.ZipInputStream(zipBytes.inputStream()).use { zis ->
            while (true) {
                val entry = zis.nextEntry ?: break
                entries[entry.name] = String(zis.readAllBytes())
                zis.closeEntry()
            }
        }
        assertThat(entries.keys).containsExactly("report.txt", "report (2).txt")
        assertThat(entries["report.txt"]).isEqualTo("first-file!")
        assertThat(entries["report (2).txt"]).isEqualTo("second-file!")

        // Message with no downloadable attachments returns 404
        val summaryNoAtt = summaryWithAtt.copy(id = noAttId, subject = "No files", attachmentNames = emptyList())
        val detailNoAtt = MessageDetail(
            summary = summaryNoAtt, to = summaryNoAtt.to, cc = emptyList(),
            bodyText = "Plain only", bodyHtml = null, attachments = emptyList(),
            contentVersion = MAIL_CONTENT_VERSION,
        )
        val cacheIdNo = sha256(noAttId)
        jdbc.update(
            """INSERT INTO mail_cache(id,owner_id,account_id,conversation_id,received_at,outgoing,blind_copy,detached,search_ready,summary_json,detail_json,participants_json)
               VALUES(?,?,?,?,?,FALSE,FALSE,FALSE,FALSE,?,?,?)""",
            cacheIdNo, ownerId, accId, "conv-zip-2", now,
            mapper.writeValueAsString(summaryNoAtt), mapper.writeValueAsString(detailNoAtt), "[]",
        )
        jdbc.update(
            """INSERT INTO mail_membership(cache_id,owner_id,account_id,folder_key,folder_path,folder_role,locator_hash,locator_id,received_at,unread,starred)
               VALUES(?,?,?,?,?,'inbox',?,?,?,?,?)""",
            cacheIdNo, ownerId, accId, sha256("INBOX"), "INBOX", sha256(noAttId), noAttId, now, false, false,
        )
        mvc.perform(
            get("/api/v1/messages/$noAttId/attachments/zip")
                .header("Authorization", "Bearer $sessionToken")
                .header("Accept-Language", "en"),
        ).andExpect(status().isNotFound)
    }
}
