package ac.answer.mailisle

import java.io.IOException
import java.io.InterruptedIOException
import java.net.*
import java.nio.file.Files
import java.nio.file.Path
import java.util.Hashtable
import java.util.concurrent.*
import java.util.concurrent.atomic.AtomicReference
import javax.naming.directory.InitialDirContext
import javax.net.SocketFactory

internal fun unsafeMailAddress(address: InetAddress): Boolean =
    address.isAnyLocalAddress || address.isLoopbackAddress || address.isSiteLocalAddress ||
        address.isLinkLocalAddress || address.isMulticastAddress ||
        (address.address.size == 16 && (address.address[0].toInt() and 0xfe) == 0xfc)

internal fun interface MailAddressResolver {
    fun lookup(host: String, fresh: Boolean): List<InetAddress>
    fun alternate(host: String): List<InetAddress> = emptyList()
}

/** Use the OS IPv4/NSS view first; a direct DNS query can repeat unreachable JVM answers. */
internal object SystemMailAddresses : MailAddressResolver {
    override fun lookup(host: String, fresh: Boolean): List<InetAddress> =
        if (fresh) systemMailIpv4(host) else InetAddress.getAllByName(host).toList()
    override fun alternate(host: String): List<InetAddress> {
        val context=InitialDirContext(Hashtable<String,String>().apply {
            put("java.naming.factory.initial","com.sun.jndi.dns.DnsContextFactory")
            put("com.sun.jndi.dns.timeout.initial","500")
            put("com.sun.jndi.dns.timeout.retries","1")
        })
        try {
            val records=context.getAttributes(host,arrayOf("A")).get("A") ?: return emptyList()
            return (0 until records.size()).map { index ->
                val literal=records.get(index).toString()
                if (!Regex("[0-9.]+").matches(literal)) throw UnknownHostException("Invalid DNS address")
                InetAddress.getByName(literal)
            }
        } finally { context.close() }
    }
}

/** Existing glibc utility only, no shell, no extra DNS service or hard-coded mail IP. */
internal fun systemMailIpv4(
    host: String,
    executable: Path = Path.of("/usr/bin/getent"),
    timeoutMs: Long = 1_000,
): List<InetAddress> {
    if (!Files.isExecutable(executable)) return emptyList()
    val process=try { ProcessBuilder(executable.toString(),"ahostsv4",host)
        .redirectError(ProcessBuilder.Redirect.DISCARD).start() }
        catch (_: IOException) { return emptyList() }
    try {
        process.outputStream.close()
        if (!process.waitFor(timeoutMs,TimeUnit.MILLISECONDS)) return emptyList()
        if (process.exitValue() != 0) return emptyList()
        val bytes=process.inputStream.readNBytes(8193)
        if (bytes.size > 8192) return emptyList()
        return String(bytes,Charsets.US_ASCII).lineSequence().mapNotNull { line ->
            val fields=line.trim().split(Regex("\\s+"))
            if (fields.size < 2 || fields[1] != "STREAM") return@mapNotNull null
            val parts=fields[0].split('.').map { it.toIntOrNull() ?: return@mapNotNull null }
            if (parts.size != 4 || parts.any { it !in 0..255 }) return@mapNotNull null
            InetAddress.getByAddress(parts.map { it.toByte() }.toByteArray())
        }.distinctBy { it.hostAddress }.toList()
    } finally {
        process.destroyForcibly()
        process.inputStream.close()
        process.errorStream.close()
    }
}

// At most two DNS calls can outlive their deadline; never grow a thread/queue per failure.
private val mailDnsTasks=ThreadPoolExecutor(0,2,30,TimeUnit.SECONDS,SynchronousQueue(),
    ThreadFactory { task -> Thread(task,"mail-dns").apply { isDaemon=true } },ThreadPoolExecutor.AbortPolicy())

