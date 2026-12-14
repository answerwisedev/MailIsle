package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.test.context.DynamicPropertyRegistry
import org.springframework.test.context.DynamicPropertySource
import java.nio.file.Path
import java.util.UUID

@SpringBootTest(properties = [
    "spring.datasource.url=jdbc:h2:mem:hub-features;MODE=MySQL;DB_CLOSE_DELAY=-1",
    "mailisle.push.enabled=false",
])
class HubFeaturesTest {
    @Autowired private lateinit var hub: HubFeatureService
    @Autowired private lateinit var jdbc: JdbcTemplate
    @Autowired private lateinit var mapper: ObjectMapper

    private fun seedMessage(
        ownerId: String,
        accountId: String,
        id: String,
        fromName: String,
        fromEmail: String,
        subject: String,
        receivedAt: Long,
        unread: Boolean = true,
        inTrash: Boolean = false,
        outgoing: Boolean = false,
        attachmentNames: List<String>? = null,
        detail: MessageDetail? = null,
    ) {
        val summary = MessageSummary(
            id = id,
            accountId = accountId,
            accountName = "Work",
            accountEmail = "me@example.test",
            folder = if (inTrash) "Trash" else "INBOX",
            subject = subject,
            from = MailAddress(fromName, fromEmail),
            receivedAt = receivedAt,
            unread = unread,
            outgoing = outgoing,
            inTrash = inTrash,
            attachmentNames = attachmentNames,
        )
        jdbc.update(
            """INSERT INTO mail_cache (id, owner_id, account_id, conversation_id, received_at, summary_json, detail_json, outgoing, participants_json, blind_copy)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, '[]', FALSE)""",
            id,
            ownerId,
            accountId,
            "conv-$id",
            receivedAt,
            mapper.writeValueAsString(summary),
            detail?.let { mapper.writeValueAsString(it) },
            outgoing,
        )
    }

    @Test
    fun `attachments hub aggregates cached details and summary attachment names with type filters and search`() {
        val owner = UUID.randomUUID().toString()
        val acct = UUID.randomUUID().toString()
        val now = System.currentTimeMillis()

        val summary1 = MessageSummary(
            id = "m-1", accountId = acct, accountName = "Work", accountEmail = "me@example.test",
            folder = "INBOX", subject = "Q4 Report", from = MailAddress("Alice", "alice@company.test"),
            receivedAt = now, unread = false,
        )
        val detail1 = MessageDetail(
            summary = summary1,
            to = listOf(MailAddress("Me", "me@example.test")),
            cc = emptyList(),
            bodyText = "Attached.",
            bodyHtml = null,
            attachments = listOf(
                AttachmentView("1", "Q4-Summary.pdf", "application/pdf", 204800, inline = false),
                AttachmentView("2", "logo.png", "image/png", 4096, contentId = "cid-logo", inline = true),
                AttachmentView("3", "chart.png", "image/png", 51200, inline = false),
            ),
        )
        seedMessage(owner, acct, "m-1", "Alice", "alice@company.test", "Q4 Report", now, unread = false, detail = detail1)
        seedMessage(owner, acct, "m-2", "Bob", "bob@company.test", "Archive bundle", now - 1000, attachmentNames = listOf("release.zip", "notes.docx"))
        seedMessage(owner, acct, "m-trash", "Trasher", "t@company.test", "Deleted", now - 2000, inTrash = true, attachmentNames = listOf("deleted.pdf"))

        val all = hub.listAttachments(owner)
        assertThat(all.total).isEqualTo(4) // inline logo.png and trashed deleted.pdf excluded
        assertThat(all.counts).containsEntry("pdf", 1).containsEntry("image", 1).containsEntry("archive", 1).containsEntry("document", 1)
        assertThat(all.items.map { it.name }).containsExactly("Q4-Summary.pdf", "chart.png", "release.zip", "notes.docx")

        val onlyPdf = hub.listAttachments(owner, type = "pdf")
        assertThat(onlyPdf.items).hasSize(1)
        assertThat(onlyPdf.items.single().needsDetail).isFalse()
        assertThat(onlyPdf.items.single().part).isEqualTo("1")

        val searchZip = hub.listAttachments(owner, query = "release")
        assertThat(searchZip.items).hasSize(1)
        assertThat(searchZip.items.single().needsDetail).isTrue()
        assertThat(searchZip.items.single().category).isEqualTo("archive")
    }

    @Test
    fun `subscriptions hub groups newsletters and automated senders with unread counts and unsubscribe metadata`() {
        val owner = UUID.randomUUID().toString()
        val acct = UUID.randomUUID().toString()
        val now = System.currentTimeMillis()

        val summaryNews = MessageSummary(
            id = "n-1", accountId = acct, accountName = "Work", accountEmail = "me@example.test",
            folder = "INBOX", subject = "Weekly Digest #42", from = MailAddress("Tech Weekly", "newsletter@techweekly.example"),
            receivedAt = now, unread = true,
        )
        val detailNews = MessageDetail(
            summary = summaryNews,
            to = emptyList(),
            cc = emptyList(),
            bodyText = "Top stories",
            bodyHtml = null,
            attachments = emptyList(),
            unsubscribe = UnsubscribeInfo(url = "https://techweekly.example/unsub", mailto = null, oneClick = true),
        )
        seedMessage(owner, acct, "n-1", "Tech Weekly", "newsletter@techweekly.example", "Weekly Digest #42", now, unread = true, detail = detailNews)
        seedMessage(owner, acct, "n-2", "Tech Weekly", "newsletter@techweekly.example", "Weekly Digest #41", now - 86_400_000, unread = false)
        seedMessage(owner, acct, "n-3", "Cloud Alerts", "noreply@cloud.example", "Monthly summary", now - 3_600_000, unread = true)
        // Human personal email should NOT appear in subscriptions hub
        seedMessage(owner, acct, "h-1", "Claire Lin", "claire@harborstudio.dev", "Lunch tomorrow?", now - 1_000, unread = true)

        val page = hub.listSubscriptions(owner)
        assertThat(page.totalSenders).isEqualTo(2)
        assertThat(page.totalMessages).isEqualTo(3)
        assertThat(page.items.first().senderEmail).isEqualTo("newsletter@techweekly.example")
        assertThat(page.items.first().messageCount).isEqualTo(2)
        assertThat(page.items.first().unreadCount).isEqualTo(1)
        assertThat(page.items.first().canUnsubscribe).isTrue()
        assertThat(page.items.first().oneClickUnsubscribe).isTrue()
        assertThat(page.items.map { it.senderEmail }).doesNotContain("claire@harborstudio.dev")
    }

    companion object {
        @JvmStatic @TempDir lateinit var temp: Path

        @JvmStatic @DynamicPropertySource
        fun properties(registry: DynamicPropertyRegistry) {
            registry.add("mailisle.data-directory") { temp.toString() }
        }
    }
}
