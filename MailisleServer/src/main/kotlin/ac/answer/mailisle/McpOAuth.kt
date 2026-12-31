package ac.answer.mailisle

import com.fasterxml.jackson.databind.JsonNode
import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.annotation.PostConstruct
import jakarta.servlet.http.HttpServletRequest
import org.jsoup.Jsoup
import org.springframework.http.HttpHeaders
import org.springframework.http.HttpStatus
import org.springframework.http.MediaType
import org.springframework.http.ResponseEntity
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.stereotype.Service
import org.springframework.web.bind.annotation.*
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.net.URI
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.Base64
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.zip.Inflater
import java.util.zip.ZipInputStream
import javax.xml.parsers.DocumentBuilderFactory
import org.w3c.dom.Element
import org.w3c.dom.Node

private const val MCP_OAUTH_ACCESS_PREFIX = "mi_mcp_"
private const val MCP_OAUTH_REFRESH_PREFIX = "mi_mcpr_"
private const val MCP_OAUTH_CODE_TTL_MS = 5 * 60_000L
private const val MCP_OAUTH_ACCESS_TTL_MS = 30L * 86_400_000L
private const val MCP_OAUTH_REFRESH_TTL_MS = 90L * 86_400_000L
private const val MCP_AUDIT_RETENTION_DAYS = 30L
private const val MAX_ATTACHMENT_EXTRACT_BYTES = 5 * 1024 * 1024
private const val MAX_ATTACHMENT_TEXT_CHARS = 60_000

data class McpAuditLogView(
    val id: String,
    val tokenId: String,
    val tokenName: String,
    val tokenPrefix: String,
    val toolName: String,
    val outcome: String,
    val summary: String,
    val durationMs: Int,
    val createdAt: Long,
)

data class McpOAuthGrantView(
    val id: String,
    val clientId: String,
    val clientName: String,
    val tokenPrefix: String,
    val scopes: List<String>,
    val allowedAccountIds: List<String> = emptyList(),
    val createdAt: Long,
    val lastUsedAt: Long?,
    val expiresAt: Long,
)

data class McpOAuthClientInfoView(
    val clientId: String,
    val clientName: String,
    val redirectUri: String,
    val requestedScopes: List<String>,
)

data class McpOAuthApproveInput(
    val clientId: String,
    val redirectUri: String,
    val scopes: List<String>,
    val allowedAccountIds: List<String> = emptyList(),
    val codeChallenge: String,
    val codeChallengeMethod: String = "S256",
    val state: String? = null,
)

@Service
class McpAuditService(private val jdbc: JdbcTemplate) {
    @PostConstruct
    fun init() {
        ensureIndexes(
            jdbc,
            "mcp_audit_log",
            mapOf("idx_mcp_audit_owner_created" to "owner_id, created_at"),
        )
    }

    fun record(
        principal: ApiTokenPrincipal,
        toolName: String,
        outcome: String,
        summary: String,
        durationMs: Int,
        now: Long = System.currentTimeMillis(),
    ) {
        runCatching {
            jdbc.update(
                """INSERT INTO mcp_audit_log(id,owner_id,token_id,token_name,token_prefix,tool_name,outcome,summary,duration_ms,created_at)
                   VALUES(?,?,?,?,?,?,?,?,?,?)""",
                UUID.randomUUID().toString(),
                principal.owner.id,
                principal.tokenId.take(64),
                principal.tokenName.take(100),
                principal.tokenPrefix.take(24),
                toolName.take(64),
                outcome.take(20),
                summary.replace(Regex("[\\r\\n]+"), " ").take(300),
                durationMs.coerceAtLeast(0),
                now,
            )
        }
    }

    fun list(ownerId: String, limit: Int = 30): List<McpAuditLogView> {
        val bounded = limit.coerceIn(1, 100)
        return jdbc.query(
            """SELECT id,token_id,token_name,token_prefix,tool_name,outcome,summary,duration_ms,created_at
               FROM mcp_audit_log WHERE owner_id=? ORDER BY created_at DESC LIMIT ?""",
            { rs, _ ->
                McpAuditLogView(
                    id = rs.getString("id"),
                    tokenId = rs.getString("token_id"),
                    tokenName = rs.getString("token_name"),
                    tokenPrefix = rs.getString("token_prefix"),
                    toolName = rs.getString("tool_name"),
                    outcome = rs.getString("outcome"),
                    summary = rs.getString("summary"),
                    durationMs = rs.getInt("duration_ms"),
                    createdAt = rs.getLong("created_at"),
                )
            },
            ownerId,
            bounded,
        )
    }

    fun pruneOlderThan(cutoffMs: Long = System.currentTimeMillis() - MCP_AUDIT_RETENTION_DAYS * 86_400_000L): Int =
        jdbc.update("DELETE FROM mcp_audit_log WHERE created_at < ?", cutoffMs)
}

