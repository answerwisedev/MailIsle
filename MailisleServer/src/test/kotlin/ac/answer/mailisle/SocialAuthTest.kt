package ac.answer.mailisle

import com.fasterxml.jackson.module.kotlin.jacksonObjectMapper
import com.sun.net.httpserver.HttpServer
import org.assertj.core.api.Assertions.assertThat
import org.assertj.core.api.Assertions.assertThatThrownBy
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.datasource.DriverManagerDataSource
import java.net.InetSocketAddress
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.nio.file.Path
import java.security.KeyPairGenerator
import java.security.spec.ECGenParameterSpec
import java.util.Base64
import java.util.concurrent.atomic.AtomicReference

class SocialAuthTest {

    private val mapper = jacksonObjectMapper()

    private fun initJdbc(dir: Path): JdbcTemplate {
        val ds = DriverManagerDataSource(
            "jdbc:h2:file:${dir.resolve("social-test")};MODE=MySQL;DB_CLOSE_DELAY=-1",
            "sa",
            "",
        )
        val jdbc = JdbcTemplate(ds)
        val schema = javaClass.classLoader.getResource("schema.sql")!!.readText()
        schema.split(';').map { it.trim() }.filter { it.isNotEmpty() }.forEach { jdbc.execute(it) }
        return jdbc
    }

    private fun fakeJwt(claims: Map<String, Any>): String {
        val b64 = Base64.getUrlEncoder().withoutPadding()
        val h = b64.encodeToString(mapper.writeValueAsBytes(mapOf("alg" to "RS256", "typ" to "JWT")))
        val p = b64.encodeToString(mapper.writeValueAsBytes(claims))
        return "$h.$p.sig"
    }

    private fun generateEcPkcs8Pem(): String {
        val gen = KeyPairGenerator.getInstance("EC")
        gen.initialize(ECGenParameterSpec("secp256r1"))
        val kp = gen.generateKeyPair()
        val b64 = Base64.getMimeEncoder(64, "\n".toByteArray()).encodeToString(kp.private.encoded)
        return "-----BEGIN PRIVATE KEY-----\n$b64\n-----END PRIVATE KEY-----"
    }

