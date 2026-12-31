package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.servlet.http.HttpServletRequest
import jakarta.servlet.http.HttpServletResponse
import org.springframework.http.HttpHeaders
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.security.crypto.bcrypt.BCryptPasswordEncoder
import org.springframework.stereotype.Component
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import org.springframework.web.servlet.HandlerInterceptor
import java.nio.file.Path
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

private const val LOGIN_WINDOW_MS = 60_000L
private const val LOGIN_ATTEMPTS_PER_ADDRESS = 10
private const val LOGIN_FAILURES_PER_USERNAME = 20
private const val REGISTER_ATTEMPTS_PER_ADDRESS = 5
private const val REAUTH_WINDOW_MS = 10 * 60_000L
// Crockford base32: no I, L, O or U, so a handwritten code stays readable. 20 symbols carry 100 bits.
private const val RECOVERY_ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
private const val RECOVERY_SYMBOLS = 20
private val USERNAME_PATTERN = Regex("^[A-Za-z0-9._@-]{3,100}$")

@Service
class AuthService(private val jdbc: JdbcTemplate, private val properties: MailProperties) {
    private val encoder = BCryptPasswordEncoder(10)
    private val setupToken = String(privateFile(Path.of(properties.dataDirectory, "setup-token")) { randomToken().toByteArray() }).trim()
    private val attempts = ConcurrentHashMap<String, Pair<Long, Int>>()
    private val failures = ConcurrentHashMap<String, Pair<Long, Int>>()
    private val registerAttempts = ConcurrentHashMap<String, Pair<Long, Int>>()
    private val demoAttempts = ConcurrentHashMap<String, Pair<Long, Int>>()
    private val demoSigningKey = ByteArray(32).also { java.security.SecureRandom().nextBytes(it) }

    init {
        ensureMultiOwnerSchema()
    }

    private fun ensureMultiOwnerSchema() {
        runCatching {
            jdbc.execute("ALTER TABLE app_owner MODIFY COLUMN singleton_slot INTEGER NULL")
        }
        ensureColumn(jdbc, "app_owner", "password_set", "BOOLEAN")
        ensureColumn(jdbc, "app_owner", "recovery_hash", "VARCHAR(64)")
        ensureColumn(jdbc, "app_session", "reauth_until", "BIGINT")
        // Before this column existed, every owner with a linked identity had a random, unknown password.
        // Avoid cross-table SQL joins here so MySQL databases with mixed table collations upgrade cleanly.
        val pendingOwners = jdbc.queryForList("SELECT id FROM app_owner WHERE password_set IS NULL", String::class.java)
        if (pendingOwners.isNotEmpty()) {
            val socialOwnerIds = jdbc.queryForList(
                "SELECT DISTINCT owner_id FROM app_owner_identity", String::class.java,
            ).toSet()
            for (ownerId in pendingOwners) {
                jdbc.update("UPDATE app_owner SET password_set=? WHERE id=?", ownerId !in socialOwnerIds, ownerId)
            }
        }
    }

    fun initialized(): Boolean = jdbc.queryForObject("SELECT COUNT(*) FROM app_owner", Long::class.java)!! > 0
    fun allowRegistration(): Boolean = properties.allowRegistration
    fun demoEnabled(): Boolean = properties.demoUsername.trim().isNotEmpty()
    fun isDemoToken(token: String?): Boolean = token?.startsWith(DEMO_TOKEN_PREFIX) == true