@Service
class McpOAuthService(
    private val jdbc: JdbcTemplate,
    private val mapper: ObjectMapper,
) {
    private val lastTouched = ConcurrentHashMap<String, Long>()

    @PostConstruct
    fun init() {
        ensureColumn(jdbc, "mcp_oauth_code", "allowed_account_ids", "VARCHAR(2000)")
        ensureColumn(jdbc, "mcp_oauth_token", "allowed_account_ids", "VARCHAR(2000)")
        ensureIndexes(
            jdbc,
            "mcp_oauth_token",
            mapOf("idx_mcp_oauth_token_owner" to "owner_id, created_at"),
        )
    }

    fun registerClient(clientNameRaw: String?, redirectUrisRaw: List<String>): Map<String, Any> {
        val clientName = clientNameRaw?.trim()?.takeIf { it.isNotEmpty() }?.take(120) ?: "MCP Client"
        val redirectUris = redirectUrisRaw.map { it.trim() }.filter { it.isNotEmpty() }.distinct()
        if (redirectUris.isEmpty() || redirectUris.size > 10) {
            throw ApiException(400, "redirect_uris 必须包含 1 到 10 个有效回调地址")
        }
        redirectUris.forEach { uri ->
            if (!isAllowedRedirectUri(uri)) {
                throw ApiException(400, "不允许的 OAuth 回调地址（仅支持 https 或 localhost）")
            }
        }
        val clientId = "mi_cli_${randomToken().take(24)}"
        val now = System.currentTimeMillis()
        jdbc.update(
            "INSERT INTO mcp_oauth_client(client_id,client_name,redirect_uris_json,created_at) VALUES(?,?,?,?)",
            clientId,
            clientName,
            mapper.writeValueAsString(redirectUris),
            now,
        )
        return mapOf(
            "client_id" to clientId,
            "client_name" to clientName,
            "redirect_uris" to redirectUris,
            "grant_types" to listOf("authorization_code", "refresh_token"),
            "response_types" to listOf("code"),
            "token_endpoint_auth_method" to "none",
            "client_id_issued_at" to (now / 1000L),
        )
    }

    fun validateAuthorizeRequest(
        clientId: String,
        redirectUri: String,
        scopeRaw: String?,
        codeChallenge: String,
        codeChallengeMethod: String,
    ): McpOAuthClientInfoView {
        val client = findClient(clientId) ?: throw ApiException(400, "未知的 OAuth 客户端")
        if (redirectUri !in client.redirectUris) {
            throw ApiException(400, "回调地址与已注册客户端不匹配")
        }
        if (codeChallengeMethod != "S256" || codeChallenge.length !in 43..128) {
            throw ApiException(400, "MCP OAuth 2.1 要求使用 PKCE S256")
        }
        val requested = parseOAuthScopes(scopeRaw).ifEmpty { ApiTokenScopes.DEFAULT }
        return McpOAuthClientInfoView(
            clientId = client.clientId,
            clientName = client.clientName,
            redirectUri = redirectUri,
            requestedScopes = requested,
        )
    }

    fun approve(ownerId: String, input: McpOAuthApproveInput): String {
        val client = findClient(input.clientId.trim()) ?: throw ApiException(400, "未知的 OAuth 客户端")
        val redirectUri = input.redirectUri.trim()
        if (redirectUri !in client.redirectUris) {
            throw ApiException(400, "回调地址与已注册客户端不匹配")
        }
        val challenge = input.codeChallenge.trim()
        if (input.codeChallengeMethod != "S256" || challenge.length !in 43..128) {
            throw ApiException(400, "MCP OAuth 2.1 要求使用 PKCE S256")
        }
        val scopes = input.scopes
            .map { it.trim().lowercase(Locale.ROOT) }
            .filter { it in ApiTokenScopes.ALL }
            .distinct()
        if (scopes.isEmpty()) {
            throw ApiException(400, "权限范围无效，仅支持 read、triage、draft、send")
        }
        val normalizedAccounts = normalizeAndVerifyAccountIds(ownerId, input.allowedAccountIds, jdbc)
        val accountsCsv = normalizedAccounts.takeIf { it.isNotEmpty() }?.joinToString(",")

        val code = "mi_code_${randomToken()}"
        val now = System.currentTimeMillis()
        jdbc.update(
            """INSERT INTO mcp_oauth_code(code_hash,client_id,owner_id,redirect_uri,scopes,allowed_account_ids,code_challenge,code_challenge_method,expires_at,used)
               VALUES(?,?,?,?,?,?,?,?,?,FALSE)""",
            sha256(code),
            client.clientId,
            ownerId,
            redirectUri,
            scopes.joinToString(","),
            accountsCsv,
            challenge,
            "S256",
            now + MCP_OAUTH_CODE_TTL_MS,
        )

        val sep = if (redirectUri.contains('?')) '&' else '?'
        val encodedCode = URLEncoder.encode(code, StandardCharsets.UTF_8)
        val statePart = input.state?.takeIf { it.isNotEmpty() }?.let {
            "&state=${URLEncoder.encode(it, StandardCharsets.UTF_8)}"
        }.orEmpty()
        return "$redirectUri${sep}code=$encodedCode$statePart"
    }

    fun exchangeAuthorizationCode(
        clientId: String,
        redirectUri: String,
        code: String,
        codeVerifier: String,
    ): Map<String, Any> {
        if (code.isBlank() || codeVerifier.length !in 43..128) {
            throw ApiException(400, "invalid_grant")
        }
        val hash = sha256(code)
        val row = jdbc.query(
            """SELECT client_id,owner_id,redirect_uri,scopes,allowed_account_ids,code_challenge,code_challenge_method,expires_at,used
               FROM mcp_oauth_code WHERE code_hash=?""",
            { rs, _ ->
                CodeRow(
                    clientId = rs.getString("client_id"),
                    ownerId = rs.getString("owner_id"),
                    redirectUri = rs.getString("redirect_uri"),
                    scopes = rs.getString("scopes"),
                    allowedAccountIds = rs.getString("allowed_account_ids"),
                    codeChallenge = rs.getString("code_challenge"),
                    codeChallengeMethod = rs.getString("code_challenge_method"),
                    expiresAt = rs.getLong("expires_at"),
                    used = rs.getBoolean("used"),
                )
            },
            hash,
        ).firstOrNull() ?: throw ApiException(400, "invalid_grant")

        val now = System.currentTimeMillis()
        if (row.used || row.expiresAt <= now || row.clientId != clientId || row.redirectUri != redirectUri) {
            throw ApiException(400, "invalid_grant")
        }
        val computed = pkceS256(codeVerifier)
        if (!MessageDigest.isEqual(computed.toByteArray(StandardCharsets.US_ASCII), row.codeChallenge.toByteArray(StandardCharsets.US_ASCII))) {
            throw ApiException(400, "invalid_grant")
        }

        val marked = jdbc.update("UPDATE mcp_oauth_code SET used=TRUE WHERE code_hash=? AND used=FALSE", hash)
        if (marked != 1) throw ApiException(400, "invalid_grant")

        val clientName = findClient(row.clientId)?.clientName ?: "MCP Client"
        return issueTokenPair(row.ownerId, row.clientId, clientName, row.scopes, row.allowedAccountIds, now)
    }

    fun exchangeRefreshToken(clientId: String, refreshToken: String): Map<String, Any> {
        if (!refreshToken.startsWith(MCP_OAUTH_REFRESH_PREFIX)) {
            throw ApiException(400, "invalid_grant")
        }
        val hash = sha256(refreshToken)
        val now = System.currentTimeMillis()
        val row = jdbc.query(
            """SELECT id,owner_id,client_id,client_name,scopes,refresh_expires_at,revoked
               FROM mcp_oauth_token WHERE refresh_token_hash=?""",
            { rs, _ ->
                RefreshRow(
                    id = rs.getString("id"),
                    ownerId = rs.getString("owner_id"),
                    clientId = rs.getString("client_id"),
                    clientName = rs.getString("client_name"),
                    scopes = rs.getString("scopes"),
                    refreshExpiresAt = rs.getLong("refresh_expires_at"),
                    revoked = rs.getBoolean("revoked"),
                )
            },
            hash,
        ).firstOrNull() ?: throw ApiException(400, "invalid_grant")

        if (row.revoked || row.refreshExpiresAt <= now || (clientId.isNotBlank() && row.clientId != clientId)) {
            throw ApiException(400, "invalid_grant")
        }

        val newAccess = MCP_OAUTH_ACCESS_PREFIX + randomToken()
        val newRefresh = MCP_OAUTH_REFRESH_PREFIX + randomToken()
        val updated = jdbc.update(
            """UPDATE mcp_oauth_token
               SET token_prefix=?, access_token_hash=?, refresh_token_hash=?, last_used_at=?, expires_at=?, refresh_expires_at=?
               WHERE id=? AND revoked=FALSE AND refresh_token_hash=?""",
            newAccess.take(14),
            sha256(newAccess),
            sha256(newRefresh),
            now,
            now + MCP_OAUTH_ACCESS_TTL_MS,
            now + MCP_OAUTH_REFRESH_TTL_MS,
            row.id,
            hash,
        )
        if (updated != 1) throw ApiException(400, "invalid_grant")

        return mapOf(
            "access_token" to newAccess,
            "token_type" to "Bearer",
            "expires_in" to (MCP_OAUTH_ACCESS_TTL_MS / 1000L),
            "refresh_token" to newRefresh,
            "scope" to row.scopes.split(',').filter { it.isNotBlank() }.joinToString(" "),
        )
    }

    fun authenticateAccessToken(rawToken: String?): ApiTokenPrincipal? {
        if (rawToken.isNullOrBlank() || !rawToken.startsWith(MCP_OAUTH_ACCESS_PREFIX) || rawToken.length > 256) {
            return null
        }
        val hash = sha256(rawToken)
        val now = System.currentTimeMillis()
        val row = jdbc.query(
            """SELECT id,owner_id,client_name,token_prefix,scopes,allowed_account_ids,expires_at,revoked
               FROM mcp_oauth_token WHERE access_token_hash=?""",
            { rs, _ ->
                AccessRow(
                    id = rs.getString("id"),
                    ownerId = rs.getString("owner_id"),
                    clientName = rs.getString("client_name"),
                    tokenPrefix = rs.getString("token_prefix"),
                    scopes = rs.getString("scopes"),
                    allowedAccountIds = rs.getString("allowed_account_ids"),
                    expiresAt = rs.getLong("expires_at"),
                    revoked = rs.getBoolean("revoked"),
                )
            },
            hash,
        ).firstOrNull() ?: return null

        if (row.revoked || row.expiresAt <= now) return null

        val owner = jdbc.query(
            "SELECT id,username FROM app_owner WHERE id=?",
            { rs, _ -> Owner(rs.getString("id"), rs.getString("username")) },
            row.ownerId,
        ).firstOrNull() ?: return null

        val prevTouch = lastTouched[row.id] ?: 0L
        if (now - prevTouch >= 60_000L) {
            lastTouched[row.id] = now
            runCatching { jdbc.update("UPDATE mcp_oauth_token SET last_used_at=? WHERE id=?", now, row.id) }
            if (lastTouched.size > 5000) lastTouched.clear()
        }

        val scopes = row.scopes.split(',').map { it.trim() }.filter { it in ApiTokenScopes.ALL }.toSet()
        return ApiTokenPrincipal(
            owner = owner,
            tokenId = row.id,
            tokenName = "${row.clientName} (OAuth)",
            tokenPrefix = row.tokenPrefix,
            scopes = scopes,
            allowedAccountIds = parseAccountIds(row.allowedAccountIds).toSet(),
        )
    }

    fun listGrants(ownerId: String): List<McpOAuthGrantView> = jdbc.query(
        """SELECT id,client_id,client_name,token_prefix,scopes,allowed_account_ids,created_at,last_used_at,expires_at
           FROM mcp_oauth_token WHERE owner_id=? AND revoked=FALSE ORDER BY created_at DESC""",
        { rs, _ ->
            McpOAuthGrantView(
                id = rs.getString("id"),
                clientId = rs.getString("client_id"),
                clientName = rs.getString("client_name"),
                tokenPrefix = rs.getString("token_prefix"),
                scopes = rs.getString("scopes").split(',').map { it.trim() }.filter { it in ApiTokenScopes.ALL },
                allowedAccountIds = parseAccountIds(rs.getString("allowed_account_ids")),
                createdAt = rs.getLong("created_at"),
                lastUsedAt = rs.getObject("last_used_at")?.let { (it as Number).toLong() },
                expiresAt = rs.getLong("expires_at"),
            )
        },
        ownerId,
    )

    fun revokeGrant(ownerId: String, id: String) {
        val updated = jdbc.update(
            "UPDATE mcp_oauth_token SET revoked=TRUE WHERE id=? AND owner_id=? AND revoked=FALSE",
            id,
            ownerId,
        )
        if (updated == 0) throw ApiException(404, "OAuth 授权不存在")
        lastTouched.remove(id)
    }

    fun pruneExpired(now: Long = System.currentTimeMillis()): Int {
        val codes = jdbc.update("DELETE FROM mcp_oauth_code WHERE expires_at < ? OR used=TRUE", now)
        val tokens = jdbc.update("DELETE FROM mcp_oauth_token WHERE revoked=TRUE OR refresh_expires_at < ?", now)
        return codes + tokens
    }

    private fun issueTokenPair(
        ownerId: String,
        clientId: String,
        clientName: String,
        scopesCsv: String,
        allowedAccountIdsCsv: String?,
        now: Long,
    ): Map<String, Any> {
        val id = UUID.randomUUID().toString()
        val access = MCP_OAUTH_ACCESS_PREFIX + randomToken()
        val refresh = MCP_OAUTH_REFRESH_PREFIX + randomToken()
        jdbc.update(
            """INSERT INTO mcp_oauth_token(id,owner_id,client_id,client_name,token_prefix,access_token_hash,refresh_token_hash,scopes,allowed_account_ids,created_at,last_used_at,expires_at,refresh_expires_at,revoked)
               VALUES(?,?,?,?,?,?,?,?,?,?,NULL,?,?,FALSE)""",
            id,
            ownerId,
            clientId,
            clientName,
            access.take(14),
            sha256(access),
            sha256(refresh),
            scopesCsv,
            allowedAccountIdsCsv,
            now,
            now + MCP_OAUTH_ACCESS_TTL_MS,
            now + MCP_OAUTH_REFRESH_TTL_MS,
        )
        return mapOf(
            "access_token" to access,
            "token_type" to "Bearer",
            "expires_in" to (MCP_OAUTH_ACCESS_TTL_MS / 1000L),
            "refresh_token" to refresh,
            "scope" to scopesCsv.split(',').filter { it.isNotBlank() }.joinToString(" "),
        )
    }

    private fun findClient(clientId: String): ClientRow? = jdbc.query(
        "SELECT client_id,client_name,redirect_uris_json FROM mcp_oauth_client WHERE client_id=?",
        { rs, _ ->
            val uris = runCatching {
                mapper.readTree(rs.getString("redirect_uris_json")).map { it.asText() }
            }.getOrDefault(emptyList())
            ClientRow(rs.getString("client_id"), rs.getString("client_name"), uris)
        },
        clientId,
    ).firstOrNull()

    private fun parseOAuthScopes(raw: String?): List<String> =
        raw.orEmpty()
            .split(Regex("[\\s,]+"))
            .map { it.trim().lowercase(Locale.ROOT) }
            .filter { it in ApiTokenScopes.ALL }
            .distinct()

    private fun isAllowedRedirectUri(uri: String): Boolean {
        if (uri.length > 500 || uri.contains('#')) return false
        val parsed = runCatching { URI(uri) }.getOrNull() ?: return false
        val scheme = parsed.scheme?.lowercase(Locale.ROOT) ?: return false
        val host = parsed.host?.lowercase(Locale.ROOT) ?: return false
        if (scheme == "https") return host.isNotBlank()
        if (scheme == "http") return host == "localhost" || host == "127.0.0.1" || host == "[::1]"
        return false
    }

    private fun pkceS256(verifier: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray(StandardCharsets.US_ASCII))
        return Base64.getUrlEncoder().withoutPadding().encodeToString(digest)
    }

    private data class ClientRow(val clientId: String, val clientName: String, val redirectUris: List<String>)
    private data class CodeRow(
        val clientId: String,
        val ownerId: String,
        val redirectUri: String,
        val scopes: String,
        val allowedAccountIds: String?,
        val codeChallenge: String,
        val codeChallengeMethod: String,
        val expiresAt: Long,
        val used: Boolean,
    )
    private data class RefreshRow(
        val id: String,
        val ownerId: String,
        val clientId: String,
        val clientName: String,
        val scopes: String,
        val refreshExpiresAt: Long,
        val revoked: Boolean,
    )
    private data class AccessRow(
        val id: String,
        val ownerId: String,
        val clientName: String,
        val tokenPrefix: String,
        val scopes: String,
        val allowedAccountIds: String?,
        val expiresAt: Long,
        val revoked: Boolean,
    )
}

