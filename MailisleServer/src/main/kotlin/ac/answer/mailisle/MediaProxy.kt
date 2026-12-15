package ac.answer.mailisle

import jakarta.servlet.http.HttpServletRequest
import org.springframework.http.MediaType
import org.springframework.http.ResponseEntity
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RequestParam
import org.springframework.web.bind.annotation.RestController
import java.io.BufferedInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URI
import java.nio.charset.StandardCharsets
import java.util.concurrent.ConcurrentHashMap
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory

private const val MEDIA_MAX_BYTES = 10 * 1024 * 1024
private const val MEDIA_MAX_REDIRECTS = 4
// A newsletter can hold dozens of images; this bounds abuse of the proxy as a general fetcher.
private const val MEDIA_REQUESTS_PER_MINUTE = 300

/** True for addresses an external image must never resolve to: private, local, reserved or translated. */
internal fun isBlockedMediaAddress(address: InetAddress): Boolean {
    if (address.isAnyLocalAddress || address.isLoopbackAddress || address.isLinkLocalAddress ||
        address.isSiteLocalAddress || address.isMulticastAddress) return true
    val raw = address.address
    if (address is Inet4Address) {
        val b0 = raw[0].toInt() and 0xFF
        val b1 = raw[1].toInt() and 0xFF
        val b2 = raw[2].toInt() and 0xFF
        return b0 == 0 || b0 == 10 || b0 == 127 || b0 >= 224 ||
            (b0 == 100 && b1 in 64..127) ||            // CGNAT 100.64.0.0/10
            (b0 == 169 && b1 == 254) ||
            (b0 == 172 && b1 in 16..31) ||
            (b0 == 192 && b1 == 168) ||
            (b0 == 192 && b1 == 0 && b2 in setOf(0,2)) || // IETF protocol assignments, TEST-NET-1
            (b0 == 198 && b1 in 18..19) ||             // benchmarking 198.18.0.0/15
            (b0 == 198 && b1 == 51 && b2 == 100) || (b0 == 203 && b1 == 0 && b2 == 113)
    }
    if (address is Inet6Address) {
        val b0 = raw[0].toInt() and 0xFF
        val b1 = raw[1].toInt() and 0xFF
        if ((b0 and 0xFE) == 0xFC) return true                       // fc00::/7 unique local
        if (b0 == 0x20 && b1 == 0x02) return true                    // 2002::/16 6to4 can embed any IPv4
        if (b0 == 0x20 && b1 == 0x01 && raw[2].toInt() == 0 && raw[3].toInt() == 0) return true // Teredo 2001::/32
        if (b0 == 0x00 && b1 == 0x64 && (raw[2].toInt() and 0xFF) == 0xFF && (raw[3].toInt() and 0xFF) == 0x9B)
            return true                                              // NAT64 64:ff9b::/96 and 64:ff9b:1::/48
        // IPv4-compatible ::a.b.c.d; IPv4-mapped addresses already arrive as Inet4Address.
        if (raw.take(12).all { it.toInt() == 0 }) return true
    }
    return false
}

internal class PinnedResponse(val status: Int, val headers: Map<String,List<String>>, val body: ByteArray) {
    fun header(name: String): String? = headers[name.lowercase()]?.firstOrNull()
}

internal class MediaTooLarge : IOException("media too large")

/** Fetches one URL over a connection to an address the caller has already validated. */
internal fun interface PinnedFetch {
    fun get(uri: URI, address: InetAddress, maxBytes: Int): PinnedResponse
}

/**
 * A minimal HTTP/1.1 GET client that connects to the given address instead of resolving the host again,
 * so DNS rebinding cannot swap a validated public address for an internal one. TLS still verifies the
 * certificate against the URL's host name and sends it as SNI.
 */