    fun loginDemo(address: String): AuthView {
        val demoUser = properties.demoUsername.trim()
        if (demoUser.isEmpty()) throw ApiException(404, "未启用演示体验模式")
        val now = System.currentTimeMillis()
        val attempt = demoAttempts.compute(address) { _, old ->
            if (old == null || now - old.first > LOGIN_WINDOW_MS) now to 1 else old.first to old.second + 1
        }!!
        if (attempt.second > DEMO_ATTEMPTS_PER_ADDRESS) throw ApiException(429, "演示请求过于频繁，请一分钟后重试")
        prune(demoAttempts, now)
        val owner = jdbc.query(
            "SELECT id,username FROM app_owner WHERE LOWER(username)=?",
            { rs, _ -> Owner(rs.getString("id"), rs.getString("username")) },
            demoUser.lowercase(java.util.Locale.ROOT),
        ).firstOrNull() ?: throw ApiException(404, "演示账号尚未就绪")
        val expires = now + DEMO_SESSION_TTL_MS
        val payload = "${owner.id}:$expires"
        val encoded = java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(payload.toByteArray(Charsets.UTF_8))
        val sig = signDemoPayload(encoded)
        return AuthView("$DEMO_TOKEN_PREFIX$encoded.$sig", expires, owner)
    }

    private fun signDemoPayload(encoded: String): String {
        val mac = javax.crypto.Mac.getInstance("HmacSHA256")
        mac.init(javax.crypto.spec.SecretKeySpec(demoSigningKey, "HmacSHA256"))
        return java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(mac.doFinal(encoded.toByteArray(Charsets.UTF_8)))
    }

    private fun parseDemoToken(token: String): Pair<String, Long>? {
        if (!token.startsWith(DEMO_TOKEN_PREFIX) || properties.demoUsername.isBlank()) return null
        val rest = token.removePrefix(DEMO_TOKEN_PREFIX)
        val dot = rest.indexOf('.')
        if (dot <= 0 || dot >= rest.length - 1) return null
        val encoded = rest.substring(0, dot)
        val sig = rest.substring(dot + 1)
        val expected = signDemoPayload(encoded)
        if (!MessageDigest.isEqual(sig.toByteArray(Charsets.UTF_8), expected.toByteArray(Charsets.UTF_8))) return null
        val decoded = runCatching { String(java.util.Base64.getUrlDecoder().decode(encoded), Charsets.UTF_8) }.getOrNull() ?: return null
        val sep = decoded.lastIndexOf(':')
        if (sep <= 0) return null
        val ownerId = decoded.substring(0, sep)
        val expires = decoded.substring(sep + 1).toLongOrNull() ?: return null
        if (expires <= System.currentTimeMillis()) return null
        return ownerId to expires
    }

    @Transactional
    fun setup(input: SetupInput): AuthView {
        if (initialized()) throw ApiException(409, "已经初始化，请登录")
        if (!MessageDigest.isEqual(input.setupToken.toByteArray(), setupToken.toByteArray())) throw ApiException(403, "初始化口令不正确")
        if (input.password.toByteArray().size > 72) throw ApiException(400, "密码的 UTF-8 长度不能超过 72 字节")
        if (input.username.trim().length !in 3..100) throw ApiException(400, "用户名需要 3–100 个有效字符")
        val owner = Owner(UUID.randomUUID().toString(), input.username.trim())
        try {
            jdbc.update("INSERT INTO app_owner(id,singleton_slot,username,password_hash,created_at,password_set) VALUES(?,1,?,?,?,TRUE)",
                owner.id, owner.username, encoder.encode(input.password), System.currentTimeMillis())
        } catch (_: org.springframework.dao.DuplicateKeyException) { throw ApiException(409, "已经初始化，请登录") }
        return createSession(owner)
    }