internal fun requestOrigin(request: HttpServletRequest): String {
    val proto = request.getHeader("X-Forwarded-Proto")?.substringBefore(',')?.trim()?.takeIf { it == "http" || it == "https" }
        ?: request.scheme
    val host = request.getHeader("X-Forwarded-Host")?.substringBefore(',')?.trim()?.takeIf { it.isNotBlank() }
        ?: buildString {
            append(request.serverName)
            val standardPort = (proto == "https" && request.serverPort == 443) || (proto == "http" && request.serverPort == 80)
            if (!standardPort) append(':').append(request.serverPort)
        }
    return "$proto://$host"
}

internal fun resolvePublicWebOrigin(properties: MailProperties, request: HttpServletRequest): String {
    val configured = properties.publicWebUrl.trim().trimEnd('/')
    if (configured.startsWith("http://") || configured.startsWith("https://")) return configured
    val cors = properties.corsOrigins.firstOrNull { it.startsWith("https://") }
        ?: properties.corsOrigins.firstOrNull { it.startsWith("http://") }
    if (!cors.isNullOrBlank()) return cors.trimEnd('/')
    return requestOrigin(request)
}

@RestController
class McpOAuthWellKnownController {
    @GetMapping(
        "/.well-known/oauth-protected-resource",
        "/.well-known/oauth-protected-resource/api/v1/mcp",
        produces = [MediaType.APPLICATION_JSON_VALUE],
    )
    fun protectedResource(request: HttpServletRequest): Map<String, Any> {
        val origin = requestOrigin(request)
        return mapOf(
            "resource" to "$origin/api/v1/mcp",
            "authorization_servers" to listOf(origin),
            "scopes_supported" to ApiTokenScopes.ALL.toList(),
            "bearer_methods_supported" to listOf("header"),
        )
    }