    @Test
    fun `google social auth creates account, issues one-time session, and reuses owner on repeat login`(@TempDir dir: Path) {
        val futureExp = System.currentTimeMillis() / 1000L + 3600L
        val idToken = fakeJwt(mapOf(
            "iss" to "https://accounts.google.com",
            "aud" to "google-client-id",
            "sub" to "google-sub-123",
            "email" to "alice@gmail.com",
            "exp" to futureExp,
        ))
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/token") { ex ->
            val body = mapper.writeValueAsBytes(mapOf("id_token" to idToken, "access_token" to "at"))
            ex.responseHeaders.add("Content-Type", "application/json")
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }
        server.start()
        try {
            val jdbc = initJdbc(dir)
            val mailProps = MailProperties(dataDirectory = dir.toString(), allowRegistration = true)
            val auth = AuthService(jdbc, mailProps)
            val vault = SecretVault(mailProps, jdbc)
            val socialProps = SocialAuthProperties(
                google = GoogleSocialProperties(
                    clientId = "google-client-id",
                    clientSecret = "google-client-secret",
                    redirectUri = "https://api.mailisle.com/api/v1/auth/social/callback/google",
                    tokenUrl = "http://127.0.0.1:${server.address.port}/token",
                ),
            )
            val service = SocialAuthService(jdbc, socialProps, mailProps, auth, vault, mapper)
            assertThat(service.configuredProviders()).containsExactly("google")

            val started = service.start("google", "127.0.0.1")
            assertThat(started.authorizeUrl).contains("client_id=google-client-id")
            assertThat(started.authorizeUrl).contains("code_challenge_method=S256")
            val state = started.authorizeUrl.substringAfter("state=").substringBefore("&")
                .let { URLDecoder.decode(it, StandardCharsets.UTF_8) }

            assertThat(service.poll(started.flowId).status).isEqualTo("PENDING")

            val (ok, _) = service.handleCallback("google", state, "auth-code-1", null)
            assertThat(ok).isTrue()

            val polled = service.poll(started.flowId)
            assertThat(polled.status).isEqualTo("COMPLETED")
            assertThat(polled.auth).isNotNull
            assertThat(polled.auth!!.owner.username).isEqualTo("alice@gmail.com")
            assertThat(auth.validate(polled.auth!!.token)?.id).isEqualTo(polled.auth!!.owner.id)

            // One-time consumption: polling again fails with 404
            assertThatThrownBy { service.poll(started.flowId) }.isInstanceOf(ApiException::class.java)

            // Repeat login resolves to the exact same owner
            val started2 = service.start("google", "127.0.0.1")
            val state2 = started2.authorizeUrl.substringAfter("state=").substringBefore("&")
                .let { URLDecoder.decode(it, StandardCharsets.UTF_8) }
            val (ok2, _) = service.handleCallback("google", state2, "auth-code-2", null)
            assertThat(ok2).isTrue()
            val polled2 = service.poll(started2.flowId)
            assertThat(polled2.auth!!.owner.id).isEqualTo(polled.auth!!.owner.id)
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun `apple social auth generates valid ES256 client secret JWT and completes form_post callback`(@TempDir dir: Path) {
        val futureExp = System.currentTimeMillis() / 1000L + 3600L
        val idToken = fakeJwt(mapOf(
            "iss" to "https://appleid.apple.com",
            "aud" to "ac.answer.mailisle.web",
            "sub" to "001234.apple-user.5678",
            "email" to "bob@privaterelay.appleid.com",
            "exp" to futureExp,
        ))
        var capturedClientSecret = ""
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/apple-token") { ex ->
            val reqBody = ex.requestBody.readBytes().toString(StandardCharsets.UTF_8)
            capturedClientSecret = reqBody.substringAfter("client_secret=").substringBefore("&")
                .let { URLDecoder.decode(it, StandardCharsets.UTF_8) }
            val body = mapper.writeValueAsBytes(mapOf("id_token" to idToken))
            ex.responseHeaders.add("Content-Type", "application/json")
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }
        server.start()
        try {
            val jdbc = initJdbc(dir)
            val mailProps = MailProperties(dataDirectory = dir.toString(), allowRegistration = true)
            val auth = AuthService(jdbc, mailProps)
            val vault = SecretVault(mailProps, jdbc)
            val appleProps = AppleSocialProperties(
                clientId = "ac.answer.mailisle.web",
                teamId = "L6M4LPWNKC",
                keyId = "KEY1234567",
                privateKey = generateEcPkcs8Pem(),
                redirectUri = "https://api.mailisle.com/api/v1/auth/social/callback/apple",
                tokenUrl = "http://127.0.0.1:${server.address.port}/apple-token",
            )
            val service = SocialAuthService(jdbc, SocialAuthProperties(apple = appleProps), mailProps, auth, vault, mapper)
            assertThat(service.configuredProviders()).containsExactly("apple")

            val started = service.start("apple", "127.0.0.1")
            assertThat(started.authorizeUrl).contains("response_mode=form_post")
            val state = started.authorizeUrl.substringAfter("state=").substringBefore("&")
                .let { URLDecoder.decode(it, StandardCharsets.UTF_8) }

            val (ok, _) = service.handleCallback("apple", state, "apple-code-1", null)
            assertThat(ok).isTrue()
            assertThat(capturedClientSecret.split('.')).hasSize(3)

            val polled = service.poll(started.flowId)
            assertThat(polled.status).isEqualTo("COMPLETED")
            assertThat(polled.auth!!.owner.username).isEqualTo("bob@privaterelay.appleid.com")
        } finally {
            server.stop(0)
        }
    }

    /** A Google double whose signed-in user can be switched between flows. */
    private class GoogleFixture(val jdbc: JdbcTemplate, val auth: AuthService, val service: SocialAuthService, val subject: AtomicReference<String>) {
        fun finish(started: SocialAuthStartView): Pair<Boolean, String> {
            val state = URLDecoder.decode(started.authorizeUrl.substringAfter("state=").substringBefore("&"), StandardCharsets.UTF_8)
            return service.handleCallback("google", state, "code", null)
        }
        fun signIn(): AuthView {
            val started = service.start("google", "127.0.0.1")
            assertThat(finish(started).first).isTrue()
            return service.poll(started.flowId).auth!!
        }
    }