    @Transactional
    fun register(input: RegisterInput, address: String): AuthView {
        if (!properties.allowRegistration) throw ApiException(403, "此服务未开放公开注册")
        val now = System.currentTimeMillis()
        val attempt = registerAttempts.compute(address) { _, old ->
            if (old == null || now - old.first > LOGIN_WINDOW_MS) now to 1 else old.first to old.second + 1
        }!!
        if (attempt.second > REGISTER_ATTEMPTS_PER_ADDRESS) throw ApiException(429, "注册请求过多，请一分钟后重试")
        prune(registerAttempts, now)
        val username = input.username.trim()
        if (!USERNAME_PATTERN.matches(username)) {
            throw ApiException(400, "用户名需要 3–100 个字符，仅支持字母、数字及 . _ @ -")
        }
        if (input.password.length < 8) throw ApiException(400, "密码至少需要 8 个字符")
        if (input.password.toByteArray().size > 72) throw ApiException(400, "密码的 UTF-8 长度不能超过 72 字节")
        val exists = jdbc.queryForObject(
            "SELECT COUNT(*) FROM app_owner WHERE LOWER(username)=?",
            Long::class.java,
            username.lowercase(java.util.Locale.ROOT),
        ) ?: 0L
        if (exists > 0) throw ApiException(409, "该用户名已被注册")
        val owner = Owner(UUID.randomUUID().toString(), username)
        try {
            jdbc.update(
                "INSERT INTO app_owner(id,singleton_slot,username,password_hash,created_at,password_set) VALUES(?,NULL,?,?,?,TRUE)",
                owner.id, owner.username, encoder.encode(input.password), now,
            )
        } catch (_: org.springframework.dao.DuplicateKeyException) {
            throw ApiException(409, "该用户名已被注册")
        }
        return createSession(owner)
    }

    @Transactional
    fun deleteAccount(ownerId: String, password: String, token: String?) {
        confirmIdentity(ownerId, password, token, "密码不正确，无法注销账户")
        jdbc.update("DELETE FROM mobile_push_event WHERE session_hash IN (SELECT token_hash FROM app_session WHERE owner_id=?)", ownerId)
        jdbc.update("DELETE FROM mobile_push_device WHERE session_hash IN (SELECT token_hash FROM app_session WHERE owner_id=?)", ownerId)
        jdbc.update("DELETE FROM push_webhook_event WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM push_webhook WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM push_preference WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM scheduled_send_attachment WHERE scheduled_id IN (SELECT id FROM scheduled_send WHERE owner_id=?)", ownerId)
        jdbc.update("DELETE FROM scheduled_send WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM mail_message_triage WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM mail_message_label WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM mail_label WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM mail_rule WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM mail_template WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM conversation_preference WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM mail_contact WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM sent_attachment WHERE cache_id IN (SELECT id FROM mail_cache WHERE owner_id=?)", ownerId)
        jdbc.update("DELETE FROM mail_cache WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM mail_draft_file WHERE draft_id IN (SELECT id FROM mail_draft WHERE owner_id=?)", ownerId)
        jdbc.update("DELETE FROM mail_draft WHERE owner_id=?", ownerId)
        runCatching { jdbc.update("DELETE FROM mail_saved_search WHERE owner_id=?", ownerId) }
        jdbc.update("DELETE FROM oauth_flow WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM oauth_grant WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM send_attempt WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM mail_account WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM app_owner_identity WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM api_token WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM app_session WHERE owner_id=?", ownerId)
        jdbc.update("DELETE FROM app_owner WHERE id=?", ownerId)
    }

    fun security(ownerId: String): AccountSecurity {
        val (hasPassword, hasRecoveryCode) = jdbc.query(
            "SELECT password_set,recovery_hash FROM app_owner WHERE id=?",
            { rs, _ -> passwordSet(rs) to (rs.getString("recovery_hash") != null) }, ownerId,
        ).firstOrNull() ?: throw ApiException(404, "账户不存在")
        val providers = jdbc.queryForList(
            "SELECT DISTINCT provider FROM app_owner_identity WHERE owner_id=? ORDER BY provider", String::class.java, ownerId)
        return AccountSecurity(hasPassword, hasRecoveryCode, providers)
    }

    /** Replaces the password, or sets the first one, and signs out every other session. */
    @Transactional
    fun changePassword(ownerId: String, input: ChangePasswordInput, token: String?) {
        requireNewPassword(input.newPassword)
        confirmIdentity(ownerId, input.currentPassword, token, "当前密码不正确")
        jdbc.update("UPDATE app_owner SET password_hash=?,password_set=TRUE WHERE id=?", encoder.encode(input.newPassword), ownerId)
        val current = sha256(token.orEmpty())
        jdbc.update("DELETE FROM app_session WHERE owner_id=? AND token_hash<>?", ownerId, current)
        jdbc.update("UPDATE app_session SET reauth_until=NULL WHERE token_hash=?", current)
    }

