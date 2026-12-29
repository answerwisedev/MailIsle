package ac.answer.mailisle

import com.fasterxml.jackson.module.kotlin.jacksonObjectMapper
import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.Test
import org.mockito.Mockito.*
import org.springframework.core.io.ClassPathResource
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.datasource.SingleConnectionDataSource
import org.springframework.jdbc.datasource.init.ResourceDatabasePopulator
import java.util.UUID

class MailBodyPrewarmerTest {
    private val mapper = jacksonObjectMapper()
    private val ids = MessageIds(mapper)

    private fun testDb(): JdbcTemplate {
        val ds = SingleConnectionDataSource("jdbc:h2:mem:prewarm_${UUID.randomUUID()};MODE=MySQL;DB_CLOSE_DELAY=-1", "sa", "", true)
        ResourceDatabasePopulator(ClassPathResource("schema.sql")).execute(ds)
        return JdbcTemplate(ds)
    }

    private fun testAccount(ownerId: String, accountId: String): StoredAccount {
        val view = AccountView(
            id = accountId,
            name = "Work",
            email = "me@example.com",
            providerId = "custom",
            protocol = MailProtocol.IMAP_SMTP,
            imap = Endpoint("imap.example.com", 993, TransportSecurity.TLS),
            smtp = Endpoint("smtp.example.com", 465, TransportSecurity.TLS),
            username = "me@example.com",
            authType = MailAuthType.PASSWORD,
            identities = listOf(Identity("Me", "me@example.com")),
            updatedAt = 1_000L,
        )
        return StoredAccount(ownerId, view, "enc-secret")
    }

    private fun summary(account: StoredAccount, uid: Long, receivedAt: Long, folder: String = "INBOX", inTrash: Boolean = false): MessageSummary {
        val id = ids.encode(MessageLocator(account.view.id, folder, 1L, uid))
        val role = when {
            inTrash -> "trash"
            folder.equals("INBOX", true) -> "inbox"
            else -> "archive"
        }
        return MessageSummary(
            id = id,
            accountId = account.view.id,
            accountName = account.view.name,
            accountEmail = account.view.email,
            folder = folder,
            subject = "Subject #$uid",
            from = MailAddress("Alice", "alice@example.com"),
            receivedAt = receivedAt,
            unread = true,
            to = listOf(MailAddress("Me", "me@example.com")),
            messageId = "<msg-$uid@example.com>",
            inTrash = inTrash,
            folderRoles = mapOf(folder to role),
        )
    }

