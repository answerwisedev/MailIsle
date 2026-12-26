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
}