/** TCP-only fallback. Angus still performs TLS/SNI/hostname checks using the original host. */
internal class MailSocketFactory(
    private val endpoint: Endpoint,
    private val properties: MailProperties,
    private val resolver: MailAddressResolver = SystemMailAddresses,
    private val socket: () -> Socket = { Socket(Proxy.NO_PROXY) },
) : SocketFactory() {
    private data class FailedAddress(val address: InetAddress, val failedAt: Long)

    private val log=org.slf4j.LoggerFactory.getLogger(javaClass)
    private val lastFailure = AtomicReference<FailedAddress?>()
    override fun createSocket(): Socket = ConnectingSocket()
    override fun createSocket(host: String, port: Int): Socket = createSocket().apply {
        connect(InetSocketAddress.createUnresolved(host,port),properties.connectionTimeoutMs)
    }
    override fun createSocket(host: String, port: Int, local: InetAddress, localPort: Int): Socket = createSocket().apply {
        bind(InetSocketAddress(local,localPort));connect(InetSocketAddress.createUnresolved(host,port),properties.connectionTimeoutMs)
    }
    override fun createSocket(host: InetAddress, port: Int): Socket = throw SocketException("Use the configured mail hostname")
    override fun createSocket(host: InetAddress, port: Int, local: InetAddress, localPort: Int): Socket =
        throw SocketException("Use the configured mail hostname")

    private inner class ConnectingSocket : Socket() {
        private var delegate=socket()
        private var local: SocketAddress? = null
        override fun connect(address: SocketAddress) = connect(address,properties.connectionTimeoutMs)
        override fun connect(address: SocketAddress, timeout: Int) {
            if (delegate.isClosed || delegate.isConnected) throw SocketException("Socket is not available")
            val target=address as? InetSocketAddress ?: throw SocketException("Invalid mail endpoint")
            if (!target.hostString.equals(endpoint.host,true) || target.port != endpoint.port)
                throw SocketException("Unexpected mail endpoint")
            val budget=minOf(if (timeout > 0) timeout else properties.connectionTimeoutMs,properties.connectionTimeoutMs).coerceAtLeast(1)
            log.info("Mail TCP route for {} requestedTimeoutMs={} budgetMs={}",endpoint.host,timeout,budget)
            val deadline=System.nanoTime()+TimeUnit.MILLISECONDS.toNanos(budget.toLong())
            fun remaining()=TimeUnit.NANOSECONDS.toMillis(deadline-System.nanoTime()).coerceAtLeast(0).toInt()
            val tried=mutableSetOf<String>()
            var failure: IOException=SocketTimeoutException("Mail TCP connection timed out")
            val readTimeout=delegate.soTimeout
            fun resolve(fresh: Boolean, alternate: Boolean = false): List<InetAddress> {
                val start=System.nanoTime()
                if (remaining() <= 0) {
                    log.warn("Mail DNS skipped for {} fresh={} budgetMs={}",endpoint.host,fresh,budget)
                    return emptyList()
                }
                val task=try { mailDnsTasks.submit(Callable {
                    if (alternate) resolver.alternate(endpoint.host) else resolver.lookup(endpoint.host,fresh)
                }) }
                    catch (_: RejectedExecutionException) {
                        log.warn("Mail DNS busy for {} fresh={} workers={}",endpoint.host,fresh,mailDnsTasks.activeCount)
                        return emptyList()
                    }
                return try {
                    val addresses=task.get(minOf(1500,remaining()).toLong(),TimeUnit.MILLISECONDS)
                    if (fresh) log.info("Mail DNS refreshed for {} alternate={} candidates={} elapsedMs={}",endpoint.host,alternate,
                        addresses.joinToString(",") { it.hostAddress },TimeUnit.NANOSECONDS.toMillis(System.nanoTime()-start))
                    addresses
                }
                catch (e: InterruptedException) {
                    Thread.currentThread().interrupt()
                    throw InterruptedIOException("Mail DNS lookup interrupted").apply { initCause(e) }
                }
                catch (e: Exception) {
                    val types=generateSequence<Throwable>(e) { it.cause }.take(5).joinToString("/") { it.javaClass.simpleName }
                    log.warn("Mail DNS failed for {} fresh={} types={} elapsedMs={} remainingMs={}",endpoint.host,fresh,types,
                        TimeUnit.NANOSECONDS.toMillis(System.nanoTime()-start),remaining())
                    emptyList()
                }
                finally { task.cancel(true) }
            }
            fun attempt(addresses: List<InetAddress>, limit: Int): Boolean {
                if (!properties.allowPrivateMailHosts && addresses.any(::unsafeMailAddress))
                    throw SocketException("Unsafe mail server address")
                val recentFailure = lastFailure.get()?.takeIf {
                    System.nanoTime() - it.failedAt < TimeUnit.SECONDS.toNanos(30)
                }
                val order = compareBy<InetAddress> { it.address.size }.thenBy { it == recentFailure?.address }
                for (ip in addresses.sortedWith(order).distinctBy { it.hostAddress }
                    .filterNot { it.hostAddress in tried }.take(limit)) {
                    if (tried.size >= 6) break
                    if (remaining() <= 0 || !tried.add(ip.hostAddress)) continue
                    try {
                        delegate.connect(InetSocketAddress(ip,endpoint.port),minOf(2000,remaining()).coerceAtLeast(1))
                        if (ip == recentFailure?.address) lastFailure.compareAndSet(recentFailure,null)
                        if (tried.size > 1) log.info("Mail TCP recovered for {} after {} failed addresses",endpoint.host,tried.size-1)
                        return true
                    } catch (e: IOException) {
                        lastFailure.set(FailedAddress(ip,System.nanoTime()))
                        log.warn("Mail TCP attempt failed for {} at {}: {}",endpoint.host,ip.hostAddress,e.javaClass.simpleName)
                        failure=e
                        delegate.close()
                        delegate=socket().apply { soTimeout=readTimeout;local?.let { bind(it) } }
                    }
                }
                return false
            }
            try {
                val initial=resolve(false).ifEmpty { listOfNotNull(target.address) }
                if (attempt(initial,2)) return
                val refreshed=resolve(true)
                if (attempt(refreshed,2)) return
                // Non-empty NSS results can still repeat failed addresses. Give
                // the other system DNS view its own bounded opportunity as well.
                val alternateLimit=if (refreshed.isEmpty()) 4 else 2
                val beforeAlternate=tried.size
                if (attempt(resolve(true,alternate=true),alternateLimit)) return
                // Retry DNS only after the first answer has failed to connect.
                val retryLimit=minOf(2,alternateLimit-(tried.size-beforeAlternate))
                if (refreshed.isEmpty() && retryLimit > 0 && attempt(resolve(true,alternate=true),retryLimit)) return
                throw failure
            } catch (e: Exception) { delegate.close();throw e }
        }
        override fun bind(address: SocketAddress?) { local=address;delegate.bind(address) }
        override fun getInputStream() = delegate.getInputStream()
        override fun getOutputStream() = delegate.getOutputStream()
        override fun close() { delegate.close();super.close() }
        override fun getInetAddress() = delegate.inetAddress
        override fun getLocalAddress() = delegate.localAddress
        override fun getPort() = delegate.port
        override fun getLocalPort() = delegate.localPort
        override fun getRemoteSocketAddress() = delegate.remoteSocketAddress
        override fun getLocalSocketAddress() = delegate.localSocketAddress
        override fun getChannel() = delegate.channel
        override fun isConnected() = delegate.isConnected
        override fun isBound() = delegate.isBound
        override fun isClosed() = delegate.isClosed
        override fun isInputShutdown() = delegate.isInputShutdown
        override fun isOutputShutdown() = delegate.isOutputShutdown
        override fun shutdownInput() = delegate.shutdownInput()
        override fun shutdownOutput() = delegate.shutdownOutput()
        override fun setSoTimeout(value: Int) { delegate.soTimeout=value }
        override fun getSoTimeout() = delegate.soTimeout
        override fun setTcpNoDelay(value: Boolean) { delegate.tcpNoDelay=value }
        override fun getTcpNoDelay() = delegate.tcpNoDelay
        override fun setKeepAlive(value: Boolean) { delegate.keepAlive=value }
        override fun getKeepAlive() = delegate.keepAlive
        override fun setReuseAddress(value: Boolean) { delegate.reuseAddress=value }
        override fun getReuseAddress() = delegate.reuseAddress
        override fun setSendBufferSize(value: Int) { delegate.sendBufferSize=value }
        override fun getSendBufferSize() = delegate.sendBufferSize
        override fun setReceiveBufferSize(value: Int) { delegate.receiveBufferSize=value }
        override fun getReceiveBufferSize() = delegate.receiveBufferSize
        override fun setSoLinger(on: Boolean, value: Int) = delegate.setSoLinger(on,value)
        override fun getSoLinger() = delegate.soLinger
        override fun setOOBInline(value: Boolean) { delegate.oobInline=value }
        override fun getOOBInline() = delegate.oobInline
        override fun setTrafficClass(value: Int) { delegate.trafficClass=value }
        override fun getTrafficClass() = delegate.trafficClass
        override fun sendUrgentData(value: Int) = delegate.sendUrgentData(value)
        override fun setPerformancePreferences(connection: Int, latency: Int, bandwidth: Int) =
            delegate.setPerformancePreferences(connection,latency,bandwidth)
    }
}