    @Test
    fun `prewarms newest uncached INBOX bodies without marking seen and makes first open an instant cache hit`() {
        val jdbc = testDb()
        val ownerId = "owner-1"
        val account = testAccount(ownerId, "acc-1")
        jdbc.update("INSERT INTO app_owner(id,username,password_hash,created_at) VALUES(?,?,?,?)", ownerId, "u1", "h", 1L)
        jdbc.update(
            """INSERT INTO mail_account(id,owner_id,name,email,provider_id,protocol,imap_host,imap_port,imap_security,
                smtp_host,smtp_port,smtp_security,username,auth_type,secret_cipher,identities_json,created_at,updated_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
            account.view.id, ownerId, account.view.name, account.view.email, account.view.providerId, "IMAP_SMTP",
            "imap.example.com", 993, "TLS", "smtp.example.com", 465, "TLS", "me@example.com", "PASSWORD", "enc", "[]", 1_000L, 1_000L,
        )

        val cache = MailCache(jdbc, mapper)
        val oldest = summary(account, 101L, 1_000L)
        val middle = summary(account, 102L, 2_000L)
        val newest = summary(account, 103L, 3_000L)
        val trashed = summary(account, 104L, 4_000L, folder = "Trash", inTrash = true)
        cache.upsertSummaries(account, listOf(oldest, middle, newest, trashed))

        val accounts = mock(AccountRepository::class.java)
        `when`(accounts.get(ownerId, account.view.id)).thenReturn(account)

        val gateway = mock(MailGateway::class.java)
        `when`(gateway.protocol).thenReturn(MailProtocol.IMAP_SMTP)
        for (item in listOf(oldest, middle, newest)) {
            val loc = ids.decode(item.id)
            `when`(gateway.detail(account, loc)).thenReturn(
                MessageDetail(
                    summary = item,
                    to = item.to,
                    cc = emptyList(),
                    bodyText = "Body of ${item.subject}",
                    bodyHtml = "<p>Body of ${item.subject}</p>",
                    attachments = emptyList(),
                    messageId = item.messageId,
                    contentVersion = MAIL_CONTENT_VERSION,
                )
            )
        }
        val gateways = GatewayRegistry(listOf(gateway))
        val props = MailProperties(bodyPrewarmCount = 2)
        val route = GmailMailRoute(props)
        val prewarmer = MailBodyPrewarmer(accounts, gateways, ids, cache, route, props)
        val mailService = MailService(accounts, gateways, ids, cache)

        try {
            val warmed = prewarmer.prewarmAccount(ownerId, account.view.id)
            assertThat(warmed).isEqualTo(2)

            // Only the 2 newest INBOX messages were fetched; oldest & trash were skipped.
            verify(gateway, times(1)).detail(account, ids.decode(newest.id))
            verify(gateway, times(1)).detail(account, ids.decode(middle.id))
            verify(gateway, never()).detail(account, ids.decode(oldest.id))
            verify(gateway, never()).detail(account, ids.decode(trashed.id))
            verify(gateway, never()).setSeen(account, ids.decode(newest.id), true)
            verify(gateway, never()).setSeen(account, ids.decode(middle.id), true)

            // Very first user open via cachedDetail hits MySQL/H2 directly with ZERO extra IMAP calls!
            val firstOpen = mailService.cachedDetail(ownerId, newest.id)
            assertThat(firstOpen.bodyText).isEqualTo("Body of Subject #103")
            assertThat(firstOpen.summary.unread).isTrue()
            verify(gateway, times(1)).detail(account, ids.decode(newest.id))

            // Second prewarm pass now skips already-cached messages and warms the remaining oldest INBOX message.
            val secondWarmed = prewarmer.prewarmAccount(ownerId, account.view.id)
            assertThat(secondWarmed).isEqualTo(1)
            verify(gateway, times(1)).detail(account, ids.decode(oldest.id))
        } finally {
            prewarmer.shutdown()
        }
    }

    @Test
    fun `disabled prewarmer does no gateway calls and single-message failure enters cooldown`() {
        val jdbc = testDb()
        val ownerId = "owner-2"
        val account = testAccount(ownerId, "acc-2")
        jdbc.update("INSERT INTO app_owner(id,username,password_hash,created_at) VALUES(?,?,?,?)", ownerId, "u2", "h", 1L)
        jdbc.update(
            """INSERT INTO mail_account(id,owner_id,name,email,provider_id,protocol,imap_host,imap_port,imap_security,
                smtp_host,smtp_port,smtp_security,username,auth_type,secret_cipher,identities_json,created_at,updated_at)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
            account.view.id, ownerId, account.view.name, account.view.email, account.view.providerId, "IMAP_SMTP",
            "imap.example.com", 993, "TLS", "smtp.example.com", 465, "TLS", "me@example.com", "PASSWORD", "enc", "[]", 1_000L, 1_000L,
        )

        val cache = MailCache(jdbc, mapper)
        val bad = summary(account, 201L, 3_000L)
        val good = summary(account, 202L, 2_000L)
        cache.upsertSummaries(account, listOf(bad, good))

        val accounts = mock(AccountRepository::class.java)
        `when`(accounts.get(ownerId, account.view.id)).thenReturn(account)
        val gateway = mock(MailGateway::class.java)
        `when`(gateway.protocol).thenReturn(MailProtocol.IMAP_SMTP)
        `when`(gateway.detail(account, ids.decode(bad.id))).thenThrow(ApiException(413, "too large"))
        `when`(gateway.detail(account, ids.decode(good.id))).thenReturn(
            MessageDetail(good, good.to, emptyList(), "Good body", null, emptyList(), good.messageId, contentVersion = MAIL_CONTENT_VERSION)
        )
        val gateways = GatewayRegistry(listOf(gateway))

        val disabled = MailBodyPrewarmer(accounts, gateways, ids, cache, GmailMailRoute(MailProperties(bodyPrewarmCount = 0)), MailProperties(bodyPrewarmCount = 0))
        try {
            assertThat(disabled.prewarmAccount(ownerId, account.view.id)).isZero()
            verify(gateway, never()).detail(account, ids.decode(bad.id))
            verify(gateway, never()).detail(account, ids.decode(good.id))
        } finally {
            disabled.shutdown()
        }

        val enabled = MailBodyPrewarmer(accounts, gateways, ids, cache, GmailMailRoute(MailProperties(bodyPrewarmCount = 10)), MailProperties(bodyPrewarmCount = 10))
        try {
            // 413 on bad does not stop good from being warmed.
            assertThat(enabled.prewarmAccount(ownerId, account.view.id)).isEqualTo(1)
            verify(gateway, times(1)).detail(account, ids.decode(bad.id))
            verify(gateway, times(1)).detail(account, ids.decode(good.id))

            // Second pass respects cooldown on bad and does not retry it immediately.
            assertThat(enabled.prewarmAccount(ownerId, account.view.id)).isZero()
            verify(gateway, times(1)).detail(account, ids.decode(bad.id))
        } finally {
            enabled.shutdown()
        }
    }
}