    /** Returns a new one-time code. Only its hash is stored, and any earlier code stops working. */
    @Transactional
    fun createRecoveryCode(ownerId: String, password: String, token: String?): RecoveryCodeView {
        confirmIdentity(ownerId, password, token, "当前密码不正确")
        val code = CharArray(RECOVERY_SYMBOLS) { RECOVERY_ALPHABET[secureRandom.nextInt(RECOVERY_ALPHABET.length)] }.concatToString()
        jdbc.update("UPDATE app_owner SET recovery_hash=? WHERE id=?", sha256(code), ownerId)
        return RecoveryCodeView(code.chunked(4).joinToString("-"))
    }

    /** Signs in with a recovery code, sets a new password, consumes the code and revokes all sessions. */
    @Transactional
    fun recover(input: RecoverAccountInput, address: String): AuthView {
        requireNewPassword(input.newPassword)
        val now = System.currentTimeMillis()
        limitAddress(address, now)
        val username = input.username.trim()
        // Counted apart from password failures so neither form can block the other.
        val key = "recover:" + username.lowercase(java.util.Locale.ROOT)
        limitFailures(key, now)
        val hash = sha256(normalizeRecoveryCode(input.recoveryCode))
        val row = jdbc.queryForList("SELECT id,username,recovery_hash FROM app_owner WHERE username=?", username).firstOrNull()
        val stored = row?.get("recovery_hash") as String?
        val accepted = stored != null && MessageDigest.isEqual(stored.toByteArray(), hash.toByteArray()) &&
            // The conditional update lets only one of several concurrent requests spend the code.
            jdbc.update("UPDATE app_owner SET password_hash=?,password_set=TRUE,recovery_hash=NULL WHERE id=? AND recovery_hash=?",
                encoder.encode(input.newPassword), row!!["id"], hash) == 1
        if (!accepted) {
            recordFailure(key, now)
            throw ApiException(401, "用户名或恢复码不正确")
        }
        attempts.remove(address)
        failures.remove(key)
        val owner = Owner(row!!["id"] as String, row["username"] as String)
        jdbc.update("DELETE FROM app_session WHERE owner_id=?", owner.id)
        return createSession(owner)
    }

    /** Records that this session just proved a linked identity; expires soon and never outlives the session. */
    internal fun markReauthenticated(sessionHash: String, ownerId: String): Boolean =
        jdbc.update("UPDATE app_session SET reauth_until=? WHERE token_hash=? AND owner_id=?",
            System.currentTimeMillis() + REAUTH_WINDOW_MS, sessionHash, ownerId) == 1

    /** A bearer token alone must not be enough to delete the account or change how it signs in. */
    private fun confirmIdentity(ownerId: String, password: String, token: String?, wrongPassword: String) {
        val now = System.currentTimeMillis()
        val (hash, hasPassword) = jdbc.query("SELECT password_hash,password_set FROM app_owner WHERE id=?",
            { rs, _ -> rs.getString("password_hash") to passwordSet(rs) }, ownerId).firstOrNull()
            ?: throw ApiException(404, "账户不存在")
        val verified = jdbc.queryForObject(
            "SELECT COUNT(*) FROM app_session WHERE token_hash=? AND owner_id=? AND reauth_until>?",
            Long::class.java, sha256(token.orEmpty()), ownerId, now)!! > 0
        if (verified) return
        if (!hasPassword) throw ApiException(403, "请先通过绑定的 Apple 或 Google 账号重新验证身份")
        val key = "confirm:$ownerId"
        limitFailures(key, now)
        // 403, not 401: the session is still valid, and clients sign out on 401.
        if (!encoder.matches(password, hash)) {
            recordFailure(key, now)
            throw ApiException(403, wrongPassword)
        }
        failures.remove(key)
    }

