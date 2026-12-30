package ac.answer.mailisle

import com.icegreen.greenmail.util.GreenMail
import com.icegreen.greenmail.util.ServerSetup
import jakarta.mail.Folder
import jakarta.mail.Session
import jakarta.mail.internet.MimeMessage
import org.assertj.core.api.Assertions.assertThat
import org.assertj.core.api.Assertions.assertThatThrownBy
import org.eclipse.angus.mail.util.SocketFetcher
import org.junit.jupiter.api.Test
import java.io.IOException
import java.io.InterruptedIOException
import java.net.*
import java.nio.file.Files
import java.util.Properties
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class MailSocketFactoryTest {
    private val good=InetAddress.getByName("127.0.0.1")
    private val refused=InetAddress.getByName("::1")
    private val props=MailProperties(connectionTimeoutMs=1500,allowPrivateMailHosts=true)

    @Test fun `system IPv4 lookup uses literal arguments and bounded STREAM addresses`() {
        val script=Files.createTempFile("mail-nss-test-",".sh")
        try {
            Files.writeString(script,"""
                #!/bin/sh
                [ "${'$'}1" = "ahostsv4" ] && [ "${'$'}2" = "imap.gmail.com" ] || exit 2
                printf '127.0.0.1 STREAM imap.gmail.com\n127.0.0.1 DGRAM\n127.0.0.1 RAW\n192.0.2.1 STREAM\n999.1.1.1 STREAM\n'
            """.trimIndent())
            check(script.toFile().setExecutable(true))
            assertThat(systemMailIpv4("imap.gmail.com",script,timeoutMs = 5_000).map { it.hostAddress }).containsExactly("127.0.0.1","192.0.2.1")
            assertThat(systemMailIpv4("imap.gmail.com; echo injected",script,timeoutMs = 5_000)).isEmpty()
        } finally {Files.deleteIfExists(script)}
    }
    @Test fun `a stalled system resolver process is stopped within its own deadline`() {
        val script=Files.createTempFile("mail-nss-timeout-",".sh")
        try {
            Files.writeString(script,"#!/bin/sh\nexec sleep 5\n")
            check(script.toFile().setExecutable(true))
            val start=System.nanoTime()
            assertThat(systemMailIpv4("imap.gmail.com",script)).isEmpty()
            assertThat(TimeUnit.NANOSECONDS.toMillis(System.nanoTime()-start)).isLessThan(3000)
        } finally {Files.deleteIfExists(script)}
    }

    @Test fun `failed cached address uses fresh DNS and keeps stream timeout and endpoint identity`() {
        ServerSocket(0,1,good).use { server ->
            val lookups=mutableListOf<Boolean>()
            val factory=MailSocketFactory(Endpoint("imap.gmail.com",server.localPort),props,MailAddressResolver { _,fresh ->
                lookups.add(fresh);listOf(if (fresh) good else refused)
            })
            factory.createSocket().use { socket ->
                socket.soTimeout=1234
                socket.connect(InetSocketAddress.createUnresolved("imap.gmail.com",server.localPort),1500)
                server.accept().use { peer ->
                    peer.getOutputStream().write(42)
                    assertThat(socket.getInputStream().read()).isEqualTo(42)
                }
                assertThat(socket.soTimeout).isEqualTo(1234)
                assertThat(socket.isConnected).isTrue()
                assertThat(lookups).containsExactly(false,true)
            }
            assertThatThrownBy {factory.createSocket("unexpected.example",server.localPort)}.isInstanceOf(SocketException::class.java)
        }
    }
    @Test fun `TCP attempts share one deadline rather than multiplying the timeout`() {
        val attempts=AtomicInteger()
        val factory=MailSocketFactory(Endpoint("imap.gmail.com",993),props.copy(connectionTimeoutMs=120),
            MailAddressResolver { _,_ -> listOf(good,refused) },socket={object : Socket() {
                override fun connect(address: SocketAddress, timeout: Int) {
                    attempts.incrementAndGet();Thread.sleep(timeout.toLong());throw SocketTimeoutException()
                }
            }})
        val start=System.nanoTime()
        assertThatThrownBy {factory.createSocket("imap.gmail.com",993)}.isInstanceOf(IOException::class.java)
        assertThat(TimeUnit.NANOSECONDS.toMillis(System.nanoTime()-start)).isLessThan(1000)
        assertThat(attempts.get()).isBetween(1,2)
    }
    @Test fun `a second socket tries a recently unreachable address after its peers`() {
        val unreachable = InetAddress.getByName("127.0.0.2")
        val attempts = mutableListOf<InetAddress>()
        ServerSocket(0,1,good).use { server ->
            val factory = MailSocketFactory(Endpoint("imap.gmail.com",server.localPort),props,
                MailAddressResolver { _,_ -> listOf(unreachable,good) },socket={ object : Socket(Proxy.NO_PROXY) {
                    override fun connect(address: SocketAddress, timeout: Int) {
                        val ip = (address as InetSocketAddress).address
                        attempts.add(ip)
                        if (ip == unreachable) throw SocketTimeoutException()
                        super.connect(address,timeout)
                    }
                } })
            repeat(2) {
                factory.createSocket("imap.gmail.com",server.localPort).use {
                    server.accept().close()
                }
            }
        }
        assertThat(attempts).containsExactly(unreachable,good,good)
    }
    @Test fun `a nonempty system answer repeating failed addresses still tries alternate DNS`() {
        ServerSocket(0,1,good).use { server ->
            val alternates=AtomicInteger()
            val resolver=object : MailAddressResolver {
                override fun lookup(host: String,fresh: Boolean) = listOf(refused)
                override fun alternate(host: String): List<InetAddress> {
                    alternates.incrementAndGet();return listOf(good)
                }
            }
            MailSocketFactory(Endpoint("imap.gmail.com",server.localPort),props,resolver)
                .createSocket("imap.gmail.com",server.localPort).use { socket ->
                    server.accept().use { peer -> peer.getOutputStream().write(7);assertThat(socket.getInputStream().read()).isEqualTo(7) }
                }
            assertThat(alternates.get()).isEqualTo(1)
        }
    }
    @Test fun `an empty system answer can use a later address from one alternate lookup`() {
        val unreachable = listOf("127.0.0.2","127.0.0.3").map(InetAddress::getByName)
        val attempts = mutableListOf<InetAddress>()
        var alternateLookups = 0
        val resolver = object : MailAddressResolver {
            override fun lookup(host: String, fresh: Boolean) = if (fresh) emptyList() else listOf(refused)
            override fun alternate(host: String): List<InetAddress> {
                alternateLookups++
                return unreachable + good
            }
        }
        val factory = MailSocketFactory(Endpoint("imap.gmail.com",993),props,resolver,socket={ object : Socket() {
            override fun connect(address: SocketAddress, timeout: Int) {
                val ip = (address as InetSocketAddress).address
                attempts.add(ip)
                if (ip != good) throw ConnectException()
            }
        } })
        factory.createSocket("imap.gmail.com",993).close()
        assertThat(attempts).containsExactlyElementsOf(listOf(refused) + unreachable + good)
        assertThat(alternateLookups).isEqualTo(1)
    }
    @Test fun `DNS lookup is bounded by the remaining connection deadline`() {
        val block=CountDownLatch(1)
        val factory=MailSocketFactory(Endpoint("imap.gmail.com",993),props.copy(connectionTimeoutMs=120),
            MailAddressResolver { _,_ -> block.await(5,TimeUnit.SECONDS);listOf(good) })
        val start=System.nanoTime()
        try {
            assertThatThrownBy {factory.createSocket("imap.gmail.com",993)}.isInstanceOf(IOException::class.java)
            assertThat(TimeUnit.NANOSECONDS.toMillis(System.nanoTime()-start)).isLessThan(1000)
        } finally {block.countDown()}
    }
    @Test fun `interrupting a DNS wait stops the connection without trying another lookup`() {
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val lookups = AtomicInteger()
        val delegate = Socket()
        val factory = MailSocketFactory(Endpoint("imap.gmail.com",993),props,
            MailAddressResolver { _,_ ->
                if (lookups.incrementAndGet() == 1) {
                    started.countDown()
                    release.await(5,TimeUnit.SECONDS)
                }
                emptyList()
            },socket={ delegate })
        val result = CompletableFuture<Pair<Throwable?,Boolean>>()
        val worker = Thread {
            val error = runCatching { factory.createSocket("imap.gmail.com",993).close() }.exceptionOrNull()
            result.complete(error to Thread.currentThread().isInterrupted)
        }.apply { isDaemon = true; start() }
        try {
            assertThat(started.await(2,TimeUnit.SECONDS)).isTrue()
            worker.interrupt()
            val (error,interrupted) = result.get(2,TimeUnit.SECONDS)
            assertThat(error).isExactlyInstanceOf(InterruptedIOException::class.java)
            assertThat(interrupted).isTrue()
            assertThat(lookups.get()).isEqualTo(1)
            assertThat(delegate.isClosed).isTrue()
        } finally {
            release.countDown()
            worker.join(2000)
            delegate.close()
        }
    }
    @Test fun `fresh DNS cannot redirect a public mail connection into a private network`() {
        val attempts=AtomicInteger()
        val factory=MailSocketFactory(Endpoint("imap.gmail.com",993),props.copy(allowPrivateMailHosts=false),
            MailAddressResolver { _,fresh -> listOf(if (fresh) good else InetAddress.getByName("192.0.2.1")) },
            socket={object : Socket() {
                override fun connect(address: SocketAddress, timeout: Int) { attempts.incrementAndGet();throw ConnectException() }
            }})
        assertThatThrownBy {factory.createSocket("imap.gmail.com",993)}.isInstanceOf(SocketException::class.java).hasMessageContaining("Unsafe")
        assertThat(attempts.get()).isEqualTo(1)
    }
    @Test fun `Angus TLS sends the original mail hostname as SNI after TCP fallback`() {
        ServerSocket(0,1,good).use { server ->
            val hello=CompletableFuture.supplyAsync {
                server.accept().use { peer ->
                    peer.soTimeout=2000
                    val input=peer.getInputStream();val header=input.readNBytes(5)
                    val length=((header[3].toInt() and 255) shl 8)+(header[4].toInt() and 255)
                    String(input.readNBytes(length),Charsets.ISO_8859_1)
                }
            }
            val factory=MailSocketFactory(Endpoint("imap.gmail.com",server.localPort),props,
                MailAddressResolver { _,fresh -> listOf(if (fresh) good else refused) })
            val settings=Properties().apply {
                put("mail.imap.socketFactory",factory);setProperty("mail.imap.socketFactory.fallback","false")
                setProperty("mail.imap.connectiontimeout","1500");setProperty("mail.imap.timeout","2000")
                setProperty("mail.imap.ssl.checkserveridentity","true")
            }
            assertThatThrownBy {SocketFetcher.getSocket("imap.gmail.com",server.localPort,settings,"mail.imap",true)}
                .isInstanceOf(IOException::class.java)
            assertThat(hello.get(3,TimeUnit.SECONDS)).contains("imap.gmail.com")
        }
    }
    @Test fun `real IMAP and SMTP work through fallback and SMTP delivers only once`() {
        val mail=GreenMail(arrayOf(ServerSetup(0,"127.0.0.1",ServerSetup.PROTOCOL_SMTP),ServerSetup(0,"127.0.0.1",ServerSetup.PROTOCOL_IMAP)))
        mail.start();mail.setUser("alice@example.test","alice","test-secret")
        try {
            val settings=Properties()
            listOf("imap" to mail.imap.port,"smtp" to mail.smtp.port).forEach { (kind,port) ->
                settings["mail.$kind.socketFactory"]=MailSocketFactory(Endpoint("$kind.gmail.com",port),props,
                    MailAddressResolver { _,fresh -> listOf(if (fresh) good else refused) })
                settings.setProperty("mail.$kind.socketFactory.fallback","false")
                settings.setProperty("mail.$kind.auth","true")
                settings.setProperty("mail.$kind.connectiontimeout","1500")
                settings.setProperty("mail.$kind.writetimeout","1500")
            }
            val session=Session.getInstance(settings)
            session.getTransport("smtp").use { transport ->
                transport.connect("smtp.gmail.com",mail.smtp.port,"alice","test-secret")
                val message=MimeMessage(session).apply {setFrom("alice@example.test");setRecipients(jakarta.mail.Message.RecipientType.TO,"alice@example.test");setSubject("once");setText("body");saveChanges()}
                transport.sendMessage(message,message.allRecipients)
            }
            assertThat(mail.waitForIncomingEmail(2000,1)).isTrue()
            assertThat(mail.receivedMessages).hasSize(1)
            session.getStore("imap").use { store ->
                store.connect("imap.gmail.com",mail.imap.port,"alice","test-secret")
                val inbox=store.getFolder("INBOX");inbox.open(Folder.READ_ONLY)
                assertThat(inbox.getMessage(1).subject).isEqualTo("once")
                inbox.close(false)
            }
        } finally { mail.stop() }
    }
    @Test fun `TLS certificate rejection is preserved and does not trigger reconnect`() {
        val mail=GreenMail(arrayOf(ServerSetup(0,"127.0.0.1",ServerSetup.PROTOCOL_IMAPS)))
        mail.start()
        try {
            val lookups=AtomicInteger()
            val factory=MailSocketFactory(Endpoint("imap.gmail.com",mail.imaps.port),props,
                MailAddressResolver { _,_ -> lookups.incrementAndGet();listOf(good) })
            val settings=Properties().apply {
                put("mail.imap.socketFactory",factory);setProperty("mail.imap.socketFactory.fallback","false")
                setProperty("mail.imap.connectiontimeout","1500");setProperty("mail.imap.timeout","1500")
                setProperty("mail.imap.ssl.checkserveridentity","true")
            }
            assertThatThrownBy {SocketFetcher.getSocket("imap.gmail.com",mail.imaps.port,settings,"mail.imap",true)}
                .isInstanceOf(javax.net.ssl.SSLHandshakeException::class.java)
            assertThat(lookups.get()).isEqualTo(1)
        } finally {mail.stop()}
    }
    @Test fun `SMTP authentication failure never retries a connection or submits DATA`() {
        val mail=GreenMail(arrayOf(ServerSetup(0,"127.0.0.1",ServerSetup.PROTOCOL_SMTP)))
        mail.start();mail.setUser("alice@example.test","alice","test-secret")
        try {
            val lookups=AtomicInteger()
            val settings=Properties().apply {
                put("mail.smtp.socketFactory",MailSocketFactory(Endpoint("smtp.gmail.com",mail.smtp.port),props,
                    MailAddressResolver { _,_ -> lookups.incrementAndGet();listOf(good) }))
                setProperty("mail.smtp.socketFactory.fallback","false");setProperty("mail.smtp.auth","true")
            }
            Session.getInstance(settings).getTransport("smtp").use { transport ->
                assertThatThrownBy {transport.connect("smtp.gmail.com",mail.smtp.port,"alice","wrong")}
                    .isInstanceOf(jakarta.mail.AuthenticationFailedException::class.java)
            }
            assertThat(lookups.get()).isEqualTo(1)
            assertThat(mail.receivedMessages).isEmpty()
        } finally {mail.stop()}
    }
}
