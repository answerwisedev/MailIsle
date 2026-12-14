package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.servlet.http.HttpServletRequest
import org.springframework.beans.factory.ObjectProvider
import org.springframework.beans.factory.annotation.Value
import org.springframework.boot.sql.init.dependency.DependsOnDatabaseInitialization
import org.springframework.dao.DuplicateKeyException
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.scheduling.annotation.Scheduled
import org.springframework.stereotype.Service
import org.springframework.web.bind.annotation.*
import java.net.InetAddress
import java.net.URI
import java.net.URLEncoder
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.nio.charset.StandardCharsets
import java.security.KeyFactory
import java.security.PrivateKey
import java.security.Signature
import java.security.spec.MGF1ParameterSpec
import java.security.spec.PKCS8EncodedKeySpec
import java.security.spec.PSSParameterSpec
import java.time.Duration
import java.util.Base64
import java.util.UUID

enum class PushDispatchResult { SENT, UNREGISTERED }

internal fun base64Url(bytes: ByteArray): String =
    Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)

internal fun parsePkcs8PrivateKey(rawPemOrBase64: String, algorithm: String): PrivateKey {
    val cleaned = rawPemOrBase64
        .replace("\\n", "\n")
        .replace("-----BEGIN PRIVATE KEY-----", "")
        .replace("-----END PRIVATE KEY-----", "")
        .replace("-----BEGIN EC PRIVATE KEY-----", "")
        .replace("-----END EC PRIVATE KEY-----", "")
        .replace("-----BEGIN RSA PRIVATE KEY-----", "")
        .replace("-----END RSA PRIVATE KEY-----", "")
        .replace(Regex("\\s+"), "")
    val decoded = Base64.getDecoder().decode(cleaned)
    return KeyFactory.getInstance(algorithm).generatePrivate(PKCS8EncodedKeySpec(decoded))
}

/** Converts ASN.1 DER ECDSA signature into fixed-length IEEE P1363 (r || s) bytes for RFC 7515 ES256. */
internal fun derEcdsaToP1363(der: ByteArray, partLen: Int = 32): ByteArray {
    if (der.size < 8 || der[0].toInt() != 0x30) throw IllegalArgumentException("Invalid DER ECDSA signature")
    var offset = 2
    if ((der[1].toInt() and 0x80) != 0) offset = 2 + (der[1].toInt() and 0x7F)
    if (der[offset].toInt() != 0x02) throw IllegalArgumentException("Invalid DER integer tag for r")
    val rLen = der[offset + 1].toInt() and 0xFF
    val rStart = offset + 2
    offset = rStart + rLen
    if (der[offset].toInt() != 0x02) throw IllegalArgumentException("Invalid DER integer tag for s")
    val sLen = der[offset + 1].toInt() and 0xFF
    val sStart = offset + 2
    val out = ByteArray(partLen * 2)
    fun copyInt(srcStart: Int, srcLen: Int, dstOffset: Int) {
        var s = srcStart
        var l = srcLen
        while (l > partLen && der[s].toInt() == 0) { s++; l-- }
        require(l <= partLen) { "ECDSA coordinate exceeds $partLen bytes" }
        System.arraycopy(der, s, out, dstOffset + (partLen - l), l)
    }
    copyInt(rStart, rLen, 0)
    copyInt(sStart, sLen, partLen)
    return out
}

internal fun signEs256Jwt(keyId: String, issuer: String, key: PrivateKey, issuedAtSec: Long): String {
    val header = base64Url("""{"alg":"ES256","kid":"$keyId"}""".toByteArray(StandardCharsets.UTF_8))
    val payload = base64Url("""{"iss":"$issuer","iat":$issuedAtSec}""".toByteArray(StandardCharsets.UTF_8))
    val signingInput = "$header.$payload"
    val sig = Signature.getInstance("SHA256withECDSA").apply {
        initSign(key)
        update(signingInput.toByteArray(StandardCharsets.US_ASCII))
    }.sign()
    return "$signingInput.${base64Url(derEcdsaToP1363(sig, 32))}"
}

internal fun signPs256Jwt(keyId: String, issuer: String, audience: String, key: PrivateKey, nowSec: Long): String {
    val header = base64Url("""{"alg":"PS256","kid":"$keyId","typ":"JWT"}""".toByteArray(StandardCharsets.UTF_8))
    val payload = base64Url(
        """{"aud":"$audience","iss":"$issuer","iat":$nowSec,"exp":${nowSec + 3600}}""".toByteArray(StandardCharsets.UTF_8)
    )
    val signingInput = "$header.$payload"
    val sig = Signature.getInstance("RSASSA-PSS").apply {
        setParameter(PSSParameterSpec("SHA-256", "MGF1", MGF1ParameterSpec.SHA256, 32, 1))
        initSign(key)
        update(signingInput.toByteArray(StandardCharsets.US_ASCII))
    }.sign()
    return "$signingInput.${base64Url(sig)}"
}

