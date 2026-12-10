package ac.answer.mailisle

import java.io.IOException
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ProxySelector
import java.net.SocketAddress
import java.net.URI

/** An optional CONNECT route for Google's token endpoint only; TLS still terminates at Google. */
internal class GoogleTokenProxySelector(value: String) : ProxySelector() {
    private val proxy: Proxy? = if (value.isBlank()) null else {
        val uri = runCatching { URI(value) }.getOrNull()
        require(uri != null && uri.scheme == "http" && !uri.host.isNullOrBlank() && uri.port in 1..65535 &&
            uri.userInfo == null && uri.query == null && uri.fragment == null && uri.rawPath.orEmpty() in listOf("", "/")) {
            "Google token proxy must be an HTTP proxy address with an explicit port and no credentials or path"
        }
        Proxy(Proxy.Type.HTTP, InetSocketAddress.createUnresolved(uri.host, uri.port))
    }

    override fun select(uri: URI): List<Proxy> = listOf(
        if (proxy != null && uri.scheme == "https" && uri.host == "oauth2.googleapis.com" &&
            uri.port in listOf(-1, 443) && uri.path == "/token" && uri.userInfo == null &&
            uri.query == null && uri.fragment == null) proxy else Proxy.NO_PROXY
    )

    // A failed proxy must not cause a fallback to a different route or leak request contents into logs.
    override fun connectFailed(uri: URI, address: SocketAddress, error: IOException) = Unit
}
