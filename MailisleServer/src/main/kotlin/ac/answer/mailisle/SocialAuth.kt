package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.servlet.http.HttpServletRequest
import org.slf4j.LoggerFactory
import org.springframework.boot.context.properties.ConfigurationProperties
import org.springframework.http.MediaType
import org.springframework.http.ResponseEntity
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.security.crypto.bcrypt.BCryptPasswordEncoder
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import org.springframework.web.bind.annotation.*
import java.net.URI
import java.net.URLEncoder
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.nio.charset.StandardCharsets
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.Signature
import java.security.spec.PKCS8EncodedKeySpec
import java.time.Duration
import java.util.Base64
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

@ConfigurationProperties("mailisle.auth.social")
data class SocialAuthProperties(
    val google: GoogleSocialProperties = GoogleSocialProperties(),
    val apple: AppleSocialProperties = AppleSocialProperties(),
)

data class GoogleSocialProperties(
    val clientId: String = "",
    val clientSecret: String = "",
    val redirectUri: String = "",
    val authorizeUrl: String = "https://accounts.google.com/o/oauth2/v2/auth",
    val tokenUrl: String = "https://oauth2.googleapis.com/token",
) {
    fun isConfigured(): Boolean = clientId.isNotBlank() && clientSecret.isNotBlank() && redirectUri.isNotBlank()
}

data class AppleSocialProperties(
    val clientId: String = "",
    val teamId: String = "",
    val keyId: String = "",
    val privateKey: String = "",
    val redirectUri: String = "",
    val authorizeUrl: String = "https://appleid.apple.com/auth/authorize",
    val tokenUrl: String = "https://appleid.apple.com/auth/token",
) {
    fun isConfigured(): Boolean =
        clientId.isNotBlank() && teamId.isNotBlank() && keyId.isNotBlank() && privateKey.isNotBlank() && redirectUri.isNotBlank()
}

data class SocialAuthStartInput(val provider: String)
data class SocialAuthStartView(val flowId: String, val provider: String, val authorizeUrl: String, val expiresAt: Long)
data class SocialAuthPollView(val status: String, val auth: AuthView? = null, val error: String? = null)

private const val SOCIAL_FLOW_TTL_MS = 10 * 60_000L
private const val SOCIAL_START_WINDOW_MS = 60_000L
private const val SOCIAL_START_LIMIT = 20

