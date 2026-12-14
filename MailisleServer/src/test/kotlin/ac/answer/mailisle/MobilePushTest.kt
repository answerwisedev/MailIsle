package ac.answer.mailisle

import org.assertj.core.api.Assertions.assertThat
import org.assertj.core.api.Assertions.assertThatThrownBy
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import org.mockito.Mockito.mockingDetails
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.test.context.DynamicPropertyRegistry
import org.springframework.test.context.DynamicPropertySource
import org.springframework.test.context.bean.override.mockito.MockitoBean
import java.nio.file.Path
import java.util.UUID

@SpringBootTest(properties = [
    "spring.datasource.url=jdbc:h2:mem:mobile-push;MODE=MySQL;DB_CLOSE_DELAY=-1",
    "mailisle.push.enabled=true",
    "mailisle.push.platforms=android",
    "mailisle.push.poll-ms=3600000",
])
class MobilePushTest {
    @Autowired private lateinit var push: MobilePush
    @Autowired private lateinit var jdbc: JdbcTemplate
    @Autowired private lateinit var cache: MailCache
    @MockitoBean private lateinit var relay: MobilePushRelay

    @Test
    fun `push delivers recent unread mail once and drops the binding when its session is revoked`() {
        val owner = UUID.randomUUID().toString()
        val installation = UUID.randomUUID().toString()
        val session = sha256("push test")
        val token = "test-android-token"
        val now = System.currentTimeMillis()
        jdbc.update("INSERT INTO app_owner (id,singleton_slot,username,password_hash,created_at) VALUES (?,1,?,?,?)",
            owner, "push-test", "unused", now)
        jdbc.update("INSERT INTO app_session (token_hash,owner_id,expires_at) VALUES (?,?,?)",
            session, owner, now + 60_000)
        assertThatThrownBy { push.register(owner, session, installation, PushRegistration("ios","ab")) }
            .isInstanceOf(ApiException::class.java)
        push.register(owner, session, installation, PushRegistration("android",token))
        push.register(owner, session, installation, PushRegistration("android",token))
        assertThat(jdbc.queryForObject("SELECT token_cipher FROM mobile_push_device", String::class.java))
            .doesNotContain(token)

        val account = StoredAccount(owner, AccountView("account", "Account", "mail@example.test", "custom",
            MailProtocol.IMAP_SMTP, Endpoint("imap.example.test", 993, TransportSecurity.TLS),
            Endpoint("smtp.example.test", 465, TransportSecurity.TLS), "test", MailAuthType.PASSWORD,
            emptyList(), false, now), "unused")
        fun mail(id: String, received: Long, unread: Boolean = true, folder: String = "INBOX") =
            MessageSummary(id, account.view.id, "Account", "mail@example.test", folder, "Private subject",
                MailAddress("Sender", "sender@example.test"), received, unread)

        val arrival = System.currentTimeMillis()
        val latest = mail("new",arrival)
        cache.upsertSummaries(account, listOf(mail("old",now - 60_000), mail("read",arrival,unread=false),
            mail("archive",arrival,folder="Archive"), latest), notifyNewMail=true)
        cache.upsertSummaries(account, listOf(latest), notifyNewMail=true)
        cache.upsertSummaries(account, listOf(mail("history",arrival)))
        push.deliver()
        push.deliver()
        val sent = mockingDetails(relay).invocations.single().arguments.single() as MobilePushDelivery
        assertThat(sent.installationId).isEqualTo(installation)
        assertThat(sent.platform).isEqualTo("android")
        assertThat(sent.token).isEqualTo(token)
        assertThat(sent.toString()).doesNotContain("Private subject", "mail@example.test")

        cache.upsertSummaries(account, listOf(mail("after",System.currentTimeMillis())), notifyNewMail=true)
        jdbc.update("DELETE FROM app_session WHERE token_hash=?",session)
        push.deliver()
        assertThat(mockingDetails(relay).invocations).hasSize(1)
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM mobile_push_device",Long::class.java)).isZero()
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM mobile_push_event",Long::class.java)).isZero()
    }

    @Test
    fun `ES256 APNs JWT, RS256 HarmonyOS JWT, and Webhook SSRF validation work correctly`() {
        val ecGen = java.security.KeyPairGenerator.getInstance("EC").apply { initialize(256) }.generateKeyPair()
        val esJwt = signEs256Jwt("KEY1234567", "TEAM123456", ecGen.private, 1_700_000_000L)
        val esParts = esJwt.split('.')
        assertThat(esParts).hasSize(3)
        assertThat(java.util.Base64.getUrlDecoder().decode(esParts[2])).hasSize(64)

        val rsaGen = java.security.KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
        val psJwt = signPs256Jwt("KID1", "sub-account", "https://oauth-login.cloud.huawei.com/oauth2/v3/token", rsaGen.private, 1_700_000_000L)
        assertThat(psJwt.split('.')).hasSize(3)

        assertThatThrownBy { validatePublicPushUri("http://api.day.app/secret") }
            .isInstanceOf(ApiException::class.java)
        assertThatThrownBy { validatePublicPushUri("https://127.0.0.1/hook") }
            .isInstanceOf(ApiException::class.java)
        assertThatThrownBy { validatePublicPushUri("https://169.254.169.254/latest/meta-data/") }
            .isInstanceOf(ApiException::class.java)
        assertThat(maskPushUrl("https://api.day.app/MySuperSecretKey123")).isEqualTo("https://api.day.app/MySu••••")
    }

