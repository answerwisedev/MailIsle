package ac.answer.mailisle

import com.fasterxml.jackson.module.kotlin.jacksonObjectMapper
import com.sun.net.httpserver.HttpServer
import org.assertj.core.api.Assertions.assertThat
import org.assertj.core.api.Assertions.assertThatThrownBy
import org.junit.jupiter.api.AfterEach
import org.junit.jupiter.api.Test
import java.net.InetSocketAddress
import java.net.URLDecoder
import java.net.URI
import java.net.Proxy
import java.net.ServerSocket
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit

class OAuthTransportTest {
    private val server=HttpServer.create(InetSocketAddress("127.0.0.1",0),0).apply {start()}
    private val provider=OAuthProviders(OAuthProperties(google=OAuthClient("client-id","secret+with&characters","http://127.0.0.1:8086/api/v1/oauth/callback/google")))
        .get("google").copy(tokenUri="http://127.0.0.1:${server.address.port}/token")
    private val remote=ProviderOAuthRemote(jacksonObjectMapper())
    @AfterEach fun stop() {server.stop(0)}
    private fun respond(status: Int, body: String, inspect: (String) -> Unit = {}) {
        server.createContext("/token") { exchange ->
            inspect(String(exchange.requestBody.readAllBytes(),Charsets.UTF_8))
            val bytes=body.toByteArray(Charsets.UTF_8)
            exchange.responseHeaders.set("Content-Type","application/json");exchange.sendResponseHeaders(status,bytes.size.toLong())
            exchange.responseBody.use {it.write(bytes)}
        }
    }
    @Test fun `token transport sends encoded confidential client and PKCE and parses response`() {
        var fields=emptyMap<String,String>()
        respond(200,"""{"access_token":"access","refresh_token":"refresh","token_type":"Bearer","expires_in":3600,"scope":"https://mail.google.com/"}""") { body ->
            fields=body.split('&').associate { val p=it.split('=',limit=2);URLDecoder.decode(p[0],Charsets.UTF_8) to URLDecoder.decode(p[1],Charsets.UTF_8) }
        }
        val result=remote.token(provider,mapOf("grant_type" to "authorization_code","code" to "code+&","code_verifier" to "verifier"))
        assertThat(fields).containsEntry("client_secret","secret+with&characters").containsEntry("code","code+&").containsEntry("code_verifier","verifier")
        assertThat(result.accessToken).isEqualTo("access");assertThat(result.refreshToken).isEqualTo("refresh");assertThat(result.expiresIn).isEqualTo(3600)
    }
    @Test fun `provider errors never echo secret error descriptions`() {
        respond(400,"""{"error":"invalid_grant","error_description":"secret+with&characters private provider text"}""")
        assertThatThrownBy {remote.token(provider,mapOf("grant_type" to "refresh_token","refresh_token" to "private-refresh"))}
            .isInstanceOf(ApiException::class.java).hasMessageNotContaining("private").hasMessageNotContaining("secret+")
    }
    @Test fun `a token response without Bearer type is rejected`() {
        respond(200,"""{"access_token":"access","expires_in":3600}""")
        assertThatThrownBy {remote.token(provider,mapOf("grant_type" to "authorization_code"))}.isInstanceOf(ApiException::class.java)
    }
    @Test fun `configured proxy only routes the exact Google HTTPS token endpoint`() {
        val selector=GoogleTokenProxySelector("http://127.0.0.1:3128")
        assertThat(selector.select(URI("https://oauth2.googleapis.com/token")).single().type()).isEqualTo(Proxy.Type.HTTP)
        for (uri in listOf("https://login.microsoftonline.com/common/oauth2/v2.0/token", "http://oauth2.googleapis.com/token",
            "https://oauth2.googleapis.com.evil.test/token", "https://oauth2.googleapis.com:444/token",
            "https://oauth2.googleapis.com/other", "https://oauth2.googleapis.com/token?secret=value")) {
            assertThat(selector.select(URI(uri))).containsExactly(Proxy.NO_PROXY)
        }
        assertThat(GoogleTokenProxySelector("").select(URI("https://oauth2.googleapis.com/token"))).containsExactly(Proxy.NO_PROXY)
        for (value in listOf("https://proxy.test:443", "http://user:secret@proxy.test:3128", "http://proxy.test",
            "http://proxy.test:3128/path", "http://proxy.test:3128?secret=value")) {
            assertThatThrownBy {GoogleTokenProxySelector(value)}.isInstanceOf(IllegalArgumentException::class.java)
                .hasMessageNotContaining("secret=value").hasMessageNotContaining("user:secret")
        }
    }
    @Test fun `Google proxy receives CONNECT without any OAuth credentials before TLS`() {
        ServerSocket(0, 1, java.net.InetAddress.getByName("127.0.0.1")).use { proxy ->
            proxy.soTimeout=5000
            val request=CompletableFuture.supplyAsync {
                proxy.accept().use { socket ->
                    socket.soTimeout=5000
                    val reader=socket.getInputStream().bufferedReader(Charsets.US_ASCII)
                    val lines=mutableListOf<String>()
                    while (true) {val line=reader.readLine() ?: break;if(line.isEmpty())break;lines+=line}
                    socket.getOutputStream().write("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".toByteArray())
                    lines.joinToString("\n")
                }
            }
            val proxied=ProviderOAuthRemote(jacksonObjectMapper(),OAuthProperties(googleTokenProxy="http://127.0.0.1:${proxy.localPort}"))
            assertThatThrownBy {proxied.token(provider.copy(tokenUri="https://oauth2.googleapis.com/token"),
                mapOf("grant_type" to "refresh_token","refresh_token" to "private-refresh"))}.isInstanceOf(ApiException::class.java)
            assertThat(request.get(6,TimeUnit.SECONDS)).startsWith("CONNECT oauth2.googleapis.com:443 HTTP/1.1")
                .doesNotContain("client_secret", "private-refresh", "secret+with")
        }
    }
    @Test fun `Microsoft token exchange stays direct when Google proxy is configured`() {
        respond(200,"""{"access_token":"access","token_type":"Bearer","expires_in":3600}""")
        val proxied=ProviderOAuthRemote(jacksonObjectMapper(),OAuthProperties(googleTokenProxy="http://127.0.0.1:1"))
        assertThat(proxied.token(provider.copy(id="microsoft"),mapOf("grant_type" to "authorization_code")).accessToken).isEqualTo("access")
    }
}