@Service
class SocialAuthService(
    private val jdbc: JdbcTemplate,
    private val properties: SocialAuthProperties,
    private val mailProperties: MailProperties,
    private val auth: AuthService,
    private val vault: SecretVault,
    private val mapper: ObjectMapper,
) {
    private val log = LoggerFactory.getLogger(javaClass)
    private val encoder = BCryptPasswordEncoder(10)
    private val startAttempts = ConcurrentHashMap<String, Pair<Long, Int>>()
    private val http: HttpClient = HttpClient.newBuilder()
        .connectTimeout(Duration.ofSeconds(15))
        .followRedirects(HttpClient.Redirect.NORMAL)
        .build()

    init {
        ensureColumn(jdbc, "social_auth_flow", "reauth_session", "VARCHAR(64)")
    }

    fun configuredProviders(): List<String> = buildList {
        if (properties.apple.isConfigured()) add("apple")
        if (properties.google.isConfigured()) add("google")
    }

    fun start(rawProvider: String, address: String): SocialAuthStartView = begin(rawProvider, address, null)

    /** Proves an already linked identity for one session. It never creates or switches accounts. */
    fun startReauthentication(rawProvider: String, address: String, ownerId: String, token: String?): SocialAuthStartView {
        if (rawProvider.trim().lowercase(Locale.ROOT) !in auth.security(ownerId).identityProviders) {
            throw ApiException(400, "此账户未绑定该第三方登录方式")
        }
        return begin(rawProvider, address, sha256(token.orEmpty()))
    }

    private fun begin(rawProvider: String, address: String, reauthSession: String?): SocialAuthStartView {
        val provider = rawProvider.trim().lowercase(Locale.ROOT)
        if (provider !in configuredProviders()) {
            throw ApiException(501, "此服务未启用该第三方登录方式")
        }
        val now = System.currentTimeMillis()
        val attempt = startAttempts.compute(address) { _, old ->
            if (old == null || now - old.first > SOCIAL_START_WINDOW_MS) now to 1 else old.first to old.second + 1
        }!!
        if (attempt.second > SOCIAL_START_LIMIT) {
            throw ApiException(429, "登录请求过多，请一分钟后重试")
        }
        if (startAttempts.size > 1000) {
            startAttempts.entries.removeIf { now - it.value.first > SOCIAL_START_WINDOW_MS }
            if (startAttempts.size > 10_000) startAttempts.clear()
        }

        jdbc.update("DELETE FROM social_auth_flow WHERE expires_at < ?", now)
        val flowId = randomToken()
        val state = randomToken()
        val verifier = randomToken()
        val expiresAt = now + SOCIAL_FLOW_TTL_MS

        jdbc.update(
            "INSERT INTO social_auth_flow(id,state_hash,provider,verifier_cipher,flow_status,auth_json_cipher,error_message,expires_at,reauth_session) VALUES(?,?,?,?,?,?,?,?,?)",
            flowId, sha256(state), provider, vault.encrypt(verifier), "PENDING", null, null, expiresAt, reauthSession,
        )

        val authorizeUrl = when (provider) {
            "google" -> {
                val cfg = properties.google
                val challenge = pkceChallenge(verifier)
                buildAuthorizeUrl(cfg.authorizeUrl, mapOf(
                    "client_id" to cfg.clientId.trim(),
                    "redirect_uri" to cfg.redirectUri.trim(),
                    "response_type" to "code",
                    "scope" to "openid email profile",
                    "state" to state,
                    "code_challenge" to challenge,
                    "code_challenge_method" to "S256",
                    "prompt" to "select_account",
                ))
            }
            "apple" -> {
                val cfg = properties.apple
                buildAuthorizeUrl(cfg.authorizeUrl, mapOf(
                    "client_id" to cfg.clientId.trim(),
                    "redirect_uri" to cfg.redirectUri.trim(),
                    "response_type" to "code",
                    "response_mode" to "form_post",
                    "scope" to "name email",
                    "state" to state,
                ))
            }
            else -> throw ApiException(400, "不支持的登录方式")
        }
        return SocialAuthStartView(flowId, provider, authorizeUrl, expiresAt)
    }

    @Transactional
    fun handleCallback(providerRaw: String, state: String?, code: String?, error: String?): Pair<Boolean, String> {
        val provider = providerRaw.trim().lowercase(Locale.ROOT)
        if (state.isNullOrBlank()) return false to "缺少登录状态参数，请重新发起登录。"
        val now = System.currentTimeMillis()
        val rows = jdbc.queryForList(
            "SELECT id,provider,verifier_cipher,flow_status,expires_at,reauth_session FROM social_auth_flow WHERE state_hash=?",
            sha256(state),
        )
        val row = rows.firstOrNull() ?: return false to "登录会话已失效，请返回应用重试。"
        val flowId = row["id"] as String
        val flowProvider = row["provider"] as String
        val flowStatus = row["flow_status"] as String
        val expiresAt = (row["expires_at"] as Number).toLong()
        if (flowProvider != provider || flowStatus != "PENDING" || expiresAt < now) {
            return false to "登录会话已过期或已使用，请返回应用重试。"
        }
        if (!error.isNullOrBlank() || code.isNullOrBlank()) {
            val msg = if (error == "access_denied" || error == "user_cancelled_authorize") "已取消登录" else "第三方授权未完成"
            failFlow(flowId, msg)
            return false to msg
        }

        return try {
            val verifier = vault.decrypt(row["verifier_cipher"] as String)
            val identity = when (provider) {
                "google" -> exchangeGoogle(code, verifier)
                "apple" -> exchangeApple(code)
                else -> throw ApiException(400, "不支持的登录方式")
            }
            val reauthSession = row["reauth_session"] as String?
            if (reauthSession != null) {
                val linked = findOwner(provider, identity.subject)
                if (linked == null || !auth.markReauthenticated(reauthSession, linked.id)) {
                    throw ApiException(403, "所选账号与当前信屿账户不一致，请重试")
                }
                jdbc.update("UPDATE social_auth_flow SET flow_status=?, error_message=NULL WHERE id=?", "VERIFIED", flowId)
                return true to "身份验证成功！你可以关闭此窗口并返回 MailIsle。"
            }
            val owner = resolveOrCreateOwner(provider, identity.subject, identity.email)
            val authView = auth.issueSession(owner)
            val encryptedAuth = vault.encrypt(mapper.writeValueAsString(authView))
            jdbc.update(
                "UPDATE social_auth_flow SET flow_status=?, auth_json_cipher=?, error_message=NULL WHERE id=?",
                "COMPLETED", encryptedAuth, flowId,
            )
            true to "登录成功！你可以关闭此窗口并返回 MailIsle。"
        } catch (ex: ApiException) {
            failFlow(flowId, ex.message)
            false to ex.message
        } catch (ex: Exception) {
            log.warn("Social auth callback failed for {}: {}", provider, ex.javaClass.simpleName)
            failFlow(flowId, "第三方登录校验失败，请重试")
            false to "第三方登录校验失败，请重试。"
        }
    }

    @Transactional
    fun poll(flowId: String): SocialAuthPollView {
        if (flowId.isBlank() || flowId.length > 128) throw ApiException(404, "登录流程不存在")
        val now = System.currentTimeMillis()
        val rows = jdbc.queryForList(
            "SELECT flow_status,auth_json_cipher,error_message,expires_at FROM social_auth_flow WHERE id=?",
            flowId,
        )
        val row = rows.firstOrNull() ?: throw ApiException(404, "登录流程不存在或已过期")
        val status = row["flow_status"] as String
        val expiresAt = (row["expires_at"] as Number).toLong()
        if (expiresAt < now && status == "PENDING") {
            jdbc.update("DELETE FROM social_auth_flow WHERE id=?", flowId)
            return SocialAuthPollView("EXPIRED", error = "登录已超时，请重试")
        }
        return when (status) {
            "PENDING" -> SocialAuthPollView("PENDING")
            "VERIFIED" -> {
                jdbc.update("DELETE FROM social_auth_flow WHERE id=?", flowId)
                SocialAuthPollView("COMPLETED")
            }
            "COMPLETED" -> {
                val cipher = row["auth_json_cipher"] as String?
                jdbc.update("DELETE FROM social_auth_flow WHERE id=?", flowId)
                if (cipher.isNullOrBlank()) throw ApiException(410, "登录凭证已被领取")
                val authView = mapper.readValue(vault.decrypt(cipher), AuthView::class.java)
                SocialAuthPollView("COMPLETED", auth = authView)
            }
            else -> {
                val msg = row["error_message"] as String? ?: "登录失败"
                jdbc.update("DELETE FROM social_auth_flow WHERE id=?", flowId)
                SocialAuthPollView("FAILED", error = msg)
            }
        }
    }

    private fun failFlow(flowId: String, message: String) {
        jdbc.update(
            "UPDATE social_auth_flow SET flow_status=?, error_message=? WHERE id=?",
            "FAILED", message.take(280), flowId,
        )
    }

    internal data class VerifiedSocialIdentity(val subject: String, val email: String?)

    private fun exchangeGoogle(code: String, verifier: String): VerifiedSocialIdentity {
        val cfg = properties.google
        val form = formBody(mapOf(
            "grant_type" to "authorization_code",
            "code" to code,
            "client_id" to cfg.clientId.trim(),
            "client_secret" to cfg.clientSecret.trim(),
            "redirect_uri" to cfg.redirectUri.trim(),
            "code_verifier" to verifier,
        ))
        val body = postForm(cfg.tokenUrl, form)
        val idToken = body.path("id_token").asText("")
        if (idToken.isBlank()) throw ApiException(502, "Google 未返回身份令牌")
        val claims = parseJwtPayload(idToken)
        val iss = claims.path("iss").asText("")
        val aud = claims.path("aud").asText("")
        val sub = claims.path("sub").asText("")
        val exp = claims.path("exp").asLong(0L)
        if (iss !in setOf("https://accounts.google.com", "accounts.google.com")) {
            throw ApiException(401, "Google 身份令牌签发方无效")
        }
        if (aud != cfg.clientId.trim()) {
            throw ApiException(401, "Google 身份令牌受众不匹配")
        }
        if (sub.isBlank() || exp * 1000L < System.currentTimeMillis() - 60_000L) {
            throw ApiException(401, "Google 身份令牌无效或已过期")
        }
        val email = claims.path("email").asText("").trim().lowercase(Locale.ROOT).takeIf { it.isNotEmpty() }
        return VerifiedSocialIdentity(sub, email)
    }

    private fun exchangeApple(code: String): VerifiedSocialIdentity {
        val cfg = properties.apple
        val clientSecret = generateAppleClientSecret(cfg)
        val form = formBody(mapOf(
            "grant_type" to "authorization_code",
            "code" to code,
            "client_id" to cfg.clientId.trim(),
            "client_secret" to clientSecret,
            "redirect_uri" to cfg.redirectUri.trim(),
        ))
        val body = postForm(cfg.tokenUrl, form)
        val idToken = body.path("id_token").asText("")
        if (idToken.isBlank()) throw ApiException(502, "Apple 未返回身份令牌")
        val claims = parseJwtPayload(idToken)
        val iss = claims.path("iss").asText("")
        val aud = claims.path("aud").asText("")
        val sub = claims.path("sub").asText("")
        val exp = claims.path("exp").asLong(0L)
        if (iss != "https://appleid.apple.com") {
            throw ApiException(401, "Apple 身份令牌签发方无效")
        }
        if (aud != cfg.clientId.trim()) {
            throw ApiException(401, "Apple 身份令牌受众不匹配")
        }
        if (sub.isBlank() || exp * 1000L < System.currentTimeMillis() - 60_000L) {
            throw ApiException(401, "Apple 身份令牌无效或已过期")
        }
        val email = claims.path("email").asText("").trim().lowercase(Locale.ROOT).takeIf { it.isNotEmpty() }
        return VerifiedSocialIdentity(sub, email)
    }

    internal fun generateAppleClientSecret(cfg: AppleSocialProperties, nowEpochSec: Long = System.currentTimeMillis() / 1000L): String {
        val b64 = Base64.getUrlEncoder().withoutPadding()
        val header = b64.encodeToString(
            mapper.writeValueAsBytes(mapOf("alg" to "ES256", "kid" to cfg.keyId.trim(), "typ" to "JWT")),
        )
        val payload = b64.encodeToString(
            mapper.writeValueAsBytes(mapOf(
                "iss" to cfg.teamId.trim(),
                "iat" to nowEpochSec,
                "exp" to nowEpochSec + 300L,
                "aud" to "https://appleid.apple.com",
                "sub" to cfg.clientId.trim(),
            )),
        )
        val signingInput = "$header.$payload".toByteArray(StandardCharsets.US_ASCII)
        val keyBytes = decodePemPrivateKey(cfg.privateKey)
        val privateKey = KeyFactory.getInstance("EC").generatePrivate(PKCS8EncodedKeySpec(keyBytes))
        val signature = Signature.getInstance("SHA256withECDSA").apply {
            initSign(privateKey)
            update(signingInput)
        }.sign()
        val rawRs = derToRawEs256(signature)
        return "$header.$payload.${b64.encodeToString(rawRs)}"
    }

    private fun decodePemPrivateKey(raw: String): ByteArray {
        val trimmed = raw.trim().replace("\\n", "\n")
        val stripped = trimmed
            .replace("-----BEGIN PRIVATE KEY-----", "")
            .replace("-----END PRIVATE KEY-----", "")
            .replace(Regex("\\s+"), "")
        return Base64.getDecoder().decode(stripped)
    }

    private fun derToRawEs256(der: ByteArray): ByteArray {
        var i = 2
        if (der[1].toInt() and 0x80 != 0) i = 2 + (der[1].toInt() and 0x7f)
        val rLen = der[i + 1].toInt() and 0xff
        val r = der.copyOfRange(i + 2, i + 2 + rLen)
        i += 2 + rLen
        val sLen = der[i + 1].toInt() and 0xff
        val s = der.copyOfRange(i + 2, i + 2 + sLen)
        val out = ByteArray(64)
        copyUnsignedFixed32(r, out, 0)
        copyUnsignedFixed32(s, out, 32)
        return out
    }

    private fun copyUnsignedFixed32(src: ByteArray, dst: ByteArray, offset: Int) {
        var start = 0
        while (start < src.size - 1 && src[start] == 0.toByte()) start++
        val len = src.size - start
        if (len > 32) throw IllegalArgumentException("Invalid ECDSA signature component")
        System.arraycopy(src, start, dst, offset + (32 - len), len)
    }

    private fun postForm(url: String, body: String): com.fasterxml.jackson.databind.JsonNode {
        val request = HttpRequest.newBuilder(URI.create(url))
            .timeout(Duration.ofSeconds(15))
            .header("Content-Type", "application/x-www-form-urlencoded")
            .header("Accept", "application/json")
            .POST(HttpRequest.BodyPublishers.ofString(body))
            .build()
        val response = http.send(request, HttpResponse.BodyHandlers.ofString())
        if (response.statusCode() !in 200..299) {
            throw ApiException(502, "第三方身份令牌交换失败（HTTP ${response.statusCode()}）")
        }
        return mapper.readTree(response.body())
    }

    private fun parseJwtPayload(jwt: String): com.fasterxml.jackson.databind.JsonNode {
        val parts = jwt.split('.')
        if (parts.size != 3) throw ApiException(401, "无效的身份令牌格式")
        val payloadBytes = Base64.getUrlDecoder().decode(parts[1])
        return mapper.readTree(payloadBytes)
    }

    private fun findOwner(provider: String, subject: String): Owner? {
        val ownerId = jdbc.query(
            "SELECT owner_id FROM app_owner_identity WHERE provider=? AND subject=?",
            { rs, _ -> rs.getString("owner_id") },
            provider, subject,
        ).firstOrNull() ?: return null
        return jdbc.query(
            "SELECT id, username FROM app_owner WHERE id=?",
            { rs, _ -> Owner(rs.getString("id"), rs.getString("username")) },
            ownerId,
        ).firstOrNull()
    }

    private fun resolveOrCreateOwner(provider: String, subject: String, email: String?): Owner {
        findOwner(provider, subject)?.let { return it }

        if (!mailProperties.allowRegistration) {
            // Otherwise the first visitor could claim a new private server without its setup token.
            throw ApiException(403, if (auth.initialized()) "此服务未开放公开注册" else "请先使用初始化口令完成首次设置")
        }

        val now = System.currentTimeMillis()
        val baseUsername = sanitizeSocialUsername(email, provider, subject)
        var candidate = baseUsername
        var suffix = 0
        while ((jdbc.queryForObject(
                "SELECT COUNT(*) FROM app_owner WHERE LOWER(username)=?",
                Long::class.java,
                candidate.lowercase(Locale.ROOT),
            ) ?: 0L) > 0L
        ) {
            suffix++
            candidate = "${baseUsername.take(88)}-$suffix"
        }

        val owner = Owner(UUID.randomUUID().toString(), candidate)
        jdbc.update(
            "INSERT INTO app_owner(id,singleton_slot,username,password_hash,created_at,password_set) VALUES(?,NULL,?,?,?,FALSE)",
            owner.id, owner.username, encoder.encode(randomToken()), now,
        )
        jdbc.update(
            "INSERT INTO app_owner_identity(provider,subject,owner_id,email,created_at) VALUES(?,?,?,?,?)",
            provider, subject, owner.id, email?.take(254), now,
        )
        return owner
    }

    private fun sanitizeSocialUsername(email: String?, provider: String, subject: String): String {
        val raw = email?.takeIf { it.isNotBlank() } ?: "${provider}_${sha256(subject).take(10)}"
        val cleaned = raw.replace(Regex("[^A-Za-z0-9._@-]"), "_").take(95)
        return if (cleaned.length >= 3) cleaned else "${provider}_${sha256(subject).take(10)}"
    }

    private fun pkceChallenge(verifier: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray(StandardCharsets.US_ASCII))
        return Base64.getUrlEncoder().withoutPadding().encodeToString(digest)
    }

    private fun buildAuthorizeUrl(base: String, params: Map<String, String>): String {
        val sep = if (base.contains('?')) '&' else '?'
        return base + sep + formBody(params)
    }

    private fun formBody(params: Map<String, String>): String = params.entries.joinToString("&") { (k, v) ->
        "${URLEncoder.encode(k, StandardCharsets.UTF_8)}=${URLEncoder.encode(v, StandardCharsets.UTF_8)}"
    }
}