internal class PinnedHttpFetcher(private val connectTimeoutMs: Int = 10_000, private val readTimeoutMs: Int = 18_000,
    private val totalTimeoutMs: Long = 30_000, private val tls: SSLSocketFactory = SSLSocketFactory.getDefault() as SSLSocketFactory,
) : PinnedFetch {
    override fun get(uri: URI, address: InetAddress, maxBytes: Int): PinnedResponse {
        val https = uri.scheme.equals("https",true)
        val port = if (uri.port != -1) uri.port else if (https) 443 else 80
        val host = uri.host.removePrefix("[").removeSuffix("]")
        val deadline = System.nanoTime() + totalTimeoutMs * 1_000_000
        val raw = Socket()
        try {
            raw.connect(InetSocketAddress(address,port),connectTimeoutMs)
            raw.soTimeout = readTimeoutMs
            val socket = if (!https) raw else (tls.createSocket(raw,host,port,true) as SSLSocket).apply {
                sslParameters = sslParameters.apply {
                    endpointIdentificationAlgorithm = "HTTPS"
                    if (!host.contains(':') && !host.all { it.isDigit() || it == '.' }) serverNames = listOf(SNIHostName(host))
                }
                startHandshake()
            }
            val authority = (if (host.contains(':')) "[$host]" else host) +
                if (uri.port == -1 || uri.port == (if (https) 443 else 80)) "" else ":${uri.port}"
            val target = (uri.rawPath?.ifEmpty { "/" } ?: "/") + (uri.rawQuery?.let { "?$it" } ?: "")
            val request = "GET $target HTTP/1.1\r\nHost: $authority\r\n" +
                "User-Agent: Mozilla/5.0 (compatible; MailIsle image proxy)\r\n" +
                "Accept: image/avif,image/webp,image/png,image/jpeg,image/gif,*/*;q=0.8\r\n" +
                "Accept-Encoding: identity\r\nConnection: close\r\n\r\n"
            socket.getOutputStream().apply { write(request.toByteArray(StandardCharsets.ISO_8859_1)); flush() }
            val input = Deadline(BufferedInputStream(socket.getInputStream()),deadline)
            var (status,headers) = readHead(input)
            while (status in 100..199) { val next = readHead(input); status = next.first; headers = next.second }
            // A redirect needs only its Location header.
            if (status in 300..399) return PinnedResponse(status,headers,ByteArray(0))
            val body = when {
                headers["transfer-encoding"]?.any { it.contains("chunked",true) } == true -> readChunked(input,maxBytes)
                headers["content-length"] != null -> {
                    val length = headers.getValue("content-length").first().trim().toLongOrNull()
                        ?: throw IOException("invalid content length")
                    if (length > maxBytes) throw MediaTooLarge()
                    input.readExactly(length.toInt())
                }
                else -> readToEnd(input,maxBytes)
            }
            return PinnedResponse(status,headers,body)
        } finally {
            runCatching { raw.close() }
        }
    }

    /** Fails a read once the overall deadline passes, so a slow server cannot hold the request open. */
    private class Deadline(private val source: InputStream, private val deadlineNanos: Long) : InputStream() {
        private fun check() { if (System.nanoTime() > deadlineNanos) throw IOException("image fetch timed out") }
        override fun read(): Int { check(); return source.read() }
        override fun read(b: ByteArray, off: Int, len: Int): Int { check(); return source.read(b,off,len) }
        fun readExactly(length: Int): ByteArray {
            val out = ByteArray(length)
            var offset = 0
            while (offset < length) {
                val n = read(out,offset,length - offset)
                if (n < 0) throw IOException("truncated response")
                offset += n
            }
            return out
        }
    }

    private fun readLine(input: InputStream): String {
        val line = ByteArrayOutputStream()
        while (true) {
            val b = input.read()
            if (b < 0) throw IOException("unexpected end of response")
            if (b == '\n'.code) break
            if (b != '\r'.code) line.write(b)
            if (line.size() > 8 * 1024) throw IOException("response line too long")
        }
        return line.toString(StandardCharsets.ISO_8859_1)
    }

    private fun readHead(input: InputStream): Pair<Int,Map<String,List<String>>> {
        val statusLine = readLine(input)
        val status = Regex("^HTTP/1\\.[01] (\\d{3})(?: .*)?$").find(statusLine)?.groupValues?.get(1)?.toInt()
            ?: throw IOException("invalid status line")
        val headers = linkedMapOf<String,MutableList<String>>()
        var size = 0
        while (true) {
            val line = readLine(input)
            if (line.isEmpty()) break
            size += line.length
            if (size > 64 * 1024 || headers.size > 100) throw IOException("response headers too large")
            val colon = line.indexOf(':')
            if (colon <= 0) throw IOException("invalid header")
            headers.getOrPut(line.substring(0,colon).trim().lowercase()) { mutableListOf() }.add(line.substring(colon + 1).trim())
        }
        return status to headers
    }

    private fun readChunked(input: Deadline, maxBytes: Int): ByteArray {
        val out = ByteArrayOutputStream()
        while (true) {
            val size = readLine(input).substringBefore(';').trim().toLongOrNull(16) ?: throw IOException("invalid chunk")
            if (size == 0L) break
            if (out.size() + size > maxBytes) throw MediaTooLarge()
            out.write(input.readExactly(size.toInt()))
            if (readLine(input).isNotEmpty()) throw IOException("invalid chunk terminator")
        }
        while (readLine(input).isNotEmpty()) { /* trailers */ }
        return out.toByteArray()
    }

    private fun readToEnd(input: InputStream, maxBytes: Int): ByteArray {
        val out = ByteArrayOutputStream()
        val buffer = ByteArray(16 * 1024)
        while (true) {
            val n = input.read(buffer)
            if (n < 0) break
            if (out.size() + n > maxBytes) throw MediaTooLarge()
            out.write(buffer,0,n)
        }
        return out.toByteArray()
    }
}

