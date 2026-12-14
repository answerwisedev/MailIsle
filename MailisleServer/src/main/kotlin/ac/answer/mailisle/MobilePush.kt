package ac.answer.mailisle

import jakarta.servlet.http.HttpServletRequest
import org.springframework.beans.factory.ObjectProvider
import org.springframework.beans.factory.annotation.Value
import org.springframework.boot.autoconfigure.condition.ConditionalOnExpression
import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Configuration
import org.springframework.http.MediaType
import org.springframework.scheduling.concurrent.ThreadPoolTaskScheduler
import org.springframework.boot.sql.init.dependency.DependsOnDatabaseInitialization
import org.springframework.dao.DuplicateKeyException
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.scheduling.annotation.Scheduled
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import org.springframework.web.bind.annotation.*
import org.springframework.web.client.RestClient
import java.net.URI
import java.net.http.HttpClient
import java.time.Duration
import org.springframework.http.client.JdkClientHttpRequestFactory
import java.util.UUID

data class PushRegistration(val platform: String, val token: String)

@Service
@DependsOnDatabaseInitialization
@ConditionalOnExpression(
    "'\${mailisle.push.enabled:false}' == 'true' || " +
    "T(org.springframework.util.StringUtils).hasText('\${mailisle.push.apns.private-key:}') || " +
    "T(org.springframework.util.StringUtils).hasText('\${mailisle.push.ohos.project-id:}') || " +
    "T(org.springframework.util.StringUtils).hasText('\${mailisle.push.fcm.service-account-json:}') || " +
    "T(org.springframework.util.StringUtils).hasText('\${mailisle.push.fcm.project-id:}')"
)
class MobilePush(
    private val jdbc: JdbcTemplate,
    private val vault: SecretVault,
    private val conversations: ObjectProvider<ConversationService>,
    private val relay: ObjectProvider<MobilePushRelay>,
    private val apns: ObjectProvider<ApnsPushSender>,
    private val ohos: ObjectProvider<OhosPushSender>,
    private val fcm: ObjectProvider<FcmPushSender>,
    private val webhooks: ObjectProvider<WebhookPushService>,
    @Value("\${mailisle.push.platforms:}") configuredPlatforms: String,
) {
    val platforms: Set<String> = run {
        val explicit = configuredPlatforms.split(',').map(String::trim).filter(String::isNotEmpty).toSet()
        val auto = buildSet {
            if (apns.ifAvailable?.configured == true) add("ios")
            if (ohos.ifAvailable?.configured == true) add("ohos")
            if (fcm.ifAvailable?.configured == true) add("android")
        }
        if (explicit.isNotEmpty()) explicit + auto else if (auto.isNotEmpty()) auto else setOf("android", "ios", "ohos")
    }
    private val log = org.slf4j.LoggerFactory.getLogger(javaClass)

    init {
        ensureColumn(jdbc, "mobile_push_event", "preview_title", "VARCHAR(200)")
        ensureColumn(jdbc, "mobile_push_event", "preview_body", "VARCHAR(300)")
        require(this.platforms.isNotEmpty() && this.platforms.all { it in setOf("android", "ios", "ohos") }) {
            "mailisle.push.platforms must contain android, ios, or ohos"
        }
    }

    @Transactional
    fun register(ownerId: String, sessionHash: String, installation: String, input: PushRegistration) {
        validateInstallation(installation)
        if (input.platform !in platforms || !validToken(input)) throw ApiException(400, "无效的推送设置")
        val now = System.currentTimeMillis()
        // Serialize changes to this owner's installation and provider token bindings.
        jdbc.queryForObject("SELECT id FROM app_owner WHERE id=? FOR UPDATE", String::class.java, ownerId)
        val active = jdbc.query(
            "SELECT token_hash FROM app_session WHERE token_hash=? AND owner_id=? AND expires_at>? FOR UPDATE",
            { rs, _ -> rs.getString(1) }, sessionHash, ownerId, now
        )
        if (active.isEmpty()) throw ApiException(401, "登录已过期，请重新登录")
        val encrypted = vault.encrypt(input.token)
        val tokenHash = sha256(input.token)
        // A provider token can live across reinstalls. Keep a single recipient per token.
        jdbc.update("DELETE FROM mobile_push_device WHERE token_hash=? AND id<>?", tokenHash, installation)
        val updated = jdbc.update(
            """UPDATE mobile_push_device SET session_hash=?,platform=?,token_cipher=?,token_hash=?,
               enabled_at=CASE WHEN token_hash=? AND session_hash=? THEN enabled_at ELSE ? END WHERE id=?""",
            sessionHash, input.platform, encrypted, tokenHash, tokenHash, sessionHash, now, installation
        )
        if (updated == 0) jdbc.update(
            "INSERT INTO mobile_push_device(id,session_hash,platform,token_cipher,token_hash,enabled_at) VALUES(?,?,?,?,?,?)",
            installation, sessionHash, input.platform, encrypted, tokenHash, now
        )
    }

    fun unregister(sessionHash: String, installation: String) {
        validateInstallation(installation)
        jdbc.update("DELETE FROM mobile_push_device WHERE session_hash=? AND id=?", sessionHash, installation)
    }

    private fun validateInstallation(id: String) {
        if (runCatching { UUID.fromString(id).toString() }.getOrNull() != id)
            throw ApiException(400, "无效的推送设备标识")
    }

    private fun validToken(input: PushRegistration): Boolean = when (input.platform) {
        "ios" -> input.token.length in 2..512 && input.token.length % 2 == 0 &&
            input.token.all { it in '0'..'9' || it in 'a'..'f' }
        "android", "ohos" -> input.token.length in 16..2048 && input.token.all { it in '!'..'~' }
        else -> false
    }

    internal fun enqueue(ownerId: String, message: CachedMail) {
        val summary = message.summary
        if (!summary.unread || summary.outgoing || summary.inTrash) return
        val now = System.currentTimeMillis()
        if (summary.receivedAt < now - TTL_MS) return
        val (title, body) = webhooks.ifAvailable?.formatNotification(ownerId, summary)
            ?: ("信屿 MailIsle" to "收到一封新邮件")
        jdbc.query(
            """SELECT d.id,d.session_hash FROM mobile_push_device d JOIN app_session s ON s.token_hash=d.session_hash
               WHERE s.owner_id=? AND s.expires_at>? AND d.enabled_at<=?""",
            { rs, _ -> rs.getString(1) to rs.getString(2) }, ownerId, now, summary.receivedAt
        ).forEach { (device, session) ->
            val eventId = sha256("${message.id}|$device|$session")
            try {
                jdbc.update(
                    "INSERT INTO mobile_push_event(id,device_id,session_hash,next_attempt,expires_at,preview_title,preview_body) VALUES(?,?,?,?,?,?,?)",
                    eventId, device, session, now, now + TTL_MS, title, body
                )
            } catch (_: DuplicateKeyException) {
                // A cached message can be rediscovered after cache reconciliation.
            }
        }
    }

    @Scheduled(initialDelayString = "\${mailisle.push.poll-ms:60000}", fixedDelayString = "\${mailisle.push.poll-ms:60000}")
    fun pollMail() {
        val owners = jdbc.queryForList(
            """SELECT DISTINCT s.owner_id FROM mobile_push_device d JOIN app_session s ON s.token_hash=d.session_hash
               WHERE s.expires_at>?""", String::class.java, System.currentTimeMillis()
        )
        for (id in owners) conversations.getObject().startSync(id)
    }

    @Scheduled(initialDelay = 5000, fixedDelay = 5000, scheduler = "mobilePushScheduler")
    fun deliver() {
        val now = System.currentTimeMillis()
        jdbc.update("DELETE FROM mobile_push_event WHERE expires_at<=?", now)
        val due = jdbc.queryForList(
            """SELECT id FROM mobile_push_event WHERE next_attempt<=? AND completed=FALSE
               ORDER BY next_attempt LIMIT 20""", String::class.java, now
        )
        for (id in due) deliver(id)
    }

    private fun deliver(id: String) {
        val now = System.currentTimeMillis()
        if (jdbc.update(
                "UPDATE mobile_push_event SET next_attempt=? WHERE id=? AND next_attempt<=? AND completed=FALSE",
                now + RETRY_MS, id, now
            ) == 0) return
        val row = jdbc.query(
            """SELECT d.id,d.platform,d.token_cipher,e.expires_at,e.preview_title,e.preview_body
               FROM mobile_push_event e JOIN mobile_push_device d ON d.id=e.device_id AND d.session_hash=e.session_hash
               JOIN app_session s ON s.token_hash=d.session_hash WHERE e.id=? AND s.expires_at>? AND e.expires_at>?""",
            { rs, _ ->
                Triple(
                    MobilePushDelivery(id, rs.getString(1), rs.getString(2), vault.decrypt(rs.getString(3)), rs.getLong(4)),
                    rs.getString(5)?.takeIf { it.isNotBlank() } ?: "信屿 MailIsle",
                    rs.getString(6)?.takeIf { it.isNotBlank() } ?: "收到一封新邮件",
                )
            }, id, now, now
        ).firstOrNull()
        if (row != null && row.first.platform in platforms) {
            val (delivery, title, body) = row
            try {
                val apnsSender = apns.ifAvailable
                val ohosSender = ohos.ifAvailable
                val fcmSender = fcm.ifAvailable
                val result = when {
                    delivery.platform == "ios" && apnsSender?.configured == true ->
                        apnsSender.send(delivery.token, title, body, delivery.expiresAt)
                    delivery.platform == "ohos" && ohosSender?.configured == true ->
                        ohosSender.send(delivery.token, title, body, delivery.expiresAt)
                    delivery.platform == "android" && fcmSender?.configured == true ->
                        fcmSender.send(delivery.token, title, body, delivery.expiresAt)
                    else -> {
                        relay.ifAvailable?.send(delivery)
                        PushDispatchResult.SENT
                    }
                }
                if (result == PushDispatchResult.UNREGISTERED) {
                    jdbc.update("DELETE FROM mobile_push_device WHERE id=?", delivery.installationId)
                }
            } catch (error: Exception) {
                log.warn("Mobile notification dispatch failed: {}", error.javaClass.simpleName)
                return
            }
        }
        jdbc.update("UPDATE mobile_push_event SET completed=TRUE WHERE id=?", id)
    }

    private companion object {
        const val TTL_MS = 10 * 60_000L
        const val RETRY_MS = 60_000L
    }
}

