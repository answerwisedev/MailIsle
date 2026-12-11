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

@Service
class AuthService(private val jdbc: JdbcTemplate, private val properties: MailProperties) {
    private val encoder = BCryptPasswordEncoder(10)
    private val setupToken = String(privateFile(Path.of(properties.dataDirectory, "setup-token")) { randomToken().toByteArray() }).trim()
    private val attempts = ConcurrentHashMap<String, Pair<Long, Int>>()
    private val failures = ConcurrentHashMap<String, Pair<Long, Int>>()

    fun initialized(): Boolean = jdbc.queryForObject("SELECT COUNT(*) FROM app_owner", Long::class.java)!! > 0

    @Transactional
    fun setup(input: SetupInput): AuthView {
        if (initialized()) throw ApiException(409, "已经初始化，请登录")
        if (!MessageDigest.isEqual(input.setupToken.toByteArray(), setupToken.toByteArray())) throw ApiException(403, "初始化口令不正确")
        if (input.password.toByteArray().size > 72) throw ApiException(400, "密码的 UTF-8 长度不能超过 72 字节")
        if (input.username.trim().length !in 3..100) throw ApiException(400, "用户名需要 3–100 个有效字符")
        val owner = Owner(UUID.randomUUID().toString(), input.username.trim())
        try {
            jdbc.update("INSERT INTO app_owner(id,singleton_slot,username,password_hash,created_at) VALUES(?,1,?,?,?)",
                owner.id, owner.username, encoder.encode(input.password), System.currentTimeMillis())
        } catch (_: org.springframework.dao.DuplicateKeyException) { throw ApiException(409, "已经初始化，请登录") }
        return createSession(owner)
    }

    fun login(input: LoginInput, address: String): AuthView {
        val now = System.currentTimeMillis()
        val attempt = attempts.compute(address) { _, old ->
            if (old == null || now - old.first > LOGIN_WINDOW_MS) now to 1 else old.first to old.second + 1
        }!!
        if (attempt.second > LOGIN_ATTEMPTS_PER_ADDRESS) throw ApiException(429, "登录尝试过多，请一分钟后重试")
        prune(attempts, now)
        // Addresses come from proxy headers; also bound failures per username so rotating them cannot brute-force.
        val username = input.username.trim()
        val account = username.lowercase(java.util.Locale.ROOT)
        val failed = failures[account]?.takeIf { now - it.first <= LOGIN_WINDOW_MS }?.second ?: 0
        if (failed >= LOGIN_FAILURES_PER_USERNAME) throw ApiException(429, "登录尝试过多，请一分钟后重试")
        val rows = jdbc.queryForList("SELECT id,username,password_hash FROM app_owner WHERE username=?", username)
        val hash = rows.firstOrNull()?.get("password_hash") as String?
        // Compare a real hash even for unknown users to avoid a cheap username oracle.
        if (!encoder.matches(input.password, hash ?: dummyHash)) {
            failures.compute(account) { _, old ->
                if (old == null || now - old.first > LOGIN_WINDOW_MS) now to 1 else old.first to old.second + 1
            }
            prune(failures, now)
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
        return jdbc.query(
            "SELECT expires_at FROM app_session WHERE token_hash=?",
            { rs, _ -> rs.getLong(1) }, sha256(token),
        ).firstOrNull()
    }
    fun logout(token: String?) { if (token != null) jdbc.update("DELETE FROM app_session WHERE token_hash=?", sha256(token)) }

    private companion object {
        // 2100-01-01T00:00:00Z — exact in JS Number, Dart int, Kotlin Long, and SQL BIGINT.
        const val NEVER_EXPIRES_MS = 4_102_444_800_000L
    }
}

internal fun bearer(request: HttpServletRequest): String? = request.getHeader(HttpHeaders.AUTHORIZATION)
    ?.takeIf { it.startsWith("Bearer ", ignoreCase = true) }?.substringAfter(' ')
internal fun owner(request: HttpServletRequest): Owner = request.getAttribute("mailisleOwner") as Owner

@Component
class AuthInterceptor(private val auth: AuthService, private val mapper: ObjectMapper) : HandlerInterceptor {
    override fun preHandle(request: HttpServletRequest, response: HttpServletResponse, handler: Any): Boolean {
        if (request.method == "OPTIONS") return true
        val current = auth.validate(bearer(request))
        if (current != null) { request.setAttribute("mailisleOwner", current); return true }
        response.status = 401
        response.contentType = "application/json;charset=UTF-8"
        mapper.writeValue(response.writer, ApiResponse<Nothing>(401, msg = "登录已过期，请重新登录"))
        return false
    }
}
