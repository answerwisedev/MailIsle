package ac.answer.mailisle

import jakarta.mail.Message
import jakarta.mail.MessagingException
import jakarta.mail.Session
import jakarta.mail.internet.InternetAddress
import jakarta.mail.internet.MimeMessage
import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.Test
import java.util.Properties

class MailHeadersTest {
    @Test fun `literal headers remain readable when a provider envelope cannot be loaded`() {
        val source=object : MimeMessage(Session.getInstance(Properties())) {
            override fun getSubject(): String = throw MessagingException("Failed to load IMAP envelope")
            override fun getFrom(): Array<jakarta.mail.Address> = throw MessagingException("Failed to load IMAP envelope")
            override fun getRecipients(type: Message.RecipientType): Array<jakarta.mail.Address> = throw MessagingException("Failed to load IMAP envelope")
        }.apply {
            setHeader("Subject","=?UTF-8?B?5Lit5paH5Li76aKY?=")
            setHeader("From","Alice <alice@example.test>")
            setHeader("To","Bob <bob@example.test>")
            setHeader("Reply-To","replies@example.test")
            setHeader("Message-ID","<literal-headers@example.test>")
        }
        val parsed=mailHeaderMessage(source)
        assertThat(parsed.subject).isEqualTo("中文主题")
        assertThat((parsed.from[0] as InternetAddress).address).isEqualTo("alice@example.test")
        assertThat((parsed.getRecipients(Message.RecipientType.TO)[0] as InternetAddress).address).isEqualTo("bob@example.test")
        assertThat((parsed.replyTo[0] as InternetAddress).address).isEqualTo("replies@example.test")
        assertThat(parsed.messageID).isEqualTo("<literal-headers@example.test>")
    }
}
