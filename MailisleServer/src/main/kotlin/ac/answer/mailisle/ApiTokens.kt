package ac.answer.mailisle

import jakarta.annotation.PostConstruct
import jakarta.servlet.http.HttpServletRequest
import jakarta.validation.Valid
import jakarta.validation.constraints.NotBlank
import jakarta.validation.constraints.Size
import org.springframework.http.ResponseEntity
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.stereotype.Service
import org.springframework.web.bind.annotation.*
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

object ApiTokenScopes {
    const val READ = "read"
    const val TRIAGE = "triage"
    const val DRAFT = "draft"
    const val SEND = "send"

    val ALL = linkedSetOf(READ, TRIAGE, DRAFT, SEND)
    val DEFAULT = listOf(READ, DRAFT)
}

data class ApiTokenView(
    val id: String,
    val name: String,
    val tokenPrefix: String,
    val scopes: List<String>,
    val allowedAccountIds: List<String> = emptyList(),
    val createdAt: Long,
    val lastUsedAt: Long?,
    val expiresAt: Long?,
)

data class ApiTokenCreatedView(
    val token: ApiTokenView,
    val plainToken: String,
)

data class CreateApiTokenInput(
    @field:NotBlank @field:Size(min = 1, max = 100) val name: String,
    val scopes: List<String> = ApiTokenScopes.DEFAULT,
    val allowedAccountIds: List<String> = emptyList(),
    val expiresInDays: Int? = null,
)

data class ApiTokenPrincipal(
    val owner: Owner,
    val tokenId: String,
    val tokenName: String,
    val tokenPrefix: String,
    val scopes: Set<String>,
    val allowedAccountIds: Set<String> = emptySet(),
)

private const val MAX_API_TOKENS_PER_OWNER = 20
private const val API_TOKEN_PREFIX = "mi_pat_"
private const val LAST_USED_TOUCH_INTERVAL_MS = 60_000L

@Service
class ApiTokenService(
    private val jdbc: JdbcTemplate,
    private val mcpOAuth: McpOAuthService? = null,
) {
    private val lastTouched = ConcurrentHashMap<String, Long>()

    @PostConstruct
    fun init() {
        ensureColumn(jdbc, "api_token", "allowed_account_ids", "VARCHAR(2000)")
    }

    fun list(ownerId: String): List<ApiTokenView> = jdbc.query(
        """SELECT id,name,token_prefix,scopes,allowed_account_ids,created_at,last_used_at,expires_at
           FROM api_token WHERE owner_id=? ORDER BY created_at DESC""",
        { rs, _ ->
            ApiTokenView(
                id = rs.getString("id"),
                name = rs.getString("name"),
                tokenPrefix = rs.getString("token_prefix"),
                scopes = parseScopes(rs.getString("scopes")),
                allowedAccountIds = parseAccountIds(rs.getString("allowed_account_ids")),
                createdAt = rs.getLong("created_at"),
                lastUsedAt = rs.getObject("last_used_at")?.let { (it as Number).toLong() },
                expiresAt = rs.getObject("expires_at")?.let { (it as Number).toLong() },
            )
        },
        ownerId,
    )

    fun create(ownerId: String, input: CreateApiTokenInput): ApiTokenCreatedView {
        val name = input.name.trim()
        if (name.isEmpty() || name.length > 100) {
            throw ApiException(400, "令牌名称需为 1–100 个字符")
        }
        val normalizedScopes = input.scopes
            .map { it.trim().lowercase(java.util.Locale.ROOT) }
            .filter { it.isNotEmpty() }
            .distinct()
        if (normalizedScopes.isEmpty() || normalizedScopes.any { it !in ApiTokenScopes.ALL }) {
            throw ApiException(400, "权限范围无效，仅支持 read、triage、draft、send")
        }
        val normalizedAccounts = normalizeAndVerifyAccountIds(ownerId, input.allowedAccountIds, jdbc)
        val days = input.expiresInDays
        if (days != null && days !in 1..3650) {
            throw ApiException(400, "过期天数需在 1 到 3650 之间")
        }
        val existingCount = jdbc.queryForObject(
            "SELECT COUNT(*) FROM api_token WHERE owner_id=?",
            Int::class.java,
            ownerId,
        ) ?: 0
        if (existingCount >= MAX_API_TOKENS_PER_OWNER) {
            throw ApiException(400, "最多创建 $MAX_API_TOKENS_PER_OWNER 个 API 令牌，请先吊销不再使用的令牌")
        }

        val id = UUID.randomUUID().toString()
        val plain = API_TOKEN_PREFIX + randomToken()
        val prefix = plain.take(14)
        val hash = sha256(plain)
        val now = System.currentTimeMillis()
        val expiresAt = days?.let { now + it.toLong() * 86_400_000L }
        val scopeStr = normalizedScopes.joinToString(",")
        val accountsStr = normalizedAccounts.takeIf { it.isNotEmpty() }?.joinToString(",")

        jdbc.update(
            """INSERT INTO api_token(id,owner_id,name,token_prefix,token_hash,scopes,allowed_account_ids,created_at,last_used_at,expires_at)
               VALUES(?,?,?,?,?,?,?,?,NULL,?)""",
            id, ownerId, name, prefix, hash, scopeStr, accountsStr, now, expiresAt,
        )
        return ApiTokenCreatedView(
            token = ApiTokenView(id, name, prefix, normalizedScopes, normalizedAccounts, now, null, expiresAt),
            plainToken = plain,
        )
    }

    fun revoke(ownerId: String, id: String) {
        val deleted = jdbc.update("DELETE FROM api_token WHERE id=? AND owner_id=?", id, ownerId)
        if (deleted == 0) throw ApiException(404, "API 令牌不存在")
        lastTouched.remove(id)
    }

    fun authenticate(rawToken: String?): ApiTokenPrincipal? {
        if (rawToken.isNullOrBlank() || rawToken.length > 256) {
            return null
        }
        if (rawToken.startsWith("mi_mcp_")) {
            return mcpOAuth?.authenticateAccessToken(rawToken)
        }
        if (!rawToken.startsWith(API_TOKEN_PREFIX)) {
            return null
        }
        val hash = sha256(rawToken)
        val now = System.currentTimeMillis()
        val tokenRow = jdbc.query(
            """SELECT id,owner_id,name,token_prefix,scopes,allowed_account_ids,expires_at FROM api_token WHERE token_hash=?""",
            { rs, _ ->
                val expiresAt = rs.getObject("expires_at")?.let { (it as Number).toLong() }
                TokenRow(
                    rs.getString("id"),
                    rs.getString("owner_id"),
                    rs.getString("name"),
                    rs.getString("token_prefix"),
                    rs.getString("scopes"),
                    rs.getString("allowed_account_ids"),
                    expiresAt,
                )
            },
            hash,
        ).firstOrNull() ?: return null
        if (tokenRow.expiresAt != null && tokenRow.expiresAt <= now) return null

        // Separate query avoids MySQL cross-table mixed-collation join errors.
        val owner = jdbc.query(
            "SELECT id,username FROM app_owner WHERE id=?",
            { rs, _ -> Owner(rs.getString("id"), rs.getString("username")) },
            tokenRow.ownerId,
        ).firstOrNull() ?: return null

        val prevTouch = lastTouched[tokenRow.id] ?: 0L
        if (now - prevTouch >= LAST_USED_TOUCH_INTERVAL_MS) {
            lastTouched[tokenRow.id] = now
            runCatching { jdbc.update("UPDATE api_token SET last_used_at=? WHERE id=?", now, tokenRow.id) }
            if (lastTouched.size > 5000) lastTouched.clear()
        }

        return ApiTokenPrincipal(
            owner = owner,
            tokenId = tokenRow.id,
            tokenName = tokenRow.name,
            tokenPrefix = tokenRow.tokenPrefix,
            scopes = parseScopes(tokenRow.scopes).toSet(),
            allowedAccountIds = parseAccountIds(tokenRow.allowedAccountIds).toSet(),
        )
    }

    private fun parseScopes(raw: String?): List<String> =
        raw.orEmpty().split(',').map { it.trim() }.filter { it in ApiTokenScopes.ALL }.distinct()

    private data class TokenRow(
        val id: String,
        val ownerId: String,
        val name: String,
        val tokenPrefix: String,
        val scopes: String,
        val allowedAccountIds: String?,
        val expiresAt: Long?,
    )
}