    @GetMapping(
        "/.well-known/oauth-protected-resource/api/v1/mcp/oauth",
        produces = [MediaType.APPLICATION_JSON_VALUE],
    )
    fun protectedOAuthResource(request: HttpServletRequest): Map<String, Any> {
        val origin = requestOrigin(request)
        return mapOf(
            "resource" to "$origin/api/v1/mcp/oauth",
            "authorization_servers" to listOf(origin),
            "scopes_supported" to ApiTokenScopes.ALL.toList(),
            "bearer_methods_supported" to listOf("header"),
        )
    }

    @GetMapping(
        "/.well-known/oauth-authorization-server",
        "/.well-known/openid-configuration",
        produces = [MediaType.APPLICATION_JSON_VALUE],
    )
    fun authorizationServer(request: HttpServletRequest): Map<String, Any> {
        val origin = requestOrigin(request)
        return mapOf(
            "issuer" to origin,
            "authorization_endpoint" to "$origin/api/v1/oauth/mcp/authorize",
            "token_endpoint" to "$origin/api/v1/oauth/mcp/token",
            "registration_endpoint" to "$origin/api/v1/oauth/mcp/register",
            "response_types_supported" to listOf("code"),
            "grant_types_supported" to listOf("authorization_code", "refresh_token"),
            "code_challenge_methods_supported" to listOf("S256"),
            "token_endpoint_auth_methods_supported" to listOf("none"),
            "scopes_supported" to ApiTokenScopes.ALL.toList(),
        )
    }
}

