package ac.answer.mailisle

import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import java.io.IOException
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.nio.file.Files
import java.nio.file.Path
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/** Loopback only. Drop an acknowledgement after the server commits, never retry a write here. */
internal class StressNetwork(private val port: Int, private val dir: Path) : AutoCloseable {
    private val workers = Executors.newCachedThreadPool()
    private val client = HttpClient.newBuilder().version(HttpClient.Version.HTTP_1_1).build()
    private val sequence = AtomicInteger()
    val offline = AtomicInteger()
    val dropped = AtomicInteger()
    val weak = AtomicInteger()
    val failedReads = AtomicInteger()
    private val server = HttpServer.create(InetSocketAddress("127.0.0.1",0),0).apply {
        executor = workers
        createContext("/api/v1/") { exchange ->
            exchange.use {
                try { forward(it) } catch (_: IOException) { /* peer cancelled */ }
            }
        }
        start()
    }
    val listenPort get() = server.address.port

    private fun forward(exchange: HttpExchange) {
        if (Files.exists(dir.resolve("offline"))) {
            offline.incrementAndGet()
            return
        }
        val slow = Files.exists(dir.resolve("weak"))
        val latency = if (slow) 200L + (weak.incrementAndGet() % 5)*50L else 80L
        Thread.sleep(latency)
        val body = exchange.requestBody.readAllBytes()
        val uri = exchange.requestURI
        if (exchange.requestMethod=="GET" && uri.path in setOf("/api/v1/messages","/api/v1/conversations")
            && Files.deleteIfExists(dir.resolve("fail-" + uri.path.substringAfterLast('/')))) {
            failedReads.incrementAndGet()
            exchange.sendResponseHeaders(503,-1)
            return
        }
        val request = HttpRequest.newBuilder(URI.create("http://127.0.0.1:$port" + uri.rawPath +
            (uri.rawQuery?.let { "?$it" } ?: ""))).apply {
            for (key in listOf("Authorization","Content-Type","If-None-Match","Accept"))
                exchange.requestHeaders.getFirst(key)?.let { header(key,it) }
            method(exchange.requestMethod,if (body.isEmpty()) HttpRequest.BodyPublishers.noBody()
                else HttpRequest.BodyPublishers.ofByteArray(body))
        }.build()
        sequence.incrementAndGet()
        val response = client.send(request,HttpResponse.BodyHandlers.ofByteArray())
        if (uri.path == "/api/v1/messages/batch" && response.statusCode()==200 &&
            Files.deleteIfExists(dir.resolve("lose-batch-ack"))) {
            dropped.incrementAndGet()
            return
        }
        Thread.sleep(latency)
        for (key in listOf("Content-Type","ETag"))
            response.headers().firstValue(key).ifPresent { exchange.responseHeaders.add(key,it) }
        val bytes = response.body()
        exchange.sendResponseHeaders(response.statusCode(),if (bytes.isEmpty()) -1L else bytes.size.toLong())
        for (offset in bytes.indices step 8192) {
            val size = minOf(8192,bytes.size-offset)
            if (slow) Thread.sleep(size*1000L/131072)
            exchange.responseBody.write(bytes,offset,size)
            exchange.responseBody.flush()
        }
    }

    override fun close() {
        server.stop(0)
        workers.shutdownNow()
        println("STRESS HTTP forwarded=$sequence weak=$weak offline=$offline lost-ack=$dropped read-errors=$failedReads")
    }
}

/** Disconnect pooled IMAP connections and reject new connections until the link is restored. */
internal class ImapLink(private val port: Int) : AutoCloseable {
    private val listener = ServerSocket().apply { bind(InetSocketAddress("127.0.0.1",0)) }
    val listenPort get() = listener.localPort
    private val sockets = ConcurrentHashMap.newKeySet<Socket>()
    private val pool = Executors.newCachedThreadPool()
    @Volatile private var offline = false

    init {
        pool.execute {
            while (!listener.isClosed) {
                val incoming = try { listener.accept() } catch (_: IOException) { break }
                sockets.add(incoming)
                if (offline) {
                    incoming.close()
                    sockets.remove(incoming)
                    continue
                }
                val remote = Socket("127.0.0.1",port)
                sockets.add(remote)
                for ((source,target) in listOf(incoming to remote,remote to incoming)) pool.execute {
                    try {
                        source.getInputStream().copyTo(target.getOutputStream())
                    } catch (_: IOException) {
                        // The test closes both sides of a live connection.
                    } finally {
                        source.close()
                        target.close()
                        sockets.remove(source)
                    }
                }
            }
        }
    }

    fun disconnect() {
        offline = true
        sockets.forEach { it.close() }
    }
    fun reconnect() { offline = false }
    override fun close() {
        listener.close()
        disconnect()
        pool.shutdownNow()
    }
}