    @Test
    fun `FcmPushSender exchanges RS256 JWT, sends FCM HTTP v1 payload, and detects UNREGISTERED`() {
        val mapper = com.fasterxml.jackson.databind.ObjectMapper()
        val rsaGen = java.security.KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
        val pem = "-----BEGIN PRIVATE KEY-----\n" +
            java.util.Base64.getEncoder().encodeToString(rsaGen.private.encoded) +
            "\n-----END PRIVATE KEY-----\n"
        val receivedBodies = mutableListOf<String>()
        var fcmStatus = 200
        var fcmResponse = """{"name":"projects/mailisle-demo/messages/123"}"""
        var tokenCalls = 0
        val server = com.sun.net.httpserver.HttpServer.create(java.net.InetSocketAddress("127.0.0.1", 0), 0)
        try {
            server.createContext("/token") { ex ->
                tokenCalls++
                val bytes = """{"access_token":"fcm-access-xyz","expires_in":3600}""".toByteArray()
                ex.responseHeaders.add("Content-Type", "application/json")
                ex.sendResponseHeaders(200, bytes.size.toLong())
                ex.responseBody.use { it.write(bytes) }
            }
            server.createContext("/v1/projects/mailisle-demo/messages:send") { ex ->
                val auth = ex.requestHeaders.getFirst("Authorization")
                assertThat(auth).isEqualTo("Bearer fcm-access-xyz")
                receivedBodies += ex.requestBody.readAllBytes().toString(Charsets.UTF_8)
                val bytes = fcmResponse.toByteArray()
                ex.responseHeaders.add("Content-Type", "application/json")
                ex.sendResponseHeaders(fcmStatus, bytes.size.toLong())
                ex.responseBody.use { it.write(bytes) }
            }
            server.start()
            val port = server.address.port
            val saJson = mapper.writeValueAsString(
                mapOf(
                    "project_id" to "mailisle-demo",
                    "client_email" to "fcm-test@mailisle-demo.iam.gserviceaccount.com",
                    "private_key" to pem,
                    "token_uri" to "http://127.0.0.1:$port/token",
                ),
            )
            val b64 = java.util.Base64.getEncoder().encodeToString(saJson.toByteArray(Charsets.UTF_8))
            val sender = FcmPushSender(
                mapper = mapper,
                serviceAccountJson = b64,
                tokenUriProp = "http://127.0.0.1:$port/token",
                endpointBase = "http://127.0.0.1:$port/v1",
            )
            assertThat(sender.configured).isTrue()
            assertThat(sender.resolvedProjectId).isEqualTo("mailisle-demo")

            val res1 = sender.send("android-token-abc", "Alice", "Hello FCM", System.currentTimeMillis() + 300_000)
            assertThat(res1).isEqualTo(PushDispatchResult.SENT)
            assertThat(tokenCalls).isEqualTo(1)
            val sentJson = mapper.readTree(receivedBodies.single())
            assertThat(sentJson.path("message").path("token").asText()).isEqualTo("android-token-abc")
            assertThat(sentJson.path("message").path("notification").path("title").asText()).isEqualTo("Alice")
            assertThat(sentJson.path("message").path("android").path("priority").asText()).isEqualTo("HIGH")
            assertThat(sentJson.path("message").path("android").path("notification").path("channel_id").asText())
                .isEqualTo("mailisle_new_mail")

            fcmStatus = 404
            fcmResponse = """{"error":{"code":404,"status":"NOT_FOUND","details":[{"errorCode":"UNREGISTERED"}]}}"""
            val res2 = sender.send("stale-token", "Alice", "Hello", System.currentTimeMillis() + 300_000)
            assertThat(res2).isEqualTo(PushDispatchResult.UNREGISTERED)
            assertThat(tokenCalls).isEqualTo(1) // Cached OAuth access token reused
        } finally {
            server.stop(0)
        }
    }

    companion object {
        @JvmStatic @TempDir lateinit var temp: Path

        @JvmStatic @DynamicPropertySource
        fun properties(registry: DynamicPropertyRegistry) {
            registry.add("mailisle.data-directory") { temp.toString() }
        }
    }
}