@RestController
@RequestMapping("/api/v1/oauth/mcp")
class McpOAuthController(
    private val oauth: McpOAuthService,
    private val properties: MailProperties,
    private val mapper: ObjectMapper,
) {
    private val registerLimiter = OwnerRateLimiter(perMinute = 20, perDay = 200)

    @PostMapping("/register", consumes = [MediaType.APPLICATION_JSON_VALUE], produces = [MediaType.APPLICATION_JSON_VALUE])
    fun register(@RequestBody body: JsonNode, request: HttpServletRequest): ResponseEntity<Any> {
        if (!registerLimiter.allow("dcr:${request.remoteAddr ?: "unknown"}")) {
            return ResponseEntity.status(HttpStatus.TOO_MANY_REQUESTS)
                .body(mapOf("error" to "too_many_requests", "error_description" to "Rate limit exceeded"))
        }
        val name = body.path("client_name").asText("").ifBlank { null }
        val uris = body.path("redirect_uris").takeIf { it.isArray }?.map { it.asText() }.orEmpty()
        return ResponseEntity.status(HttpStatus.CREATED).body(oauth.registerClient(name, uris))
    }

    @GetMapping("/authorize")
    fun authorize(
        @RequestParam("client_id") clientId: String,
        @RequestParam("redirect_uri") redirectUri: String,
        @RequestParam("response_type", defaultValue = "code") responseType: String,
        @RequestParam("scope", required = false) scope: String?,
        @RequestParam("state", required = false) state: String?,
        @RequestParam("code_challenge") codeChallenge: String,
        @RequestParam("code_challenge_method", defaultValue = "S256") codeChallengeMethod: String,
        request: HttpServletRequest,
    ): ResponseEntity<Void> {
        if (responseType != "code") throw ApiException(400, "仅支持 response_type=code")
        val info = oauth.validateAuthorizeRequest(clientId, redirectUri, scope, codeChallenge, codeChallengeMethod)
        val webOrigin = resolvePublicWebOrigin(properties, request)
        val params = linkedMapOf(
            "client_id" to info.clientId,
            "redirect_uri" to info.redirectUri,
            "scope" to info.requestedScopes.joinToString(" "),
            "code_challenge" to codeChallenge,
            "code_challenge_method" to codeChallengeMethod,
        )
        if (!state.isNullOrBlank()) params["state"] = state
        val query = params.entries.joinToString("&") { (k, v) ->
            "${URLEncoder.encode(k, StandardCharsets.UTF_8)}=${URLEncoder.encode(v, StandardCharsets.UTF_8)}"
        }
        return ResponseEntity.status(HttpStatus.FOUND)
            .header(HttpHeaders.LOCATION, "$webOrigin/oauth/mcp?$query")
            .build()
    }

    @GetMapping("/client-info")
    fun clientInfo(
        @RequestParam("client_id") clientId: String,
        @RequestParam("redirect_uri") redirectUri: String,
        @RequestParam("scope", required = false) scope: String?,
        @RequestParam("code_challenge") codeChallenge: String,
        @RequestParam("code_challenge_method", defaultValue = "S256") codeChallengeMethod: String,
    ): ApiResponse<McpOAuthClientInfoView> =
        ApiResponse(data = oauth.validateAuthorizeRequest(clientId, redirectUri, scope, codeChallenge, codeChallengeMethod))

    @PostMapping("/approve")
    fun approve(@RequestBody input: McpOAuthApproveInput, request: HttpServletRequest): ApiResponse<Map<String, String>> =
        ApiResponse(data = mapOf("redirectUrl" to oauth.approve(owner(request).id, input)))

    @PostMapping("/token", produces = [MediaType.APPLICATION_JSON_VALUE])
    fun token(request: HttpServletRequest): ResponseEntity<Any> {
        val params = readTokenParams(request)
        val grantType = params["grant_type"].orEmpty()
        return try {
            val payload = when (grantType) {
                "authorization_code" -> oauth.exchangeAuthorizationCode(
                    clientId = params["client_id"].orEmpty(),
                    redirectUri = params["redirect_uri"].orEmpty(),
                    code = params["code"].orEmpty(),
                    codeVerifier = params["code_verifier"].orEmpty(),
                )
                "refresh_token" -> oauth.exchangeRefreshToken(
                    clientId = params["client_id"].orEmpty(),
                    refreshToken = params["refresh_token"].orEmpty(),
                )
                else -> return ResponseEntity.badRequest()
                    .body(mapOf("error" to "unsupported_grant_type", "error_description" to "Unsupported grant_type"))
            }
            ResponseEntity.ok(payload)
        } catch (err: ApiException) {
            ResponseEntity.status(HttpStatus.BAD_REQUEST)
                .body(mapOf("error" to "invalid_grant", "error_description" to err.message))
        }
    }

    @GetMapping("/grants")
    fun grants(request: HttpServletRequest): ApiResponse<List<McpOAuthGrantView>> =
        ApiResponse(data = oauth.listGrants(owner(request).id))

    @DeleteMapping("/grants/{id}")
    fun revokeGrant(@PathVariable id: String, request: HttpServletRequest): ApiResponse<Boolean> {
        oauth.revokeGrant(owner(request).id, id)
        return ApiResponse(data = true)
    }

    private fun readTokenParams(request: HttpServletRequest): Map<String, String> {
        val contentType = request.contentType?.lowercase(Locale.ROOT).orEmpty()
        if (contentType.contains("application/json")) {
            val node = runCatching { mapper.readTree(request.inputStream) }.getOrNull() ?: return emptyMap()
            return buildMap {
                node.properties().forEach { (k, v) -> put(k, v.asText("")) }
            }
        }
        return request.parameterMap.mapValues { (_, values) -> values.firstOrNull().orEmpty() }
    }
}

/**
 * Zero-dependency safe plain-text extractor for common email attachments used by MCP `read_attachment_text`.
 * Supports plain text, CSV, Markdown, JSON, XML, ICS, HTML, and uncompressed / FlateDecode PDFs.
 */