@RestController
@RequestMapping("/api/v1/auth/social")
class SocialAuthController(private val service: SocialAuthService) {
    @PostMapping("/start")
    fun start(@RequestBody input: SocialAuthStartInput, request: HttpServletRequest): ApiResponse<SocialAuthStartView> =
        ApiResponse(data = service.start(input.provider, request.remoteAddr))

    @GetMapping("/flows/{flowId}")
    fun poll(@PathVariable flowId: String): ApiResponse<SocialAuthPollView> =
        ApiResponse(data = service.poll(flowId))

    @GetMapping("/callback/{provider}", produces = [MediaType.TEXT_HTML_VALUE])
    fun callbackGet(
        @PathVariable provider: String,
        @RequestParam(required = false) state: String?,
        @RequestParam(required = false) code: String?,
        @RequestParam(required = false) error: String?,
    ): ResponseEntity<String> = renderCallbackPage(service.handleCallback(provider, state, code, error))

    @PostMapping("/callback/{provider}", consumes = [MediaType.APPLICATION_FORM_URLENCODED_VALUE], produces = [MediaType.TEXT_HTML_VALUE])
    fun callbackPost(
        @PathVariable provider: String,
        @RequestParam(required = false) state: String?,
        @RequestParam(required = false) code: String?,
        @RequestParam(required = false) error: String?,
    ): ResponseEntity<String> = renderCallbackPage(service.handleCallback(provider, state, code, error))