internal fun signRs256Jwt(
    mapper: ObjectMapper,
    issuer: String,
    scope: String,
    audience: String,
    key: PrivateKey,
    nowSec: Long,
): String {
    val header = base64Url("""{"alg":"RS256","typ":"JWT"}""".toByteArray(StandardCharsets.UTF_8))
    val payload = base64Url(
        mapper.writeValueAsBytes(
            mapOf(
                "iss" to issuer,
                "scope" to scope,
                "aud" to audience,
                "iat" to nowSec,
                "exp" to (nowSec + 3600),
            ),
        ),
    )
    val signingInput = "$header.$payload"
    val sig = Signature.getInstance("SHA256withRSA").apply {
        initSign(key)
        update(signingInput.toByteArray(StandardCharsets.US_ASCII))
    }.sign()
    return "$signingInput.${base64Url(sig)}"
}

/** Direct Apple APNs HTTP/2 sender using a .p8 ES256 Auth Key. */
@Service
class ApnsPushSender(
    private val mapper: ObjectMapper,
    @param:Value("\${mailisle.push.apns.key-id:}") private val keyId: String = "",
    @param:Value("\${mailisle.push.apns.team-id:}") private val teamId: String = "",
    @param:Value("\${mailisle.push.apns.bundle-id:ac.answer.mailisle}") private val bundleId: String = "ac.answer.mailisle",
    @Value("\${mailisle.push.apns.private-key:}") privateKeyPem: String = "",
    @param:Value("\${mailisle.push.apns.sandbox:false}") private val sandbox: Boolean = false,
) {
    private val log = org.slf4j.LoggerFactory.getLogger(javaClass)
    private val privateKey: PrivateKey? = if (keyId.isNotBlank() && teamId.isNotBlank() && privateKeyPem.isNotBlank()) {
        runCatching { parsePkcs8PrivateKey(privateKeyPem, "EC") }
            .onFailure { log.error("Invalid mailisle.push.apns.private-key: {}", it.message) }
            .getOrNull()
    } else null

    val configured: Boolean get() = privateKey != null && bundleId.isNotBlank()

    private val http: HttpClient by lazy {
        HttpClient.newBuilder()
            .version(HttpClient.Version.HTTP_2)
            .connectTimeout(Duration.ofSeconds(5))
            .build()
    }

    @Volatile private var cachedJwt: Pair<Long, String>? = null

    private fun jwt(): String {
        val nowSec = System.currentTimeMillis() / 1000
        cachedJwt?.let { (iat, token) -> if (nowSec - iat < 45 * 60) return token }
        val fresh = signEs256Jwt(keyId.trim(), teamId.trim(), checkNotNull(privateKey), nowSec)
        cachedJwt = nowSec to fresh
        return fresh
    }

    fun send(token: String, title: String, body: String, expiresAtMs: Long): PushDispatchResult {
        check(configured) { "APNs is not configured" }
        val host = if (sandbox) "api.sandbox.push.apple.com" else "api.push.apple.com"
        val payload = mapper.writeValueAsString(
            mapOf(
                "aps" to mapOf(
                    "alert" to mapOf("title" to title, "body" to body),
                    "sound" to "default",
                ),
            ),
        )
        val request = HttpRequest.newBuilder(URI.create("https://$host/3/device/$token"))
            .timeout(Duration.ofSeconds(8))
            .header("authorization", "bearer ${jwt()}")
            .header("apns-topic", bundleId.trim())
            .header("apns-push-type", "alert")
            .header("apns-priority", "10")
            .header("apns-expiration", (expiresAtMs / 1000).toString())
            .header("content-type", "application/json")
            .POST(HttpRequest.BodyPublishers.ofString(payload, StandardCharsets.UTF_8))
            .build()
        val response = http.send(request, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
        if (response.statusCode() in 200..299) return PushDispatchResult.SENT
        if (response.statusCode() == 410 ||
            (response.statusCode() == 400 && response.body().contains("BadDeviceToken", ignoreCase = true))
        ) {
            return PushDispatchResult.UNREGISTERED
        }
        throw IllegalStateException("APNs returned HTTP ${response.statusCode()}")
    }
}

/** Direct Huawei HarmonyOS Push Kit (REST v3) sender supporting Service Account JWT or OAuth2 client credentials. */
@Service
class OhosPushSender(
    private val mapper: ObjectMapper,
    @param:Value("\${mailisle.push.ohos.project-id:}") private val projectId: String = "",
    @param:Value("\${mailisle.push.ohos.sub-account:}") private val subAccount: String = "",
    @param:Value("\${mailisle.push.ohos.key-id:}") private val keyId: String = "",
    @Value("\${mailisle.push.ohos.private-key:}") privateKeyPem: String = "",
    @param:Value("\${mailisle.push.ohos.client-id:}") private val clientId: String = "",
    @param:Value("\${mailisle.push.ohos.client-secret:}") private val clientSecret: String = "",
    @param:Value("\${mailisle.push.ohos.category:IM}") private val category: String = "IM",
) {
    private val log = org.slf4j.LoggerFactory.getLogger(javaClass)
    private val rsaKey: PrivateKey? = if (subAccount.isNotBlank() && keyId.isNotBlank() && privateKeyPem.isNotBlank()) {
        runCatching { parsePkcs8PrivateKey(privateKeyPem, "RSA") }
            .onFailure { log.error("Invalid mailisle.push.ohos.private-key: {}", it.message) }
            .getOrNull()
    } else null

    val configured: Boolean
        get() = projectId.isNotBlank() && (rsaKey != null || (clientId.isNotBlank() && clientSecret.isNotBlank()))

    private val http: HttpClient by lazy {
        HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5)).build()
    }

    @Volatile private var cachedToken: Pair<Long, String>? = null

    private fun bearerToken(): String {
        val nowSec = System.currentTimeMillis() / 1000
        cachedToken?.let { (expSec, token) -> if (nowSec < expSec - 300) return token }
        val key = rsaKey
        if (key != null) {
            val jwt = signPs256Jwt(
                keyId.trim(),
                subAccount.trim(),
                "https://oauth-login.cloud.huawei.com/oauth2/v3/token",
                key,
                nowSec,
            )
            cachedToken = (nowSec + 3000) to jwt
            return jwt
        }
        val form = "grant_type=client_credentials" +
            "&client_id=${URLEncoder.encode(clientId.trim(), StandardCharsets.UTF_8)}" +
            "&client_secret=${URLEncoder.encode(clientSecret.trim(), StandardCharsets.UTF_8)}"
        val req = HttpRequest.newBuilder(URI.create("https://oauth-login.cloud.huawei.com/oauth2/v3/token"))
            .timeout(Duration.ofSeconds(8))
            .header("Content-Type", "application/x-www-form-urlencoded")
            .POST(HttpRequest.BodyPublishers.ofString(form, StandardCharsets.UTF_8))
            .build()
        val res = http.send(req, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
        if (res.statusCode() !in 200..299) {
            throw IllegalStateException("HarmonyOS OAuth returned HTTP ${res.statusCode()}")
        }
        val tree = mapper.readTree(res.body())
        val accessToken = tree["access_token"]?.asText()?.takeIf { it.isNotBlank() }
            ?: throw IllegalStateException("HarmonyOS OAuth missing access_token")
        val expiresIn = tree["expires_in"]?.asLong()?.coerceAtLeast(600) ?: 3600L
        cachedToken = (nowSec + expiresIn) to accessToken
        return accessToken
    }

    fun send(token: String, title: String, body: String, expiresAtMs: Long): PushDispatchResult {
        check(configured) { "HarmonyOS Push Kit is not configured" }
        val ttlSec = ((expiresAtMs - System.currentTimeMillis()) / 1000).coerceIn(60, 86400)
        val payload = mapper.writeValueAsString(
            mapOf(
                "payload" to mapOf(
                    "notification" to mapOf(
                        "category" to category.trim().ifEmpty { "IM" },
                        "title" to title,
                        "body" to body,
                        "clickAction" to mapOf("actionType" to 0),
                    ),
                ),
                "target" to mapOf("token" to listOf(token)),
                "pushOptions" to mapOf("ttl" to ttlSec),
            ),
        )
        val url = "https://push-api.cloud.huawei.com/v3/${projectId.trim()}/messages:send"
        val req = HttpRequest.newBuilder(URI.create(url))
            .timeout(Duration.ofSeconds(8))
            .header("Authorization", "Bearer ${bearerToken()}")
            .header("push-type", "0")
            .header("Content-Type", "application/json; charset=UTF-8")
            .POST(HttpRequest.BodyPublishers.ofString(payload, StandardCharsets.UTF_8))
            .build()
        val res = http.send(req, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
        if (res.statusCode() in 200..299) {
            val code = runCatching { mapper.readTree(res.body())["code"]?.asText() }.getOrNull()
            if (code == null || code == "80000000") return PushDispatchResult.SENT
            if (code == "80300007") return PushDispatchResult.UNREGISTERED
            throw IllegalStateException("HarmonyOS Push Kit error code $code")
        }
        throw IllegalStateException("HarmonyOS Push Kit returned HTTP ${res.statusCode()}")
    }
}

/** Direct Firebase Cloud Messaging (HTTP v1) sender using a Google Service Account RSA key. */
@Service
class FcmPushSender(
    private val mapper: ObjectMapper,
    @Value("\${mailisle.push.fcm.service-account-json:}") serviceAccountJson: String = "",
    @Value("\${mailisle.push.fcm.project-id:}") projectId: String = "",
    @Value("\${mailisle.push.fcm.client-email:}") clientEmail: String = "",
    @Value("\${mailisle.push.fcm.private-key:}") privateKeyPem: String = "",
    @Value("\${mailisle.push.fcm.token-uri:https://oauth2.googleapis.com/token}") tokenUriProp: String = "https://oauth2.googleapis.com/token",
    @param:Value("\${mailisle.push.fcm.endpoint-base:https://fcm.googleapis.com/v1}") private val endpointBase: String = "https://fcm.googleapis.com/v1",
) {
    private val log = org.slf4j.LoggerFactory.getLogger(javaClass)

    private val parsedJson = serviceAccountJson.trim().takeIf { it.isNotEmpty() }?.let { raw ->
        runCatching {
            val text = if (raw.startsWith("{")) raw
            else String(Base64.getDecoder().decode(raw.replace(Regex("\\s+"), "")), StandardCharsets.UTF_8)
            mapper.readTree(text)
        }.onFailure { log.error("Invalid mailisle.push.fcm.service-account-json: {}", it.javaClass.simpleName) }
            .getOrNull()
    }

    internal val resolvedProjectId: String =
        projectId.trim().ifEmpty { parsedJson?.path("project_id")?.asText()?.trim().orEmpty() }
    internal val resolvedClientEmail: String =
        clientEmail.trim().ifEmpty { parsedJson?.path("client_email")?.asText()?.trim().orEmpty() }
    private val resolvedTokenUri: String =
        tokenUriProp.trim().ifEmpty {
            parsedJson?.path("token_uri")?.asText()?.trim().orEmpty().ifEmpty { "https://oauth2.googleapis.com/token" }
        }
    private val rsaKey: PrivateKey? = run {
        val rawKey = privateKeyPem.trim().ifEmpty { parsedJson?.path("private_key")?.asText()?.trim().orEmpty() }
        if (resolvedProjectId.isNotBlank() && resolvedClientEmail.isNotBlank() && rawKey.isNotBlank()) {
            runCatching { parsePkcs8PrivateKey(rawKey, "RSA") }
                .onFailure { log.error("Invalid mailisle.push.fcm.private-key: {}", it.javaClass.simpleName) }
                .getOrNull()
        } else null
    }

    val configured: Boolean
        get() = resolvedProjectId.isNotBlank() && resolvedClientEmail.isNotBlank() && rsaKey != null

    private val http: HttpClient by lazy {
        HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5)).build()
    }

    @Volatile private var cachedToken: Pair<Long, String>? = null

    private fun bearerToken(): String {
        val nowSec = System.currentTimeMillis() / 1000
        cachedToken?.let { (expSec, token) -> if (nowSec < expSec - 300) return token }
        synchronized(this) {
            val currentSec = System.currentTimeMillis() / 1000
            cachedToken?.let { (expSec, token) -> if (currentSec < expSec - 300) return token }
            val assertion = signRs256Jwt(
                mapper = mapper,
                issuer = resolvedClientEmail,
                scope = "https://www.googleapis.com/auth/firebase.messaging",
                audience = resolvedTokenUri,
                key = checkNotNull(rsaKey),
                nowSec = currentSec,
            )
            val form = "grant_type=${URLEncoder.encode("urn:ietf:params:oauth:grant-type:jwt-bearer", StandardCharsets.UTF_8)}" +
                "&assertion=${URLEncoder.encode(assertion, StandardCharsets.UTF_8)}"
            val req = HttpRequest.newBuilder(URI.create(resolvedTokenUri))
                .timeout(Duration.ofSeconds(8))
                .header("Content-Type", "application/x-www-form-urlencoded")
                .POST(HttpRequest.BodyPublishers.ofString(form, StandardCharsets.UTF_8))
                .build()
            val res = http.send(req, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
            if (res.statusCode() !in 200..299) {
                throw IllegalStateException("FCM OAuth returned HTTP ${res.statusCode()}")
            }
            val tree = mapper.readTree(res.body())
            val accessToken = tree["access_token"]?.asText()?.takeIf { it.isNotBlank() }
                ?: throw IllegalStateException("FCM OAuth missing access_token")
            val expiresIn = tree["expires_in"]?.asLong()?.coerceAtLeast(600) ?: 3600L
            cachedToken = (currentSec + expiresIn) to accessToken
            return accessToken
        }
    }

    fun send(token: String, title: String, body: String, expiresAtMs: Long): PushDispatchResult {
        check(configured) { "FCM is not configured" }
        val ttlSec = ((expiresAtMs - System.currentTimeMillis()) / 1000).coerceIn(60, 86400)
        val payload = mapper.writeValueAsString(
            mapOf(
                "message" to mapOf(
                    "token" to token,
                    "notification" to mapOf(
                        "title" to title,
                        "body" to body,
                    ),
                    "android" to mapOf(
                        "priority" to "HIGH",
                        "ttl" to "${ttlSec}s",
                        "notification" to mapOf(
                            "channel_id" to "mailisle_new_mail",
                            "sound" to "default",
                        ),
                    ),
                ),
            ),
        )
        val base = endpointBase.trim().trimEnd('/')
        val req = HttpRequest.newBuilder(URI.create("$base/projects/$resolvedProjectId/messages:send"))
            .timeout(Duration.ofSeconds(8))
            .header("Authorization", "Bearer ${bearerToken()}")
            .header("Content-Type", "application/json; charset=UTF-8")
            .POST(HttpRequest.BodyPublishers.ofString(payload, StandardCharsets.UTF_8))
            .build()
        val res = http.send(req, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
        if (res.statusCode() in 200..299) return PushDispatchResult.SENT
        if (res.statusCode() == 401) {
            cachedToken = null
        }
        val bodyText = res.body()
        if (res.statusCode() == 404 ||
            bodyText.contains("UNREGISTERED", ignoreCase = true) ||
            (res.statusCode() == 400 && bodyText.contains("not a valid FCM registration token", ignoreCase = true))
        ) {
            return PushDispatchResult.UNREGISTERED
        }
        throw IllegalStateException("FCM returned HTTP ${res.statusCode()}")
    }
}

enum class PushWebhookKind { BARK, NTFY, WEBHOOK }

data class PushWebhookInput(
    val name: String = "",
    val kind: PushWebhookKind = PushWebhookKind.WEBHOOK,
    val url: String = "",
    val token: String? = null,
    val enabled: Boolean = true,
)

data class PushWebhookUpdateInput(
    val name: String? = null,
    val enabled: Boolean? = null,
)

data class PushWebhookView(
    val id: String,
    val name: String,
    val kind: PushWebhookKind,
    val urlMasked: String,
    val hasToken: Boolean,
    val enabled: Boolean,
    val createdAt: Long,
)

data class PushSettingsInput(val showPreview: Boolean = true)

data class PushSettingsView(
    val showPreview: Boolean,
    val nativePlatforms: List<String>,
    val registeredDevices: List<String>,
    val webhooks: List<PushWebhookView>,
)

data class PushTestResult(val ok: Boolean, val message: String)

internal fun validatePublicPushUri(raw: String): URI {
    val uri = try {
        URI(raw.trim())
    } catch (_: Exception) {
        throw ApiException(400, "推送地址格式无效")
    }
    if (uri.scheme?.lowercase() != "https") throw ApiException(400, "推送地址仅支持 HTTPS")
    if (!uri.userInfo.isNullOrEmpty()) throw ApiException(400, "推送地址不允许内嵌账号密码")
    val host = uri.host?.trim()?.lowercase()
    if (host.isNullOrEmpty() || host == "localhost" || host.endsWith(".local") || host.endsWith(".internal")) {
        throw ApiException(403, "禁止推送到内网地址")
    }
    val addresses = try {
        InetAddress.getAllByName(host)
    } catch (_: Exception) {
        throw ApiException(400, "无法解析推送主机地址")
    }
    if (addresses.isEmpty() || addresses.any(::isBlockedPushAddress)) {
        throw ApiException(403, "禁止推送到私网或保留地址")
    }
    return uri
}

private fun isBlockedPushAddress(addr: InetAddress): Boolean {
    if (addr.isAnyLocalAddress || addr.isLoopbackAddress || addr.isLinkLocalAddress ||
        addr.isSiteLocalAddress || addr.isMulticastAddress
    ) return true
    val raw = addr.address
    if (raw.size == 4) {
        val b0 = raw[0].toInt() and 0xFF
        val b1 = raw[1].toInt() and 0xFF
        if (b0 == 0 || b0 == 10 || b0 == 127) return true
        if (b0 == 100 && b1 in 64..127) return true
        if (b0 == 169 && b1 == 254) return true
        if (b0 == 172 && b1 in 16..31) return true
        if (b0 == 192 && b1 == 168) return true
        if (b0 >= 224) return true
    } else if (raw.size == 16) {
        val b0 = raw[0].toInt() and 0xFF
        if ((b0 and 0xFE) == 0xFC) return true
    }
    return false
}

internal fun maskPushUrl(raw: String): String {
    val uri = runCatching { URI(raw) }.getOrNull() ?: return "https://••••"
    val host = uri.host ?: "••••"
    val port = if (uri.port > 0) ":${uri.port}" else ""
    val path = uri.rawPath.orEmpty()
    val maskedPath = when {
        path.length <= 1 -> ""
        path.length <= 8 -> "/••••"
        else -> "${path.take(5)}••••"
    }
    return "${uri.scheme}://$host$port$maskedPath"
}

/** Per-owner push preferences and universal Bark / ntfy / HTTPS Webhook notification dispatcher. */
@Service
@DependsOnDatabaseInitialization
class WebhookPushService(
    private val jdbc: JdbcTemplate,
    private val vault: SecretVault,
    private val mapper: ObjectMapper,
    private val conversations: ObjectProvider<ConversationService>,
    private val mobilePush: ObjectProvider<MobilePush>,
    @param:Value("\${mailisle.push.default-show-preview:true}") private val defaultShowPreview: Boolean = true,
) {
    private val log = org.slf4j.LoggerFactory.getLogger(javaClass)
    private val http: HttpClient by lazy {
        HttpClient.newBuilder()
            .followRedirects(HttpClient.Redirect.NEVER)
            .connectTimeout(Duration.ofSeconds(5))
            .build()
    }

    fun showPreview(ownerId: String): Boolean = jdbc.query(
        "SELECT show_preview FROM push_preference WHERE owner_id=?",
        { rs, _ -> rs.getBoolean(1) }, ownerId,
    ).firstOrNull() ?: defaultShowPreview

    fun setShowPreview(ownerId: String, showPreview: Boolean): Boolean {
        val now = System.currentTimeMillis()
        val updated = jdbc.update(
            "UPDATE push_preference SET show_preview=?, updated_at=? WHERE owner_id=?",
            showPreview, now, ownerId,
        )
        if (updated == 0) {
            jdbc.update(
                "INSERT INTO push_preference(owner_id,show_preview,updated_at) VALUES(?,?,?)",
                ownerId, showPreview, now,
            )
        }
        return showPreview
    }

    fun formatNotification(ownerId: String, summary: MessageSummary): Pair<String, String> {
        if (!showPreview(ownerId)) return "信屿 MailIsle" to "收到一封新邮件"
        val sender = summary.from.name.trim().ifEmpty { summary.from.email.trim() }.ifEmpty { "新邮件" }
        val subject = summary.subject.trim().ifEmpty { "（无主题）" }
        return sender.take(180) to subject.take(280)
    }

    fun settings(ownerId: String): PushSettingsView {
        val push = mobilePush.ifAvailable
        val devices = jdbc.query(
            """SELECT DISTINCT d.platform FROM mobile_push_device d
               JOIN app_session s ON s.token_hash=d.session_hash
               WHERE s.owner_id=? AND s.expires_at>?""",
            { rs, _ -> rs.getString(1) }, ownerId, System.currentTimeMillis(),
        )
        return PushSettingsView(
            showPreview = showPreview(ownerId),
            nativePlatforms = push?.platforms?.sorted().orEmpty(),
            registeredDevices = devices.sorted(),
            webhooks = listWebhooks(ownerId),
        )
    }

    fun listWebhooks(ownerId: String): List<PushWebhookView> = jdbc.query(
        """SELECT id,name,kind,url_cipher,token_cipher,enabled,created_at
           FROM push_webhook WHERE owner_id=? ORDER BY created_at DESC""",
        { rs, _ ->
            val rawUrl = vault.decrypt(rs.getString("url_cipher"))
            PushWebhookView(
                id = rs.getString("id"),
                name = rs.getString("name"),
                kind = runCatching { PushWebhookKind.valueOf(rs.getString("kind")) }.getOrDefault(PushWebhookKind.WEBHOOK),
                urlMasked = maskPushUrl(rawUrl),
                hasToken = !rs.getString("token_cipher").isNullOrEmpty(),
                enabled = rs.getBoolean("enabled"),
                createdAt = rs.getLong("created_at"),
            )
        },
        ownerId,
    )

    fun createWebhook(ownerId: String, input: PushWebhookInput): PushWebhookView {
        val count = jdbc.queryForObject("SELECT COUNT(*) FROM push_webhook WHERE owner_id=?", Long::class.java, ownerId) ?: 0L
        if (count >= 10) throw ApiException(400, "最多配置 10 个推送 Webhook 通道")
        val name = input.name.trim().ifEmpty { input.kind.name }.take(80)
        val uri = validatePublicPushUri(input.url)
        val rawUrl = uri.toASCIIString()
        val tokenCipher = input.token?.trim()?.takeIf { it.isNotEmpty() }?.let(vault::encrypt)
        val id = UUID.randomUUID().toString()
        val now = System.currentTimeMillis()
        jdbc.update(
            """INSERT INTO push_webhook(id,owner_id,name,kind,url_cipher,token_cipher,enabled,created_at)
               VALUES(?,?,?,?,?,?,?,?)""",
            id, ownerId, name, input.kind.name, vault.encrypt(rawUrl), tokenCipher, input.enabled, now,
        )
        return PushWebhookView(id, name, input.kind, maskPushUrl(rawUrl), tokenCipher != null, input.enabled, now)
    }

    fun updateWebhook(ownerId: String, id: String, input: PushWebhookUpdateInput): PushWebhookView {
        val existing = listWebhooks(ownerId).firstOrNull { it.id == id }
            ?: throw ApiException(404, "推送通道不存在")
        val nextName = input.name?.trim()?.takeIf { it.isNotEmpty() }?.take(80) ?: existing.name
        val nextEnabled = input.enabled ?: existing.enabled
        jdbc.update(
            "UPDATE push_webhook SET name=?, enabled=? WHERE id=? AND owner_id=?",
            nextName, nextEnabled, id, ownerId,
        )
        return existing.copy(name = nextName, enabled = nextEnabled)
    }

    fun deleteWebhook(ownerId: String, id: String) {
        if (jdbc.update("DELETE FROM push_webhook WHERE id=? AND owner_id=?", id, ownerId) == 0) {
            throw ApiException(404, "推送通道不存在")
        }
    }

    fun testWebhook(ownerId: String, id: String): PushTestResult {
        val row = jdbc.query(
            "SELECT kind,url_cipher,token_cipher FROM push_webhook WHERE id=? AND owner_id=?",
            { rs, _ -> Triple(rs.getString(1), vault.decrypt(rs.getString(2)), rs.getString(3)?.let(vault::decrypt)) },
            id, ownerId,
        ).firstOrNull() ?: throw ApiException(404, "推送通道不存在")
        val kind = runCatching { PushWebhookKind.valueOf(row.first) }.getOrDefault(PushWebhookKind.WEBHOOK)
        return try {
            dispatchWebhook(kind, row.second, row.third, "信屿 MailIsle", "后台推送通道连接正常", "测试通知", System.currentTimeMillis())
            PushTestResult(true, "测试通知已发送")
        } catch (e: Exception) {
            PushTestResult(false, e.message ?: "发送失败")
        }
    }

    internal fun enqueue(ownerId: String, message: CachedMail) {
        val summary = message.summary
        if (!summary.unread || summary.outgoing || summary.inTrash) return
        val now = System.currentTimeMillis()
        if (summary.receivedAt < now - TTL_MS) return
        val webhooks = jdbc.query(
            "SELECT id FROM push_webhook WHERE owner_id=? AND enabled=TRUE",
            { rs, _ -> rs.getString(1) }, ownerId,
        )
        if (webhooks.isEmpty()) return
        val (title, body) = formatNotification(ownerId, summary)
        webhooks.forEach { webhookId ->
            val eventId = sha256("wh|${message.id}|$webhookId")
            try {
                jdbc.update(
                    """INSERT INTO push_webhook_event(id,webhook_id,owner_id,title,body,account_name,received_at,next_attempt,expires_at)
                       VALUES(?,?,?,?,?,?,?,?,?)""",
                    eventId, webhookId, ownerId, title, body, summary.accountName.take(120),
                    summary.receivedAt, now, now + TTL_MS,
                )
            } catch (_: DuplicateKeyException) {
            }
        }
    }

    @Scheduled(initialDelayString = "\${mailisle.push.poll-ms:60000}", fixedDelayString = "\${mailisle.push.poll-ms:60000}")
    fun pollWebhookOwners() {
        val owners = jdbc.queryForList(
            "SELECT DISTINCT owner_id FROM push_webhook WHERE enabled=TRUE",
            String::class.java,
        )
        for (ownerId in owners) runCatching { conversations.ifAvailable?.startSync(ownerId) }
    }

    @Scheduled(initialDelay = 6000, fixedDelay = 5000)
    fun deliverWebhooks() {
        val now = System.currentTimeMillis()
        jdbc.update("DELETE FROM push_webhook_event WHERE expires_at<=?", now)
        val due = jdbc.queryForList(
            """SELECT id FROM push_webhook_event WHERE next_attempt<=? AND completed=FALSE
               ORDER BY next_attempt LIMIT 20""",
            String::class.java, now,
        )
        for (id in due) deliverOne(id)
    }

    private fun deliverOne(id: String) {
        val now = System.currentTimeMillis()
        if (jdbc.update(
                "UPDATE push_webhook_event SET next_attempt=? WHERE id=? AND next_attempt<=? AND completed=FALSE",
                now + RETRY_MS, id, now,
            ) == 0
        ) return
        val event = jdbc.query(
            """SELECT w.kind,w.url_cipher,w.token_cipher,e.title,e.body,e.account_name,e.received_at
               FROM push_webhook_event e JOIN push_webhook w ON w.id=e.webhook_id
               WHERE e.id=? AND w.enabled=TRUE AND e.expires_at>?""",
            { rs, _ ->
                mapOf(
                    "kind" to rs.getString(1),
                    "url" to vault.decrypt(rs.getString(2)),
                    "token" to rs.getString(3)?.let(vault::decrypt),
                    "title" to rs.getString(4),
                    "body" to rs.getString(5),
                    "account" to rs.getString(6),
                    "receivedAt" to rs.getLong(7),
                )
            },
            id, now,
        ).firstOrNull()
        if (event != null) {
            try {
                val kind = runCatching { PushWebhookKind.valueOf(event["kind"] as String) }
                    .getOrDefault(PushWebhookKind.WEBHOOK)
                dispatchWebhook(
                    kind = kind,
                    rawUrl = event["url"] as String,
                    bearerToken = event["token"] as String?,
                    title = event["title"] as String,
                    body = event["body"] as String,
                    accountName = event["account"] as String,
                    receivedAt = event["receivedAt"] as Long,
                )
            } catch (error: Exception) {
                log.warn("Webhook notification dispatch failed: {}", error.javaClass.simpleName)
                return
            }
        }
        jdbc.update("UPDATE push_webhook_event SET completed=TRUE WHERE id=?", id)
    }

    internal fun dispatchWebhook(
        kind: PushWebhookKind,
        rawUrl: String,
        bearerToken: String?,
        title: String,
        body: String,
        accountName: String,
        receivedAt: Long,
    ) {
        val uri = validatePublicPushUri(rawUrl)
        val builder = HttpRequest.newBuilder(uri).timeout(Duration.ofSeconds(8))
        if (!bearerToken.isNullOrBlank()) {
            builder.header("Authorization", "Bearer $bearerToken")
        }
        val req = when (kind) {
            PushWebhookKind.BARK -> {
                val json = mapper.writeValueAsString(
                    mapOf("title" to title, "body" to body, "group" to "MailIsle", "sound" to "minuet"),
                )
                builder.header("Content-Type", "application/json; charset=UTF-8")
                    .POST(HttpRequest.BodyPublishers.ofString(json, StandardCharsets.UTF_8))
                    .build()
            }
            PushWebhookKind.NTFY -> {
                // ntfy expects ASCII-safe headers or JSON publish; posting JSON to topic root works with UTF-8 titles cleanly,
                // or plain UTF-8 body with X-Title / Tags when targeting a topic URL.
                builder.header("Content-Type", "text/plain; charset=UTF-8")
                    .header("Tags", "envelope")
                    .POST(HttpRequest.BodyPublishers.ofString("$title\n$body", StandardCharsets.UTF_8))
                    .build()
            }
            PushWebhookKind.WEBHOOK -> {
                val json = mapper.writeValueAsString(
                    mapOf(
                        "event" to "mail.new",
                        "title" to title,
                        "body" to body,
                        "account" to accountName,
                        "receivedAt" to receivedAt,
                        // Compatibility fields for Feishu/WeCom-style bots
                        "msg_type" to "text",
                        "content" to mapOf("text" to "[$title] $body"),
                    ),
                )
                builder.header("Content-Type", "application/json; charset=UTF-8")
                    .POST(HttpRequest.BodyPublishers.ofString(json, StandardCharsets.UTF_8))
                    .build()
            }
        }
        val response = http.send(req, HttpResponse.BodyHandlers.discarding())
        if (response.statusCode() !in 200..299) {
            throw IllegalStateException("推送目标返回 HTTP ${response.statusCode()}")
        }
    }

    private companion object {
        const val TTL_MS = 10 * 60_000L
        const val RETRY_MS = 60_000L
    }
}

@RestController
@RequestMapping("/api/v1/push")
class PushSettingsController(private val service: WebhookPushService) {
    @GetMapping("/settings")
    fun settings(request: HttpServletRequest): ApiResponse<PushSettingsView> =
        ApiResponse(data = service.settings(owner(request).id))

    @PutMapping("/settings")
    fun updateSettings(
        @RequestBody input: PushSettingsInput,
        request: HttpServletRequest,
    ): ApiResponse<PushSettingsView> {
        val ownerId = owner(request).id
        service.setShowPreview(ownerId, input.showPreview)
        return ApiResponse(data = service.settings(ownerId))
    }

    @PostMapping("/webhooks")
    fun createWebhook(
        @RequestBody input: PushWebhookInput,
        request: HttpServletRequest,
    ): ApiResponse<PushWebhookView> =
        ApiResponse(data = service.createWebhook(owner(request).id, input))

    @PutMapping("/webhooks/{id}")
    fun updateWebhook(
        @PathVariable id: String,
        @RequestBody input: PushWebhookUpdateInput,
        request: HttpServletRequest,
    ): ApiResponse<PushWebhookView> =
        ApiResponse(data = service.updateWebhook(owner(request).id, id, input))

    @DeleteMapping("/webhooks/{id}")
    fun deleteWebhook(@PathVariable id: String, request: HttpServletRequest): ApiResponse<Boolean> {
        service.deleteWebhook(owner(request).id, id)
        return ApiResponse(data = true)
    }

    @PostMapping("/webhooks/{id}/test")
    fun testWebhook(@PathVariable id: String, request: HttpServletRequest): ApiResponse<PushTestResult> =
        ApiResponse(data = service.testWebhook(owner(request).id, id))
}