internal object AttachmentTextExtractor {
    data class ExtractedText(val contentType: String, val text: String, val truncated: Boolean, val note: String? = null)

    private val plainExtensions = setOf("txt", "csv", "tsv", "md", "markdown", "json", "xml", "ics", "ical", "log", "yaml", "yml", "ini", "conf", "sql")

    fun extract(download: AttachmentDownload, contentTypeHint: String? = null): ExtractedText {
        if (download.bytes.size > MAX_ATTACHMENT_EXTRACT_BYTES) {
            throw ApiException(413, "附件超过 5 MB 文本提取限制")
        }
        val detected = contentTypeHint?.takeIf { it.isNotBlank() }
            ?: org.springframework.http.MediaTypeFactory.getMediaType(download.name)
                .orElse(MediaType.APPLICATION_OCTET_STREAM).toString()
        val contentType = detected.substringBefore(';').trim().lowercase(Locale.ROOT)
        val ext = download.name.substringAfterLast('.', "").lowercase(Locale.ROOT)

        val rawText: String
        var note: String? = null

        when {
            contentType == "text/html" || ext == "html" || ext == "htm" -> {
                rawText = Jsoup.parse(String(download.bytes, StandardCharsets.UTF_8)).text()
            }
            contentType.startsWith("text/") ||
                contentType == "application/json" ||
                contentType == "application/xml" ||
                contentType == "application/ics" ||
                contentType == "text/calendar" ||
                ext in plainExtensions -> {
                rawText = String(download.bytes, StandardCharsets.UTF_8)
            }
            contentType == "application/pdf" || ext == "pdf" -> {
                val extracted = extractPdfText(download.bytes)
                if (extracted.isBlank()) {
                    rawText = ""
                    note = "PDF contains no extractable text layer (it may be scanned/image-only or encrypted)."
                } else {
                    rawText = extracted
                }
            }
            contentType == "application/vnd.openxmlformats-officedocument.wordprocessingml.document" || ext == "docx" -> {
                val extracted = extractDocxText(download.bytes)
                if (extracted.isBlank()) {
                    rawText = ""
                    note = "DOCX contains no extractable text."
                } else {
                    rawText = extracted
                }
            }
            contentType == "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" || ext == "xlsx" -> {
                val extracted = extractXlsxText(download.bytes)
                if (extracted.isBlank()) {
                    rawText = ""
                    note = "XLSX contains no extractable cell text."
                } else {
                    rawText = extracted
                }
            }
            else -> {
                throw ApiException(415, "暂不支持提取此附件类型的文本: $contentType")
            }
        }

        val cleaned = rawText.replace("\u0000", "").trim()
        val truncated = cleaned.length > MAX_ATTACHMENT_TEXT_CHARS
        return ExtractedText(
            contentType = contentType,
            text = if (truncated) cleaned.take(MAX_ATTACHMENT_TEXT_CHARS) else cleaned,
            truncated = truncated,
            note = note,
        )
    }

    internal fun extractPdfText(bytes: ByteArray): String {
        val raw = String(bytes, StandardCharsets.ISO_8859_1)
        val chunks = mutableListOf<String>()

        // 1. Inspect uncompressed text operators directly (rare but valid PDFs).
        collectPdfTextOperators(raw, chunks)

        // 2. Inspect FlateDecode streams safely with bounded decompression.
        var pos = 0
        while (pos < raw.length && chunks.sumOf { it.length } < MAX_ATTACHMENT_TEXT_CHARS * 2) {
            val streamIdx = raw.indexOf("stream", pos)
            if (streamIdx < 0) break
            var dataStart = streamIdx + 6
            if (dataStart < raw.length && raw[dataStart] == '\r') dataStart++
            if (dataStart < raw.length && raw[dataStart] == '\n') dataStart++
            val endIdx = raw.indexOf("endstream", dataStart)
            if (endIdx < 0) break
            val headerStart = (streamIdx - 300).coerceAtLeast(0)
            val dictWindow = raw.substring(headerStart, streamIdx)
            val streamBytes = bytes.copyOfRange(dataStart, endIdx)
            val decoded = if (dictWindow.contains("FlateDecode")) inflateBounded(streamBytes) else streamBytes
            if (decoded != null && decoded.isNotEmpty()) {
                collectPdfTextOperators(String(decoded, StandardCharsets.ISO_8859_1), chunks)
            }
            pos = endIdx + 9
        }

        return chunks.joinToString("\n").replace(Regex("[ \\t]+"), " ").replace(Regex("\\n{3,}"), "\n\n").trim()
    }

    private fun inflateBounded(compressed: ByteArray): ByteArray? {
        val inflater = Inflater()
        return try {
            inflater.setInput(compressed)
            val out = ByteArrayOutputStream()
            val buf = ByteArray(4096)
            var total = 0
            while (!inflater.finished() && total < 2 * 1024 * 1024) {
                val n = inflater.inflate(buf)
                if (n <= 0) {
                    if (inflater.needsInput() || inflater.needsDictionary()) break
                } else {
                    out.write(buf, 0, n)
                    total += n
                }
            }
            out.toByteArray()
        } catch (_: Exception) {
            null
        } finally {
            inflater.end()
        }
    }

    private fun collectPdfTextOperators(content: String, out: MutableList<String>) {
        if (!content.contains("BT") && !content.contains("Tj") && !content.contains("TJ")) return
        val line = StringBuilder()
        var i = 0
        while (i < content.length) {
            val ch = content[i]
            if (ch == '(') {
                val (decoded, next) = readPdfLiteralString(content, i + 1)
                val after = skipWs(content, next)
                if (content.startsWith("Tj", after) || content.startsWith("'", after) || content.startsWith("\"", after)) {
                    line.append(decoded)
                    if (content.startsWith("'", after)) line.append('\n')
                }
                i = next
            } else if (ch == '[') {
                val endBracket = findMatchingPdfArrayEnd(content, i + 1)
                if (endBracket > i) {
                    val after = skipWs(content, endBracket + 1)
                    if (content.startsWith("TJ", after)) {
                        extractPdfArrayText(content.substring(i + 1, endBracket), line)
                    }
                    i = endBracket + 1
                } else {
                    i++
                }
            } else if (ch == 'E' && i + 1 < content.length && content[i + 1] == 'T') {
                val text = line.toString().trim()
                if (text.isNotEmpty()) out.add(text)
                line.setLength(0)
                i += 2
            } else if ((ch == 'T' && i + 1 < content.length && (content[i + 1] == 'd' || content[i + 1] == 'D' || content[i + 1] == '*'))) {
                if (line.isNotEmpty() && !line.endsWith('\n')) line.append('\n')
                i += 2
            } else {
                i++
            }
        }
        val tail = line.toString().trim()
        if (tail.isNotEmpty()) out.add(tail)
    }