internal fun parseAccountIds(raw: String?): List<String> =
    raw.orEmpty().split(',').map { it.trim() }.filter { it.isNotEmpty() }.distinct()

internal fun normalizeAndVerifyAccountIds(
    ownerId: String,
    rawIds: List<String>,
    jdbc: JdbcTemplate,
): List<String> {
    val cleaned = rawIds.map { it.trim() }.filter { it.isNotEmpty() }.distinct()
    if (cleaned.isEmpty()) return emptyList()
    if (cleaned.size > 50) throw ApiException(400, "单次授权的邮箱数量过多")
    val owned = jdbc.queryForList(
        "SELECT id FROM mail_account WHERE owner_id=?",
        String::class.java,
        ownerId,
    ).toSet()
    if (cleaned.any { it !in owned }) {
        throw ApiException(400, "包含无效或不属于当前账号的邮箱 ID")
    }
    return cleaned
}

@RestController
@RequestMapping("/api/v1/api-tokens")
class ApiTokenController(
    private val tokens: ApiTokenService,
    private val audit: McpAuditService,
) {
    @GetMapping
    fun list(request: HttpServletRequest): ApiResponse<List<ApiTokenView>> =
        ApiResponse(data = tokens.list(owner(request).id))

    @GetMapping("/audit")
    fun auditLog(
        @RequestParam(defaultValue = "30") limit: Int,
        request: HttpServletRequest,
    ): ApiResponse<List<McpAuditLogView>> =
        ApiResponse(data = audit.list(owner(request).id, limit))

    @PostMapping
    fun create(
        @Valid @RequestBody input: CreateApiTokenInput,
        request: HttpServletRequest,
    ): ResponseEntity<ApiResponse<ApiTokenCreatedView>> =
        ResponseEntity.status(201).body(ApiResponse(data = tokens.create(owner(request).id, input)))

    @DeleteMapping("/{id}")
    fun revoke(@PathVariable id: String, request: HttpServletRequest): ApiResponse<Boolean> {
        tokens.revoke(owner(request).id, id)
        return ApiResponse(data = true)
    }
}