// Only routing information leaves the mail server to an external relay.
data class MobilePushDelivery(
    val id: String, val installationId: String, val platform: String,
    val token: String, val expiresAt: Long,
)

@Service
@ConditionalOnExpression(
    "'\${mailisle.push.enabled:false}' == 'true' && T(org.springframework.util.StringUtils).hasText('\${mailisle.push.url:}')"
)
class MobilePushRelay(
    @Value("\${mailisle.push.url:}") url: String,
    @param:Value("\${mailisle.push.key:}") private val key: String,
) {
    private val endpoint = URI.create(url).also {
        require(it.scheme == "https" && it.host != null && it.userInfo == null &&
            it.rawQuery == null && it.rawFragment == null) { "mailisle.push.url must be an HTTPS endpoint" }
    }
    private val client = RestClient.builder().requestFactory(JdkClientHttpRequestFactory(
        HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(3)).build()
    ).apply { setReadTimeout(Duration.ofSeconds(5)) }).build()

    init { require(key.isNotBlank()) { "mailisle.push.key is required when push is enabled" } }

    fun send(delivery: MobilePushDelivery) {
        val response = client.post().uri(endpoint).headers { it.setBearerAuth(key) }
            .contentType(MediaType.APPLICATION_JSON).body(delivery).retrieve().toBodilessEntity()
        check(response.statusCode.is2xxSuccessful) { "Push relay must return a 2xx response" }
    }
}