    private fun extractPdfArrayText(arrayBody: String, out: StringBuilder) {
        var i = 0
        while (i < arrayBody.length) {
            if (arrayBody[i] == '(') {
                val (decoded, next) = readPdfLiteralString(arrayBody, i + 1)
                out.append(decoded)
                i = next
            } else if (arrayBody[i] == '<') {
                val close = arrayBody.indexOf('>', i + 1)
                if (close > i) {
                    out.append(decodePdfHexString(arrayBody.substring(i + 1, close)))
                    i = close + 1
                } else {
                    i++
                }
            } else {
                i++
            }
        }
    }

    private fun findMatchingPdfArrayEnd(s: String, start: Int): Int {
        var i = start
        var inParen = 0
        while (i < s.length) {
            val c = s[i]
            if (c == '\\' && inParen > 0) {
                i += 2
                continue
            }
            if (c == '(') inParen++
            else if (c == ')' && inParen > 0) inParen--
            else if (c == ']' && inParen == 0) return i
            i++
        }
        return -1
    }

    private fun readPdfLiteralString(s: String, start: Int): Pair<String, Int> {
        val sb = StringBuilder()
        var i = start
        var depth = 1
        while (i < s.length && depth > 0) {
            val c = s[i]
            if (c == '\\' && i + 1 < s.length) {
                val n = s[i + 1]
                when (n) {
                    'n' -> { sb.append('\n'); i += 2 }
                    'r' -> { sb.append('\r'); i += 2 }
                    't' -> { sb.append('\t'); i += 2 }
                    'b' -> { sb.append('\b'); i += 2 }
                    'f' -> { sb.append('\u000C'); i += 2 }
                    '(', ')', '\\' -> { sb.append(n); i += 2 }
                    in '0'..'7' -> {
                        var oct = 0
                        var k = 0
                        while (k < 3 && i + 1 + k < s.length && s[i + 1 + k] in '0'..'7') {
                            oct = oct * 8 + (s[i + 1 + k] - '0')
                            k++
                        }
                        sb.append(oct.toChar())
                        i += 1 + k
                    }
                    else -> { sb.append(n); i += 2 }
                }
            } else if (c == '(') {
                depth++
                sb.append(c)
                i++
            } else if (c == ')') {
                depth--
                if (depth > 0) sb.append(c)
                i++
            } else {
                sb.append(c)
                i++
            }
        }
        return sb.toString() to i
    }

    private fun decodePdfHexString(hex: String): String {
        val clean = hex.filter { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }
        val padded = if (clean.length % 2 == 1) "${clean}0" else clean
        val bytes = ByteArray(padded.length / 2) { idx ->
            padded.substring(idx * 2, idx * 2 + 2).toInt(16).toByte()
        }
        return if (bytes.size >= 2 && bytes[0] == 0xFE.toByte() && bytes[1] == 0xFF.toByte()) {
            String(bytes, 2, bytes.size - 2, StandardCharsets.UTF_16BE)
        } else {
            String(bytes, StandardCharsets.ISO_8859_1)
        }
    }

    private fun skipWs(s: String, start: Int): Int {
        var i = start
        while (i < s.length && s[i].isWhitespace()) i++
        return i
    }

    private const val MAX_OOXML_ENTRIES = 64
    private const val MAX_OOXML_ENTRY_BYTES = 2 * 1024 * 1024
    private const val MAX_OOXML_TOTAL_BYTES = 8 * 1024 * 1024

    private fun readZipXmlEntries(bytes: ByteArray, filter: (String) -> Boolean): Map<String, ByteArray> {
        val result = linkedMapOf<String, ByteArray>()
        var entryCount = 0
        var totalBytes = 0
        ZipInputStream(ByteArrayInputStream(bytes)).use { zis ->
            while (true) {
                val entry = zis.nextEntry ?: break
                entryCount++
                if (entryCount > MAX_OOXML_ENTRIES) break
                val name = entry.name.replace('\\', '/').trimStart('/')
                if (!entry.isDirectory && !name.contains("..") && filter(name)) {
                    val out = ByteArrayOutputStream()
                    val buf = ByteArray(4096)
                    var entryBytes = 0
                    while (true) {
                        val n = zis.read(buf)
                        if (n <= 0) break
                        entryBytes += n
                        totalBytes += n
                        if (entryBytes > MAX_OOXML_ENTRY_BYTES || totalBytes > MAX_OOXML_TOTAL_BYTES) {
                            throw ApiException(413, "附件解压后超出安全大小限制")
                        }
                        out.write(buf, 0, n)
                    }
                    result[name] = out.toByteArray()
                }
                zis.closeEntry()
            }
        }
        return result
    }

    private fun parseSecureXml(bytes: ByteArray): Element {
        val factory = DocumentBuilderFactory.newInstance().apply {
            isNamespaceAware = true
            isXIncludeAware = false
            isExpandEntityReferences = false
            setFeature("http://apache.org/xml/features/disallow-doctype-decl", true)
            setFeature("http://xml.org/sax/features/external-general-entities", false)
            setFeature("http://xml.org/sax/features/external-parameter-entities", false)
            setFeature("http://apache.org/xml/features/nonvalidating/load-external-dtd", false)
        }
        return factory.newDocumentBuilder().parse(ByteArrayInputStream(bytes)).documentElement
    }