    private fun renderCallbackPage(outcome: Pair<Boolean, String>): ResponseEntity<String> {
        val (ok, message) = outcome
        val safeMsg = message.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
        val title = if (ok) "Sign-in Complete · MailIsle" else "Sign-in Failed · MailIsle"
        val accent = if (ok) "#145a46" else "#8a3a26"
        val html = """<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>$title</title>
<style>body{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;background:#f6f8f2;color:#142e2a;display:flex;align-items:center;justify-content:center;min-height:100vh;margin:0;padding:24px}
.card{max-width:420px;background:#fff;border:1px solid #d4ded5;border-radius:16px;padding:28px;text-align:center;box-shadow:0 6px 24px rgba(20,46,42,.06)}
h1{font-size:18px;margin:0 0 10px;color:$accent}p{font-size:14px;line-height:1.6;margin:0;color:#52635c}</style></head>
<body><div class="card"><h1>${if (ok) "Signed in to MailIsle" else "Sign-in did not complete"}</h1><p>$safeMsg</p></div>
${if (ok) "<script>setTimeout(function(){try{window.close()}catch(e){}},1200);</script>" else ""}</body></html>"""
        return ResponseEntity.status(if (ok) 200 else 400).contentType(MediaType.TEXT_HTML).body(html)
    }
}
