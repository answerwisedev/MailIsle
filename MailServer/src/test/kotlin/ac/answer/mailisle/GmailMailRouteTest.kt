package ac.answer.mailisle

import jakarta.mail.Session
import org.assertj.core.api.Assertions.assertThat
import org.assertj.core.api.Assertions.assertThatThrownBy
import org.eclipse.angus.mail.util.SocketFetcher
import org.junit.jupiter.api.Test
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.util.Properties
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class GmailMailRouteTest {
    private val imap=Endpoint("imap.gmail.com",993)
    private val smtp=Endpoint("smtp.gmail.com",465)
    private fun account()=StoredAccount("owner",AccountView("account","Gmail","user@example.test","gmail",MailProtocol.IMAP_SMTP,
        imap,smtp,"user@example.test",MailAuthType.OAUTH2,emptyList(),true,0),"unused")

    private fun awaitQueued(thread: Thread) {
        val deadline=System.nanoTime()+TimeUnit.SECONDS.toNanos(2)
        while (thread.state != Thread.State.TIMED_WAITING && System.nanoTime() < deadline) Thread.sleep(1)
        assertThat(thread.state).isEqualTo(Thread.State.TIMED_WAITING)
    }

    @Test fun `foreground reads pass queued snapshots without opening concurrent proxy operations`() {
        val route=GmailMailRoute(MailProperties(gmailMailProxy="http://127.0.0.1:23128",connectionTimeoutMs=3000))
        val entered=CountDownLatch(1);val release=CountDownLatch(1)
        val foregroundEntered=CountDownLatch(1);val releaseForeground=CountDownLatch(1)
        val order=java.util.Collections.synchronizedList(mutableListOf<String>())
        val failures=java.util.concurrent.ConcurrentLinkedQueue<Throwable>()
        fun run(name: String, background: Boolean, work: () -> Unit)=Thread {
            try { route.operation(account(),background) { order.add(name);work() } }
            catch (e: Throwable) { failures.add(e) }
        }.apply { start() }
        val first=run("active",true) { entered.countDown();check(release.await(5,TimeUnit.SECONDS)) }
        check(entered.await(2,TimeUnit.SECONDS))
        val background=run("background",true) {}
        awaitQueued(background)
        val foreground=run("reader",false) { foregroundEntered.countDown();check(releaseForeground.await(5,TimeUnit.SECONDS)) }
        try {
            awaitQueued(foreground)
            release.countDown()
            check(foregroundEntered.await(2,TimeUnit.SECONDS))
            assertThat(order.toList()).containsExactly("active","reader")
            assertThat(route.tryBackgroundOperation { order.add("poll"); true }).isNull()
        } finally {
            release.countDown();releaseForeground.countDown()
            listOf(first,background,foreground).forEach { it.join(3000) }
        }
        assertThat(failures).isEmpty()
        assertThat(order.toList()).containsExactly("active","reader","background")
        assertThat(route.tryBackgroundOperation { route.operation(account(),background=true) { "reused" } }).isEqualTo("reused")
    }

    @Test fun `mail proxy is opt in and limited to the exact implicit TLS Gmail tuples`() {
        val empty=Properties()
        assertThat(GmailMailRoute(MailProperties()).configure(empty,imap,"imap")).isFalse()
        val route=GmailMailRoute(MailProperties(gmailMailProxy="http://127.0.0.1:23128"))
        assertThat(route.configure(empty,imap,"imap")).isTrue()
        assertThat(route.configure(empty,smtp,"smtp")).isTrue()
        assertThat(empty.getProperty("mail.imap.proxy.host")).isEqualTo("127.0.0.1")
        listOf(Endpoint("outlook.office365.com",993),Endpoint("smtp.qq.com",465),imap.copy(port=443),
            smtp.copy(port=993),smtp.copy(port=587,security=TransportSecurity.STARTTLS),imap.copy(security=TransportSecurity.NONE))
            .forEach { endpoint -> assertThat(route.configure(Properties(),endpoint,"imap")).isFalse() }
    }
    @Test fun `invalid proxy addresses fail without echoing private URI contents`() {
        listOf("https://proxy.example:443","http://user:private-value@proxy.example:80","http://proxy.example",
            "http://proxy.example:80/path","http://proxy.example:80?private-value","http://proxy.example:80#private-value")
            .forEach { value -> assertThatThrownBy { GmailMailRoute(MailProperties(gmailMailProxy=value)) }
                .isInstanceOf(IllegalArgumentException::class.java).hasMessageNotContaining(value).hasMessageNotContaining("private-value") }
    }
    @Test fun `a refused CONNECT carries no mailbox credentials and is not retried`() {
        ServerSocket(0,1,InetAddress.getByName("127.0.0.1")).use { proxy ->
            val request=CompletableFuture.supplyAsync {
                proxy.accept().use { socket ->
                    socket.soTimeout=2000
                    val reader=socket.getInputStream().bufferedReader()
                    val headers=generateSequence { reader.readLine() }.takeWhile { it.isNotEmpty() }.joinToString("\n")
                    socket.getOutputStream().write("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n".toByteArray())
                    headers
                }
            }
            val settings=Properties().apply {
                GmailMailRoute(MailProperties(gmailMailProxy="http://127.0.0.1:${proxy.localPort}")).configure(this,imap,"imap")
                setProperty("mail.imap.ssl.enable","true");setProperty("mail.imap.ssl.checkserveridentity","true")
                setProperty("mail.imap.auth.mechanisms","XOAUTH2");setProperty("mail.imap.connectiontimeout","1000")
            }
            Session.getInstance(settings).getStore("imap").use { store ->
                assertThatThrownBy { store.connect(imap.host,imap.port,"fixture@example.test","private-access-fixture") }
                    .isInstanceOf(jakarta.mail.MessagingException::class.java)
            }
            assertThat(request.get(3,TimeUnit.SECONDS)).contains("CONNECT imap.gmail.com:993")
                .doesNotContain("fixture@example.test","private-access-fixture","AUTH","Bearer")
        }
    }
    @Test fun `CONNECT tunnel keeps original domain SNI before any authentication`() {
        ServerSocket(0,1,InetAddress.getByName("127.0.0.1")).use { proxy ->
            val hello=CompletableFuture.supplyAsync {
                proxy.accept().use { socket ->
                    socket.soTimeout=2000
                    val input=socket.getInputStream()
                    var tail=0
                    while (tail != 0x0d0a0d0a) { val b=input.read();check(b>=0);tail=(tail shl 8) or b }
                    socket.getOutputStream().write("HTTP/1.1 200 Connection Established\r\n\r\n".toByteArray())
                    val header=input.readNBytes(5)
                    val length=((header[3].toInt() and 255) shl 8)+(header[4].toInt() and 255)
                    String(input.readNBytes(length),Charsets.ISO_8859_1)
                }
            }
            val settings=Properties().apply {
                GmailMailRoute(MailProperties(gmailMailProxy="http://127.0.0.1:${proxy.localPort}")).configure(this,imap,"imap")
                setProperty("mail.imap.connectiontimeout","1000");setProperty("mail.imap.timeout","1500")
                setProperty("mail.imap.ssl.checkserveridentity","true")
            }
            assertThatThrownBy { SocketFetcher.getSocket(imap.host,imap.port,settings,"mail.imap",true) }.isInstanceOf(IOException::class.java)
            assertThat(hello.get(3,TimeUnit.SECONDS)).contains("imap.gmail.com")
        }
    }
    @Test fun `proxy operations are reentrant bounded and release capacity after failure`() {
        val route=GmailMailRoute(MailProperties(gmailMailProxy="http://127.0.0.1:23128",connectionTimeoutMs=100))
        val entered=CountDownLatch(1);val release=CountDownLatch(1)
        val first=CompletableFuture.runAsync {route.operation(account()) {entered.countDown();check(release.await(3,TimeUnit.SECONDS))}}
        check(entered.await(2,TimeUnit.SECONDS))
        try {
            assertThatThrownBy {route.operation(account()) {error("must not start")}}.isInstanceOf(ApiException::class.java)
                .hasMessageContaining("尚未提交")
        } finally {release.countDown()}
        first.get(2,TimeUnit.SECONDS)
        assertThatThrownBy {route.operation(account()) {throw IOException("fixture")}}.isInstanceOf(IOException::class.java)
        assertThat(route.operation(account()) {route.operation(account()) {"released"}}).isEqualTo("released")
    }
    @Test fun `cancelling a waiting proxy operation never starts it or consumes capacity`() {
        val route=GmailMailRoute(MailProperties(gmailMailProxy="http://127.0.0.1:23128"))
        val entered=CountDownLatch(1);val release=CountDownLatch(1);val waiting=CountDownLatch(1)
        val first=CompletableFuture.runAsync {route.operation(account()) {entered.countDown();check(release.await(3,TimeUnit.SECONDS))}}
        check(entered.await(2,TimeUnit.SECONDS))
        val error=CompletableFuture<ApiException>()
        val thread=Thread {
            waiting.countDown()
            try {route.operation(account()) {error("cancelled operation must not start")}}
            catch (e: ApiException) {error.complete(e)}
        }
        thread.start();check(waiting.await(2,TimeUnit.SECONDS));thread.interrupt()
        try {assertThat(error.get(2,TimeUnit.SECONDS).status).isEqualTo(422)}
        finally {release.countDown();thread.join(1000)}
        first.get(2,TimeUnit.SECONDS)
        assertThat(route.operation(account()) {"available"}).isEqualTo("available")
    }
}