    internal fun extractDocxText(bytes: ByteArray): String {
        val entries = runCatching {
            readZipXmlEntries(bytes) { name ->
                name == "word/document.xml" ||
                    (name.startsWith("word/header") && name.endsWith(".xml")) ||
                    (name.startsWith("word/footer") && name.endsWith(".xml"))
            }
        }.getOrElse { err ->
            if (err is ApiException) throw err
            return ""
        }
        val ordered = buildList {
            entries.keys.filter { it.startsWith("word/header") }.sorted().forEach { add(it) }
            if ("word/document.xml" in entries) add("word/document.xml")
            entries.keys.filter { it.startsWith("word/footer") }.sorted().forEach { add(it) }
        }
        val lines = mutableListOf<String>()
        for (name in ordered) {
            val root = runCatching { parseSecureXml(entries.getValue(name)) }.getOrNull() ?: continue
            collectDocxBlocks(root, lines)
        }
        return lines.joinToString("\n").replace(Regex("\\n{3,}"), "\n\n").trim()
    }

    private fun collectDocxBlocks(node: Node, out: MutableList<String>) {
        if (out.sumOf { it.length } > MAX_ATTACHMENT_TEXT_CHARS * 2) return
        val children = node.childNodes
        for (i in 0 until children.length) {
            val child = children.item(i)
            if (child.nodeType != Node.ELEMENT_NODE) continue
            when (child.localName) {
                "tr" -> {
                    val cells = mutableListOf<String>()
                    val trChildren = child.childNodes
                    for (j in 0 until trChildren.length) {
                        val cell = trChildren.item(j)
                        if (cell.nodeType == Node.ELEMENT_NODE && cell.localName == "tc") {
                            val cellBuf = StringBuilder()
                            collectDocxInline(cell, cellBuf)
                            cells.add(cellBuf.toString().replace(Regex("\\s+"), " ").trim())
                        }
                    }
                    val rowLine = cells.joinToString(" | ").trim()
                    if (rowLine.isNotEmpty()) out.add(rowLine)
                }
                "p" -> {
                    val pBuf = StringBuilder()
                    collectDocxInline(child, pBuf)
                    val text = pBuf.toString().trim()
                    if (text.isNotEmpty()) out.add(text)
                }
                else -> collectDocxBlocks(child, out)
            }
        }
    }

    private fun collectDocxInline(node: Node, out: StringBuilder) {
        val children = node.childNodes
        for (i in 0 until children.length) {
            val child = children.item(i)
            when (child.nodeType) {
                Node.ELEMENT_NODE -> when (child.localName) {
                    "t" -> out.append(child.textContent)
                    "tab" -> out.append('\t')
                    "br", "cr" -> out.append('\n')
                    else -> collectDocxInline(child, out)
                }
            }
        }
    }

    internal fun extractXlsxText(bytes: ByteArray): String {
        val entries = runCatching {
            readZipXmlEntries(bytes) { name ->
                name == "xl/sharedStrings.xml" ||
                    name == "xl/workbook.xml" ||
                    (name.startsWith("xl/worksheets/sheet") && name.endsWith(".xml"))
            }
        }.getOrElse { err ->
            if (err is ApiException) throw err
            return ""
        }

        val sharedStrings = mutableListOf<String>()
        entries["xl/sharedStrings.xml"]?.let { ssBytes ->
            runCatching { parseSecureXml(ssBytes) }.getOrNull()?.let { root ->
                val nodes = root.childNodes
                for (i in 0 until nodes.length) {
                    val item = nodes.item(i)
                    if (item.nodeType == Node.ELEMENT_NODE && item.localName == "si") {
                        sharedStrings.add(item.textContent.orEmpty())
                    }
                }
            }
        }

        val sheetNames = mutableListOf<String>()
        entries["xl/workbook.xml"]?.let { wbBytes ->
            runCatching { parseSecureXml(wbBytes) }.getOrNull()?.let { root ->
                val sheets = root.getElementsByTagNameNS("*", "sheet")
                for (i in 0 until sheets.length) {
                    val el = sheets.item(i) as? Element ?: continue
                    val sheetName = el.getAttribute("name").trim()
                    if (sheetName.isNotEmpty()) sheetNames.add(sheetName)
                }
            }
        }

        val sheetPaths = entries.keys
            .filter { it.startsWith("xl/worksheets/sheet") && it.endsWith(".xml") }
            .sortedBy { path ->
                Regex("sheet(\\d+)\\.xml$").find(path)?.groupValues?.get(1)?.toIntOrNull() ?: Int.MAX_VALUE
            }

        val sections = mutableListOf<String>()
        for ((idx, path) in sheetPaths.withIndex()) {
            val root = runCatching { parseSecureXml(entries.getValue(path)) }.getOrNull() ?: continue
            val rows = mutableListOf<String>()
            val rowNodes = root.getElementsByTagNameNS("*", "row")
            for (r in 0 until rowNodes.length) {
                if (sections.sumOf { it.length } + rows.sumOf { it.length } > MAX_ATTACHMENT_TEXT_CHARS * 2) break
                val rowEl = rowNodes.item(r) as? Element ?: continue
                val cellNodes = rowEl.childNodes
                val cells = mutableListOf<String>()
                for (c in 0 until cellNodes.length) {
                    val cellEl = cellNodes.item(c) as? Element ?: continue
                    if (cellEl.localName != "c") continue
                    val type = cellEl.getAttribute("t")
                    val value = when (type) {
                        "s" -> {
                            val idxVal = firstChildText(cellEl, "v")?.trim()?.toIntOrNull()
                            if (idxVal != null && idxVal in sharedStrings.indices) sharedStrings[idxVal] else ""
                        }
                        "inlineStr" -> firstChildText(cellEl, "is").orEmpty()
                        "b" -> if (firstChildText(cellEl, "v")?.trim() == "1") "TRUE" else "FALSE"
                        else -> firstChildText(cellEl, "v").orEmpty()
                    }.replace(Regex("[\\r\\n\\t]+"), " ").trim()
                    if (value.isNotEmpty()) cells.add(value)
                }
                if (cells.isNotEmpty()) rows.add(cells.joinToString("\t"))
            }
            if (rows.isNotEmpty()) {
                val title = sheetNames.getOrNull(idx) ?: "Sheet${idx + 1}"
                sections.add("## $title\n${rows.joinToString("\n")}")
            }
        }
        return sections.joinToString("\n\n").trim()
    }

    private fun firstChildText(parent: Element, localName: String): String? {
        val children = parent.childNodes
        for (i in 0 until children.length) {
            val child = children.item(i)
            if (child.nodeType == Node.ELEMENT_NODE && child.localName == localName) {
                return child.textContent
            }
        }
        return null
    }
}