    private fun withGoogle(dir: Path, allowRegistration: Boolean = true, block: GoogleFixture.() -> Unit) {
        val subject = AtomicReference("sub-1")
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/token") { ex ->
            val token = fakeJwt(mapOf("iss" to "https://accounts.google.com", "aud" to "client", "sub" to subject.get(),
                "email" to "${subject.get()}@example.test", "exp" to System.currentTimeMillis() / 1000L + 3600L))
            val body = mapper.writeValueAsBytes(mapOf("id_token" to token))
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }
        server.start()
        try {
            val jdbc = initJdbc(dir)
            val mail = MailProperties(dataDirectory = dir.toString(), allowRegistration = allowRegistration)
            val auth = AuthService(jdbc, mail)
            val social = SocialAuthProperties(google = GoogleSocialProperties(clientId = "client", clientSecret = "secret",
                redirectUri = "https://example.test/callback", tokenUrl = "http://127.0.0.1:${server.address.port}/token"))
            GoogleFixture(jdbc, auth, SocialAuthService(jdbc, social, mail, auth, SecretVault(mail, jdbc), mapper), subject).block()
        } finally { server.stop(0) }
    }
    private fun assertStatus(status: Int, action: () -> Unit) {
        assertThatThrownBy { action() }.isInstanceOfSatisfying(ApiException::class.java) { assertThat(it.status).isEqualTo(status) }
    }

    @Test
    fun `social account can be deleted only after verifying its linked identity again`(@TempDir dir: Path) = withGoogle(dir) {
        val session = signIn()
        val owner = session.owner.id
        assertThat(auth.security(owner)).isEqualTo(AccountSecurity(false, false, listOf("google")))
        assertStatus(403) { auth.deleteAccount(owner, "", session.token) }
        assertStatus(403) { auth.deleteAccount(owner, "guess", session.token) }
        assertStatus(400) { service.startReauthentication("apple", "127.0.0.1", owner, session.token) }

        // Another Google user neither verifies this account nor creates a new one.
        subject.set("sub-2")
        val mismatch = service.startReauthentication("google", "127.0.0.1", owner, session.token)
        assertThat(finish(mismatch).first).isFalse()
        assertThat(service.poll(mismatch.flowId).status).isEqualTo("FAILED")
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM app_owner", Long::class.java)).isEqualTo(1)
        assertStatus(403) { auth.deleteAccount(owner, "", session.token) }

        subject.set("sub-1")
        val otherSession = signIn()
        val verified = service.startReauthentication("google", "127.0.0.1", owner, session.token)
        assertThat(finish(verified).first).isTrue()
        assertThat(service.poll(verified.flowId)).isEqualTo(SocialAuthPollView("COMPLETED"))
        // Verification belongs to the session that asked for it.
        assertStatus(403) { auth.deleteAccount(owner, "", otherSession.token) }
        auth.deleteAccount(owner, "", session.token)
        assertThat(auth.validate(session.token)).isNull()
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM app_owner_identity", Long::class.java)).isZero()
    }

    @Test
    fun `verified social account can set its first password once per verification`(@TempDir dir: Path) = withGoogle(dir) {
        val session = signIn()
        val owner = session.owner.id
        val input = ChangePasswordInput(newPassword = "FirstPassword1")
        assertStatus(403) { auth.changePassword(owner, input, session.token) }
        finish(service.startReauthentication("google", "127.0.0.1", owner, session.token))
        auth.changePassword(owner, input, session.token)
        assertThat(auth.security(owner).hasPassword).isTrue()
        assertThat(auth.login(LoginInput(session.owner.username, "FirstPassword1"), "127.0.0.1").owner.id).isEqualTo(owner)
        assertStatus(403) { auth.changePassword(owner, input, session.token) }
        // An expired verification no longer counts.
        jdbc.update("UPDATE app_session SET reauth_until=1")
        assertStatus(403) { auth.deleteAccount(owner, "", session.token) }
    }

    @Test
    fun `social sign-in cannot claim a private server before setup`(@TempDir dir: Path) = withGoogle(dir, allowRegistration = false) {
        val started = service.start("google", "127.0.0.1")
        assertThat(finish(started).first).isFalse()
        assertThat(service.poll(started.flowId).status).isEqualTo("FAILED")
        assertThat(auth.initialized()).isFalse()
        val setupToken = dir.resolve("setup-token").toFile().readText()
        assertThat(auth.setup(SetupInput("admin", "AdminPassword1", setupToken)).owner.username).isEqualTo("admin")
    }

    @Test
    fun `upgrade marks existing social accounts as having no usable password`(@TempDir dir: Path) = withGoogle(dir) {
        val social = signIn().owner.id
        val local = auth.register(RegisterInput("local-user", "LocalPassword1"), "127.0.0.1").owner.id
        for (column in listOf("password_set", "recovery_hash")) jdbc.execute("ALTER TABLE app_owner DROP COLUMN $column")
        jdbc.execute("ALTER TABLE app_session DROP COLUMN reauth_until")
        val upgraded = AuthService(jdbc, MailProperties(dataDirectory = dir.toString(), allowRegistration = true))
        assertThat(upgraded.security(social).hasPassword).isFalse()
        assertThat(upgraded.security(local).hasPassword).isTrue()
    }
}
