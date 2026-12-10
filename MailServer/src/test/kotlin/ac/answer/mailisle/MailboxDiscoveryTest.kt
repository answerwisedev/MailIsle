package ac.answer.mailisle

import org.assertj.core.api.Assertions.assertThat
import org.assertj.core.api.Assertions.assertThatThrownBy
import org.junit.jupiter.api.Test
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicInteger

class MailboxDiscoveryTest {
    @Test fun `public domains use presets without DNS`() {
        val discovery = MailboxDiscovery { error("DNS must not be called") }
        val qq = discovery.discover("person@QQ.COM")
        assertThat(qq.source).isEqualTo("DOMAIN")
        assertThat(qq.provider!!.imap!!.host).isEqualTo("imap.qq.com")
        assertThat(discovery.discover("person@163.com").provider!!.smtp!!.port).isEqualTo(465)
        assertThat(discovery.discover("person@126.com").provider!!.imap!!.host).isEqualTo("imap.126.com")
        assertThat(discovery.discover("person@hotmail.com").provider!!.smtp!!.security).isEqualTo(TransportSecurity.STARTTLS)
        assertThat(discovery.discover("person@purelymail.com").provider!!.id).isEqualTo("purelymail")
    }
    @Test fun `hosted domains resolve to vetted TLS endpoints and never use MX as a login host`() {
        val feishu = MailboxDiscovery { listOf("MX1.FEISHU.CN.", "mx2.feishu.cn", "mx3.feishu.cn") }
            .discover("person@example.org")
        assertThat(feishu.source).isEqualTo("MX")
        assertThat(feishu.provider!!.id).isEqualTo("feishu")
        assertThat(feishu.provider!!.imap).isEqualTo(Endpoint("imap.feishu.cn", 993))
        assertThat(feishu.provider!!.smtp).isEqualTo(Endpoint("smtp.feishu.cn", 465))

        val purelymail = MailboxDiscovery { listOf("MAILSERVER.PURELYMAIL.COM.") }
            .discover("person@example.org")
        assertThat(purelymail.source).isEqualTo("MX")
        assertThat(purelymail.provider!!.id).isEqualTo("purelymail")
        assertThat(purelymail.provider!!.imap).isEqualTo(Endpoint("imap.purelymail.com", 993))
        assertThat(purelymail.provider!!.smtp).isEqualTo(Endpoint("smtp.purelymail.com", 465))
    }
    @Test fun `custom domains recognise fixed presets with case and trailing dots`() {
        mapOf("tencent_exmail" to listOf("MXBIZ1.QQ.COM.", "mxbiz2.qq.com"),
            "gmail" to listOf("aspmx.l.google.com", "alt2.aspmx.l.google.com"),
            "outlook" to listOf("example-org.mail.protection.outlook.com")).forEach { (id, mx) ->
            val result = MailboxDiscovery { mx }.discover("person@example.org")
            assertThat(result.source).isEqualTo("MX")
            assertThat(result.provider!!.id).isEqualTo(id)
        }
        assertThat(MailboxDiscovery { listOf("smtp.google.com") }.discover("person@example.org").provider!!.id).isEqualTo("gmail")
    }
    @Test fun `unknown mixed spoofed and unavailable records fall back to manual configuration`() {
        listOf(emptyList(), listOf("."), listOf("imap.example.org"),
            listOf("mxbiz1.qq.com.attacker.org"), listOf("smtp.google.com", "mxbiz1.qq.com"),
            listOf("mx1.feishu.cn.attacker.org"), listOf("mailserver.purelymail.com.attacker.org"),
            listOf("mx1.feishu.cn", "mailserver.purelymail.com"),
            listOf("mxbiz1.qq.com", "relay.example.org")).forEach { hosts ->
            val result = MailboxDiscovery { hosts }.discover("person@example.org")
            assertThat(result.provider).isNull()
            assertThat(result.source).isEqualTo("MANUAL")
        }
        assertThat(MailboxDiscovery { throw IllegalStateException() }.discover("person@example.org").provider).isNull()
    }
    @Test fun `overlapping requests for one domain share its DNS lookup`() {
        val started = CountDownLatch(1)
        val joined = CountDownLatch(1)
        val release = CountDownLatch(1)
        val calls = AtomicInteger()
        val discovery = MailboxDiscovery { domain ->
            if (domain == "example.org" && calls.incrementAndGet() == 1) {
                started.countDown()
                check(release.await(5,TimeUnit.SECONDS))
            }
            listOf("smtp.google.com")
        }
        val first = CompletableFuture.supplyAsync { discovery.discover("first@example.org") }
        try {
            assertThat(started.await(2,TimeUnit.SECONDS)).isTrue()
            val second = CompletableFuture.supplyAsync {
                joined.countDown()
                discovery.discover("second@EXAMPLE.ORG")
            }
            assertThat(joined.await(2,TimeUnit.SECONDS)).isTrue()
            assertThatThrownBy { second.get(100,TimeUnit.MILLISECONDS) }.isInstanceOf(TimeoutException::class.java)
            assertThat(discovery.discover("person@example.net").source).isEqualTo("MX")

            release.countDown()
            assertThat(second.get(2,TimeUnit.SECONDS)).isEqualTo(first.get(2,TimeUnit.SECONDS))
            assertThat(calls.get()).isEqualTo(1)
        } finally {
            release.countDown()
        }
        assertThat(discovery.discover("later@example.org").provider?.id).isEqualTo("gmail")
        assertThat(calls.get()).isEqualTo(2)
    }
    @Test fun `invalid domains never reach DNS`() {
        val discovery = MailboxDiscovery { error("DNS must not be called") }
        listOf("person@localhost", "person@127.0.0.1", "person@bad_domain.org", "person@example.org/evil", "broken", "person@example.org\r\nInjected: true").forEach {
            assertThatThrownBy { discovery.discover(it) }.isInstanceOf(ApiException::class.java)
        }
    }
}