    private fun passwordSet(rs: java.sql.ResultSet): Boolean = rs.getBoolean("password_set") || rs.wasNull()

    private fun requireNewPassword(password: String) {
        if (password.length < 8) throw ApiException(400, "密码至少需要 8 个字符")
        if (password.toByteArray().size > 72) throw ApiException(400, "密码的 UTF-8 长度不能超过 72 字节")
    }

    private fun normalizeRecoveryCode(raw: String): String = raw.uppercase(java.util.Locale.ROOT)
        .filter { it.isLetterOrDigit() }.replace('O', '0').replace('I', '1').replace('L', '1')

    private fun limitAddress(address: String, now: Long) {
        val attempt = attempts.compute(address) { _, old ->
            if (old == null || now - old.first > LOGIN_WINDOW_MS) now to 1 else old.first to old.second + 1
        }!!
        if (attempt.second > LOGIN_ATTEMPTS_PER_ADDRESS) throw ApiException(429, "登录尝试过多，请一分钟后重试")
        prune(attempts, now)
    }
    private fun limitFailures(key: String, now: Long) {
        val failed = failures[key]?.takeIf { now - it.first <= LOGIN_WINDOW_MS }?.second ?: 0
        if (failed >= LOGIN_FAILURES_PER_USERNAME) throw ApiException(429, "登录尝试过多，请一分钟后重试")
    }
    private fun recordFailure(key: String, now: Long) {
        failures.compute(key) { _, old ->
            if (old == null || now - old.first > LOGIN_WINDOW_MS) now to 1 else old.first to old.second + 1
        }
        prune(failures, now)
    }

    fun login(input: LoginInput, address: String): AuthView {
        val now = System.currentTimeMillis()
        limitAddress(address, now)
        // Addresses come from proxy headers; also bound failures per username so rotating them cannot brute-force.
        val username = input.username.trim()
        val account = username.lowercase(java.util.Locale.ROOT)
        limitFailures(account, now)
        val rows = jdbc.queryForList("SELECT id,username,password_hash FROM app_owner WHERE username=?", username)
        val hash = rows.firstOrNull()?.get("password_hash") as String?
        // Compare a real hash even for unknown users to avoid a cheap username oracle.
        if (!encoder.matches(input.password, hash ?: dummyHash)) {
            recordFailure(account, now)
            throw ApiException(401, "用户名或密码不正确")
        }
        attempts.remove(address)
        failures.remove(account)
        return createSession(Owner(rows[0]["id"] as String, rows[0]["username"] as String))
    }
    private fun prune(counters: ConcurrentHashMap<String, Pair<Long, Int>>, now: Long) {
        if (counters.size <= 1000) return
        counters.entries.removeIf { now - it.value.first > LOGIN_WINDOW_MS }
        // Spoofed addresses or sprayed usernames must not grow memory without bound.
        if (counters.size > 10_000) counters.clear()
    }
    private val dummyHash = encoder.encode(randomToken())

    internal fun issueSession(owner: Owner): AuthView = createSession(owner)

