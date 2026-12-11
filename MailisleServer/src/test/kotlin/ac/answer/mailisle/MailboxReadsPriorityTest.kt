package ac.answer.mailisle

import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.Test
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class MailboxReadsPriorityTest {
    @Test fun `interactive work does not wait behind the background mailbox chain`() {
        val readers=MailboxReads()
        val entered=CountDownLatch(1);val release=CountDownLatch(1)
        fun account(id: String)=AccountView(id,id,"$id@example.test","gmail",MailProtocol.IMAP_SMTP,
            Endpoint("imap.gmail.com",993),Endpoint("smtp.gmail.com",465),id,MailAuthType.OAUTH2,emptyList(),true,0)
        val accounts=listOf(account("first"),account("second"))
        val sync=CompletableFuture.supplyAsync {
            readers.read(accounts) { entered.countDown();check(release.await(5,TimeUnit.SECONDS));it.id }
        }
        try {
            check(entered.await(2,TimeUnit.SECONDS))
            val interactive=CompletableFuture.supplyAsync { readers.interactive(accounts) { it.id } }
            assertThat(interactive.get(2,TimeUnit.SECONDS)).containsExactly("first","second")
            assertThat(sync.isDone).isFalse()
        } finally { release.countDown();sync.get(3,TimeUnit.SECONDS);readers.close() }
    }
}