@Configuration
@ConditionalOnExpression(
    "'\${mailisle.push.enabled:false}' == 'true' || " +
    "T(org.springframework.util.StringUtils).hasText('\${mailisle.push.apns.private-key:}') || " +
    "T(org.springframework.util.StringUtils).hasText('\${mailisle.push.ohos.project-id:}') || " +
    "T(org.springframework.util.StringUtils).hasText('\${mailisle.push.fcm.service-account-json:}') || " +
    "T(org.springframework.util.StringUtils).hasText('\${mailisle.push.fcm.project-id:}')"
)
class MobilePushScheduling {
    @Bean
    fun mobilePushScheduler() = ThreadPoolTaskScheduler()
        .apply { poolSize = 2; setThreadNamePrefix("mobile-push-") }
}

@RestController
@RequestMapping("/api/v1/mobile-push")
class MobilePushController(private val push: MobilePush?) {
    @GetMapping
    fun capabilities() = ApiResponse(data = push?.platforms.orEmpty())

    @PutMapping("/{installation}")
    fun register(@PathVariable installation: String, @RequestBody input: PushRegistration, request: HttpServletRequest): ApiResponse<Boolean> {
        (push ?: throw ApiException(404, "此实例未启用后台推送")).register(owner(request).id, sha256(checkNotNull(bearer(request))), installation, input)
        return ApiResponse(data = true)
    }

    @DeleteMapping("/{installation}")
    fun unregister(@PathVariable installation: String, request: HttpServletRequest): ApiResponse<Boolean> {
        (push ?: throw ApiException(404, "此实例未启用后台推送")).unregister(sha256(checkNotNull(bearer(request))), installation)
        return ApiResponse(data = true)
    }
}
