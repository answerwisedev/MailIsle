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

    companion object {
        @JvmStatic @TempDir lateinit var temp: Path

        @JvmStatic @DynamicPropertySource
        fun properties(registry: DynamicPropertyRegistry) {
            registry.add("mailisle.data-directory") { temp.toString() }
        }
    }
}