/** A fixed one-minute window per owner. */
internal class MediaProxyLimiter(private val perMinute: Int = MEDIA_REQUESTS_PER_MINUTE,
    private val now: () -> Long = System::currentTimeMillis) {
    private val windows = ConcurrentHashMap<String,Pair<Long,Int>>()
    fun allow(ownerId: String): Boolean {
        val time = now()
        val window = windows.compute(ownerId) { _, old ->
            if (old == null || time - old.first >= 60_000) time to 1 else old.first to old.second + 1
        }!!
        if (windows.size > 10_000) windows.entries.removeIf { time - it.value.first >= 60_000 }
        return window.second <= perMinute
    }
}

@RestController
@RequestMapping("/api/v1/media")
class MediaProxyController {
    private val resolve: (String) -> List<InetAddress>
    private val fetch: PinnedFetch
    private val limiter: MediaProxyLimiter

    // No primary constructor, so Spring uses the no-argument one; tests pass their own parts.
    constructor() : this({ host -> InetAddress.getAllByName(host).toList() },PinnedHttpFetcher(),MediaProxyLimiter())
    internal constructor(resolve: (String) -> List<InetAddress>, fetch: PinnedFetch, limiter: MediaProxyLimiter) {
        this.resolve = resolve
        this.fetch = fetch
        this.limiter = limiter
    }