    private fun createSession(owner: Owner): AuthView {
        val token = randomToken()
        val expires = if (properties.sessionHours <= 0) NEVER_EXPIRES_MS
            else System.currentTimeMillis() + properties.sessionHours.coerceIn(1, 24 * 3650) * 3_600_000
        jdbc.update("DELETE FROM app_session WHERE expires_at < ?", System.currentTimeMillis())
        jdbc.update("INSERT INTO app_session(token_hash,owner_id,expires_at) VALUES(?,?,?)", sha256(token), owner.id, expires)
        return AuthView(token, expires, owner)
    }
    fun validate(token: String?): Owner? {
        if (token.isNullOrBlank() || token.length > 256) return null
        if (isDemoToken(token)) {
            val (ownerId, _) = parseDemoToken(token) ?: return null
            return jdbc.query(
                "SELECT id,username FROM app_owner WHERE id=?",
                { rs, _ -> Owner(rs.getString("id"), rs.getString("username")) },
                ownerId,
            ).firstOrNull()
        }
        val hash = sha256(token)
        val row = jdbc.query(
            "SELECT o.id,o.username,s.expires_at FROM app_session s JOIN app_owner o ON o.id=s.owner_id WHERE s.token_hash=? AND s.expires_at>?",
            { rs, _ -> Triple(rs.getString("id"), rs.getString("username"), rs.getLong("expires_at")) },
            hash, System.currentTimeMillis(),
        ).firstOrNull() ?: return null
        if (properties.sessionHours <= 0 && row.third < NEVER_EXPIRES_MS) {
            jdbc.update("UPDATE app_session SET expires_at=? WHERE token_hash=?", NEVER_EXPIRES_MS, hash)
        }
        return Owner(row.first, row.second)
    }
    fun sessionExpiry(token: String?): Long? {
        if (token.isNullOrBlank() || token.length > 256) return null
        if (isDemoToken(token)) return parseDemoToken(token)?.second
        return jdbc.query(
            "SELECT expires_at FROM app_session WHERE token_hash=?",
            { rs, _ -> rs.getLong(1) }, sha256(token),
        ).firstOrNull()
    }
    fun logout(token: String?) {
        if (token != null && !isDemoToken(token)) jdbc.update("DELETE FROM app_session WHERE token_hash=?", sha256(token))
    }

    private companion object {
        // 2100-01-01T00:00:00Z — exact in JS Number, Dart int, Kotlin Long, and SQL BIGINT.
        const val NEVER_EXPIRES_MS = 4_102_444_800_000L
        const val DEMO_TOKEN_PREFIX = "mi_demo_"
        const val DEMO_SESSION_TTL_MS = 2 * 3_600_000L
        const val DEMO_ATTEMPTS_PER_ADDRESS = 30
    }
}

internal fun bearer(request: HttpServletRequest): String? = request.getHeader(HttpHeaders.AUTHORIZATION)
    ?.takeIf { it.startsWith("Bearer ", ignoreCase = true) }?.substringAfter(' ')
internal fun owner(request: HttpServletRequest): Owner = request.getAttribute("mailisleOwner") as Owner

@Component
class AuthInterceptor(private val auth: AuthService, private val mapper: ObjectMapper) : HandlerInterceptor {
    override fun preHandle(request: HttpServletRequest, response: HttpServletResponse, handler: Any): Boolean {
        if (request.method == "OPTIONS") return true
        val token = bearer(request)
        val current = auth.validate(token)
        if (current != null) {
            request.setAttribute("mailisleOwner", current)
            if (auth.isDemoToken(token)) {
                request.setAttribute("mailisleDemo", true)
                val path = request.requestURI.orEmpty()
                val method = request.method.uppercase(java.util.Locale.ROOT)
                val blockedSensitiveGet = path.startsWith("/api/v1/api-tokens") ||
                    path.startsWith("/api/v1/oauth/mcp") ||
                    path.startsWith("/api/v1/auth/recovery-code") ||
                    path.startsWith("/api/v1/auth/reauth")
                val allowedDemoPost = method == "POST" && (
                    path == "/api/v1/auth/logout" ||
                        path == "/api/v1/translate" ||
                        path == "/api/v1/ai/summarize"
                    )
                if (blockedSensitiveGet || (method != "GET" && method != "HEAD" && !allowedDemoPost)) {
                    response.status = 403
                    response.contentType = "application/json;charset=UTF-8"
                    val msg = ErrorLocalizer.localize(
                        "演示模式为只读体验，不支持发送、删除或修改设置，请免费注册账号使用完整功能",
                        request.getHeader("Accept-Language"),
                    )
                    mapper.writeValue(response.writer, ApiResponse<Nothing>(403, msg = msg))
                    return false
                }
            }
            return true
        }
        response.status = 401
        response.contentType = "application/json;charset=UTF-8"
        mapper.writeValue(response.writer, ApiResponse<Nothing>(401, msg = "登录已过期，请重新登录"))
        return false
    }
}
