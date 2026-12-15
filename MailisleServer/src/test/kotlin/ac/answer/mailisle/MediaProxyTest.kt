package ac.answer.mailisle

import com.sun.net.httpserver.HttpServer
import org.assertj.core.api.Assertions.assertThat
import org.assertj.core.api.Assertions.assertThatThrownBy
import org.junit.jupiter.api.Test
import org.springframework.mock.web.MockHttpServletRequest
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.URI

class MediaProxyTest {
    private val png = byteArrayOf(0x89.toByte(),0x50,0x4E,0x47,0x0D,0x0A,0x1A,0x0A)
    private val publicAddress = InetAddress.getByName("93.184.216.34")

    private fun request(owner: String = "owner") = MockHttpServletRequest().apply {
        setAttribute("mailisleOwner",Owner(owner,"tester"))
    }
    private fun status(block: () -> Unit): Int =
        runCatching(block).exceptionOrNull().let { (it as ApiException).status }

    @Test fun `private, reserved and translated addresses are blocked while public ones pass`() {
        val blocked = listOf("127.0.0.1","10.1.2.3","172.20.0.1","192.168.1.1","169.254.169.254","100.64.0.1",
            "0.0.0.0","198.18.0.1","192.0.0.8","224.0.0.1","::1","::","fe80::1","fc00::1","fd12::1",
            "64:ff9b::7f00:1","2002:7f00:1::1","2001:0:4136:e378::1","::7f00:1","::ffff:10.0.0.1")
        for (address in blocked) assertThat(isBlockedMediaAddress(InetAddress.getByName(address))).describedAs(address).isTrue()
        for (address in listOf("93.184.216.34","8.8.8.8","2606:2800:220:1:248:1893:25c8:1946"))
            assertThat(isBlockedMediaAddress(InetAddress.getByName(address))).describedAs(address).isFalse()
    }

    @Test fun `the fetcher connects to the validated address without resolving the host again`() {
        val hosts = mutableListOf<String?>()
        val server = HttpServer.create(InetSocketAddress("127.0.0.1",0),0)
        server.createContext("/length.png") { exchange ->
            hosts.add(exchange.requestHeaders.getFirst("Host"))
            exchange.responseHeaders.add("Content-Type","image/png")
            exchange.sendResponseHeaders(200,png.size.toLong())
            exchange.responseBody.use { it.write(png) }
        }
        server.createContext("/chunked.png") { exchange ->
            exchange.sendResponseHeaders(200,0)
            exchange.responseBody.use { out -> repeat(3) { out.write(png); out.flush() } }
        }
        server.createContext("/large.png") { exchange ->
            exchange.sendResponseHeaders(200,0)
            exchange.responseBody.use { out -> repeat(20) { out.write(ByteArray(1024)) } }
        }
        server.start()
        try {
            val fetcher = PinnedHttpFetcher()
            val loopback = InetAddress.getByName("127.0.0.1")
            // rebind.invalid never resolves; a second lookup would fail the request.
            val base = "http://rebind.invalid:${server.address.port}"
            val byLength = fetcher.get(URI("$base/length.png?v=1"),loopback,1024)
            assertThat(byLength.status).isEqualTo(200)
            assertThat(byLength.body).isEqualTo(png)
            assertThat(byLength.header("content-type")).isEqualTo("image/png")
            assertThat(hosts).containsExactly("rebind.invalid:${server.address.port}")
            assertThat(fetcher.get(URI("$base/chunked.png"),loopback,1024).body).isEqualTo(png + png + png)
            assertThatThrownBy { fetcher.get(URI("$base/large.png"),loopback,4096) }.isInstanceOf(MediaTooLarge::class.java)
        } finally {
            server.stop(0)
        }
    }

    @Test fun `every hop is resolved once, validated, and fetched only at the checked address`() {
        val fetched = mutableListOf<Pair<String,InetAddress>>()
        val answers = mapOf(
            "images.example.test" to listOf(publicAddress),
            "mixed.example.test" to listOf(publicAddress,InetAddress.getByName("10.0.0.5")),
            "redirect.example.test" to listOf(publicAddress),
            "internal.example.test" to listOf(InetAddress.getByName("127.0.0.1")),
        )
        val controller = MediaProxyController({ host -> answers.getValue(host) },
            { uri,address,_ ->
                fetched.add(uri.host to address)
                if (uri.host == "redirect.example.test") PinnedResponse(302,mapOf("location" to listOf("http://internal.example.test/a.png")),ByteArray(0))
                else PinnedResponse(200,mapOf("content-type" to listOf("application/octet-stream")),png)
            },MediaProxyLimiter())

        val ok = controller.proxyImage("https://images.example.test/a.png",request())
        assertThat(ok.statusCode.value()).isEqualTo(200)
        assertThat(ok.headers.contentType.toString()).isEqualTo("image/png")
        assertThat(fetched).containsExactly("images.example.test" to publicAddress)

        // One private answer among public ones blocks the request before any connection.
        assertThat(status { controller.proxyImage("http://mixed.example.test/a.png",request()) }).isEqualTo(403)
        assertThat(status { controller.proxyImage("http://redirect.example.test/a.png",request()) }).isEqualTo(403)
        assertThat(fetched.map { it.first }).containsExactly("images.example.test","redirect.example.test")
        assertThat(status { controller.proxyImage("http://localhost/a.png",request()) }).isEqualTo(403)
        assertThat(status { controller.proxyImage("file:///etc/passwd",request()) }).isEqualTo(400)
    }

    @Test fun `each owner has its own request budget per minute`() {
        var now = 0L
        val controller = MediaProxyController({ listOf(publicAddress) },
            { _,_,_ -> PinnedResponse(200,mapOf("content-type" to listOf("image/png")),png) },
            MediaProxyLimiter(perMinute = 2,now = { now }))
        repeat(2) { controller.proxyImage("https://images.example.test/a.png",request("first")) }
        assertThat(status { controller.proxyImage("https://images.example.test/a.png",request("first")) }).isEqualTo(429)
        controller.proxyImage("https://images.example.test/a.png",request("second"))
        now += 60_000
        controller.proxyImage("https://images.example.test/a.png",request("first"))
    }
}