    @GetMapping("/proxy")
    fun proxyImage(@RequestParam url: String, request: HttpServletRequest): ResponseEntity<ByteArray> {
        val ownerId = owner(request).id
        val trimmed = url.trim()
        if (trimmed.isEmpty() || trimmed.length > 2048) throw ApiException(400, "图片地址无效")
        if (!limiter.allow(ownerId)) throw ApiException(429, "图片加载过于频繁，请稍后再试")
        var current = parse(trimmed)
        for (hop in 0..MEDIA_MAX_REDIRECTS) {
            val response = fetchValidated(current)
            if (response.status in setOf(301,302,303,307,308)) {
                val location = response.header("location")?.trim().orEmpty()
                if (location.isEmpty() || hop == MEDIA_MAX_REDIRECTS) throw ApiException(502, "外部图片重定向过多")
                // Every redirect target is parsed, resolved and validated again before connecting.
                current = parse(runCatching { current.resolve(location).toString() }.getOrElse { throw ApiException(502, "外部图片重定向无效") })
                continue
            }
            if (response.status != 200) throw ApiException(502, "外部图片返回 HTTP ${response.status}")
            val rawType = response.header("content-type").orEmpty().substringBefore(';').trim().lowercase()
            val mediaType = resolveImageMediaType(rawType,response.body) ?: throw ApiException(415, "目标资源不是有效的图片")
            return ResponseEntity.ok()
                .contentType(mediaType)
                .header("X-Content-Type-Options", "nosniff")
                .header("Cache-Control", "private, max-age=3600")
                .body(response.body)
        }
        throw ApiException(502, "外部图片重定向过多")
    }

    /** Resolves once, rejects any non-public answer, then connects only to the addresses just checked. */
    private fun fetchValidated(uri: URI): PinnedResponse {
        val host = uri.host.removePrefix("[").removeSuffix("]")
        val addresses = try { resolve(host) } catch (_: Exception) { throw ApiException(502, "无法解析图片主机") }
        if (addresses.isEmpty() || addresses.any(::isBlockedMediaAddress)) throw ApiException(403, "禁止访问私网或保留地址")
        var failure: Exception? = null
        for (address in addresses) {
            try {
                return fetch.get(uri,address,MEDIA_MAX_BYTES)
            } catch (_: MediaTooLarge) {
                throw ApiException(413, "外部图片超过 10 MB 限制")
            } catch (error: Exception) {
                failure = error
            }
        }
        throw ApiException(502, "外部图片获取失败").also { if (failure != null) it.addSuppressed(failure) }
    }

    private fun parse(raw: String): URI {
        val uri = try { URI(raw) } catch (_: Exception) { throw ApiException(400, "图片地址格式无效") }
        val scheme = uri.scheme?.lowercase()
        if (scheme != "http" && scheme != "https") throw ApiException(400, "仅支持 HTTP/HTTPS 图片地址")
        if (!uri.userInfo.isNullOrEmpty()) throw ApiException(400, "不允许携带凭据的图片地址")
        val host = uri.host?.trim()?.lowercase()
        if (host.isNullOrEmpty() || host == "localhost" || host.endsWith(".localhost") || host.endsWith(".local") ||
            host.endsWith(".internal")) throw ApiException(403, "禁止访问内网图片地址")
        return uri
    }

    private fun resolveImageMediaType(contentType: String, bytes: ByteArray): MediaType? {
        if (contentType.startsWith("image/")) {
            return try { MediaType.parseMediaType(contentType) } catch (_: Exception) { MediaType.IMAGE_PNG }
        }
        if (bytes.size >= 4) {
            if (bytes[0] == 0x89.toByte() && bytes[1] == 0x50.toByte() && bytes[2] == 0x4E.toByte() && bytes[3] == 0x47.toByte())
                return MediaType.IMAGE_PNG
            if (bytes[0] == 0xFF.toByte() && bytes[1] == 0xD8.toByte() && bytes[2] == 0xFF.toByte()) return MediaType.IMAGE_JPEG
            if (bytes[0] == 0x47.toByte() && bytes[1] == 0x49.toByte() && bytes[2] == 0x46.toByte()) return MediaType.IMAGE_GIF
            if (bytes.size >= 12 && bytes[0] == 0x52.toByte() && bytes[1] == 0x49.toByte() &&
                bytes[8] == 0x57.toByte() && bytes[9] == 0x45.toByte() && bytes[10] == 0x42.toByte() && bytes[11] == 0x50.toByte())
                return MediaType("image","webp")
        }
        return null
    }
}
