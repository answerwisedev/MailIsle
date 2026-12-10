package ac.answer.mailisle

import com.fasterxml.jackson.module.kotlin.jacksonObjectMapper
import com.icegreen.greenmail.util.GreenMail
import com.icegreen.greenmail.util.ServerSetup
import org.eclipse.angus.mail.imap.IMAPStore
import org.eclipse.angus.mail.imap.IMAPFolder
import jakarta.activation.DataHandler
import jakarta.mail.Folder
import jakarta.mail.Flags
import jakarta.mail.Session
import jakarta.mail.internet.InternetAddress
import jakarta.mail.internet.MimeBodyPart
import jakarta.mail.internet.MimeMessage
import jakarta.mail.internet.MimeMultipart
import jakarta.mail.util.ByteArrayDataSource
import org.assertj.core.api.Assertions.assertThat
import org.assertj.core.api.Assertions.assertThatThrownBy
import org.junit.jupiter.api.AfterEach
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test
import org.mockito.Mockito.clearInvocations
import org.mockito.Mockito.never
import org.mockito.Mockito.mock
import org.mockito.Mockito.spy
import org.mockito.Mockito.verify
import org.mockito.Mockito.`when`
import org.springframework.core.io.ClassPathResource
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.datasource.DriverManagerDataSource
import org.springframework.jdbc.datasource.init.ResourceDatabasePopulator
import java.nio.file.Files
import java.util.Properties
import java.util.UUID
import java.util.concurrent.TimeUnit

class MailTransportTest {
    private lateinit var server: GreenMail
    private lateinit var gateway: ImapSmtpGateway
    private lateinit var account: StoredAccount
    private lateinit var cache: MailCache
    private val changes = ChangeFeed()
    private lateinit var fixtureProperties: MailProperties
    private lateinit var fixtureVault: SecretVault
    private val ids=spy(MessageIds(jacksonObjectMapper()))
    @BeforeEach fun setup() {
        server=GreenMail(arrayOf(ServerSetup(0,"127.0.0.1",ServerSetup.PROTOCOL_SMTP),ServerSetup(0,"127.0.0.1",ServerSetup.PROTOCOL_IMAP)))
        server.start()
        server.setUser("alice@example.test","alice","test-secret")
        val ds=DriverManagerDataSource("jdbc:h2:mem:${UUID.randomUUID()};MODE=MySQL;DB_CLOSE_DELAY=-1","sa","")
        ResourceDatabasePopulator(ClassPathResource("schema.sql")).execute(ds)
        val props=MailProperties(dataDirectory=Files.createTempDirectory("mailisle-mail-test-").toString(),allowedMailHosts=listOf("127.0.0.1"),allowPrivateMailHosts=true,allowInsecureMail=true)
        val vault=SecretVault(props,JdbcTemplate(ds))
        fixtureProperties=props;fixtureVault=vault
        cache=spy(MailCache(JdbcTemplate(ds),jacksonObjectMapper(),changes))
        account=StoredAccount("owner",AccountView("account","个人邮箱","alice@example.test","custom",MailProtocol.IMAP_SMTP,
            Endpoint("127.0.0.1",server.imap.port,TransportSecurity.NONE),Endpoint("127.0.0.1",server.smtp.port,TransportSecurity.NONE),
            "alice",MailAuthType.PASSWORD,listOf(Identity("alice@example.test","Alice")),true,0),vault.encrypt("test-secret"))
        gateway=ImapSmtpGateway(vault,EndpointPolicy(props),props,ids,cache=cache)
        val mail=MimeMessage(Session.getInstance(Properties())).apply {
            setFrom(InternetAddress("sender@example.test"));setRecipients(jakarta.mail.Message.RecipientType.TO,"alice@example.test")
            setSubject("中文主题与附件","UTF-8")
            val body=MimeBodyPart().apply {setContent("<p>你好，MailIsle</p><script>alert(1)</script><img src='https://tracker.invalid/open'>","text/html; charset=UTF-8")}
            val attachment=MimeBodyPart().apply {setText("附件正文","UTF-8");fileName="说明.txt";disposition="attachment"}
            setContent(MimeMultipart().apply {addBodyPart(body);addBodyPart(attachment)})
            saveChanges()
        }
        server.managers.userManager.getUser("alice").deliver(mail)
    }
    @AfterEach fun stop() { gateway.closeIdleConnections();server.stop() }

    @Test fun `a cleanup disconnect does not discard successfully fetched inbox headers`() {
        IncorrectBodySizeProxy(server.imap.port,dropCloseCount=1).use { proxy ->
            val proxied=StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),account.encryptedSecret)
            val published=mutableListOf<MessageSummary>()
            val snapshot=gateway.snapshot(proxied,100) { published.addAll(it) }
            assertThat(proxy.droppedCloses.get()).isEqualTo(1)
            assertThat(snapshot.messages.map { it.subject }).contains("中文主题与附件")
            assertThat(published.map { it.id }).containsAll(snapshot.messages.map { it.id })
            assertThat(gateway.messages(proxied,"INBOX",10)).hasSize(1)
            assertThat(proxy.connections.get()).isEqualTo(2)
        }
    }

    @Test fun `a disconnected body read reconnects without changing seen`() {
        IncorrectBodySizeProxy(server.imap.port,dropBodyCount=1).use { proxy ->
            val proxied = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            val summary = gateway.messages(proxied,"INBOX",1).single()
            val detail = gateway.detail(proxied,ids.decode(summary.id))
            assertThat(proxy.droppedBodies.get()).isEqualTo(1)
            assertThat(proxy.connections.get()).isEqualTo(2)
            assertThat(detail.bodyText).contains("你好")
            assertThat(gateway.messages(proxied,"INBOX",1).single().unread).isTrue()
        }
    }

    @Test fun `limited proxy pool reads body and confirms seen without another login`() {
        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val first=StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),account.encryptedSecret)
            val second=StoredAccount(account.ownerId,first.view.copy(id="other-account"),account.encryptedSecret)
            // Exercise the limited-route pool against the isolated local IMAP server, never Gmail.
            val route=spy(GmailMailRoute(fixtureProperties))
            org.mockito.Mockito.doReturn(true).`when`(route).proxies(first)
            org.mockito.Mockito.doReturn(true).`when`(route).proxies(second)
            val limited=ImapSmtpGateway(fixtureVault,EndpointPolicy(fixtureProperties),fixtureProperties,ids,cache=cache,gmailRoute=route)
            try {
                val summary=limited.messages(first,"INBOX",10).single()
                limited.detail(first,ids.decode(summary.id))
                limited.markRead(first,listOf(ids.decode(summary.id))) { assertThat(it.marked).hasSize(1) }
                assertThat(proxy.connections.get()).isEqualTo(1)
                limited.messages(second,"INBOX",10)
                assertThat(proxy.connections.get()).isEqualTo(2)
                limited.messages(first,"INBOX",10)
                assertThat(proxy.connections.get()).isEqualTo(3)
            } finally { limited.closeIdleConnections() }
        }
    }

    @Test fun `cache index upgrade preserves existing rows and supports ordered reads`() {
        val source = DriverManagerDataSource("jdbc:h2:mem:old_cache_${UUID.randomUUID()};MODE=MySQL;DB_CLOSE_DELAY=-1","sa","")
        ResourceDatabasePopulator(ClassPathResource("schema.sql")).execute(source)
        val jdbc = JdbcTemplate(source)
        jdbc.update("""INSERT INTO mail_cache(id,owner_id,account_id,conversation_id,received_at,summary_json,outgoing,participants_json)
            VALUES('old-mail','owner','account','contact',1,'{}',FALSE,'[]')""")

        repeat(2) { MailCache(jdbc,jacksonObjectMapper()) }

        assertThat(jdbc.queryForObject("SELECT id FROM mail_cache",String::class.java)).isEqualTo("old-mail")
        val ownerPlan = jdbc.queryForObject("""EXPLAIN SELECT summary_json FROM mail_cache WHERE owner_id='owner'
            ORDER BY owner_id,received_at DESC,id LIMIT 5000""",String::class.java)
        val accountPlan = jdbc.queryForObject("""EXPLAIN SELECT summary_json FROM mail_cache WHERE owner_id='owner' AND account_id='account'
            ORDER BY owner_id,account_id,received_at DESC LIMIT 5000""",String::class.java)
        assertThat(ownerPlan).contains("MAIL_CACHE_OWNER_RECENT","index sorted")
        assertThat(accountPlan).contains("MAIL_CACHE_ACCOUNT_RECENT","index sorted")
        val contactPlan = jdbc.queryForObject("""EXPLAIN SELECT cache_id,received_at FROM mail_contact
            WHERE owner_id='owner' AND contact_id='contact' ORDER BY owner_id,contact_id,received_at DESC,cache_id LIMIT 120""",String::class.java)
        assertThat(contactPlan).contains("MAIL_CONTACT_RECENT","index sorted")
    }

    @Test fun `mailbox header reuse follows the current database rows`() {
        val row = cache.upsert(account,gateway.messages(account,"INBOX",10).single())
        fun headers() = cache.headers(account.ownerId,account.view.id)
        val fromConversationList = cache.list(account.ownerId,includeParticipantMetadata=false).single().summary
        val original = headers().getValue(row.summary.id)
        assertThat(original).isSameAs(fromConversationList)
        assertThat(headers().getValue(row.summary.id)).isSameAs(original)
        assertThat(cache.list(account.ownerId,includeParticipantMetadata=false).single().summary).isSameAs(original)
        assertThat(cache.get(account.ownerId,row.id).summary).isSameAs(original)
        assertThat(cache.headers("different-owner",account.view.id)).isEmpty()

        cache.flags(account.ownerId,row.id,unread=false)
        val listed = cache.list(account.ownerId,includeParticipantMetadata=false).single().summary
        assertThat(listed).isNotSameAs(original)
        assertThat(listed.unread).isFalse()
        val changed = headers().getValue(row.summary.id)
        assertThat(changed).isSameAs(listed)
        assertThat(changed.unread).isFalse()
        assertThat(headers().getValue(row.summary.id)).isSameAs(changed)

        cache.removeMissing(account.ownerId,row)
        assertThat(headers()).isEmpty()
    }

    @Test fun `real IMAP reads MIME and explicit flags and downloads attachments`() {
        gateway.check(account)
        val list=gateway.messages(account,"INBOX",30)
        assertThat(list).hasSize(1)
        assertThat(list[0].subject).isEqualTo("中文主题与附件")
        val locator=ids.decode(list[0].id)
        val detail=IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val proxied=StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            gateway.detail(proxied,locator).also {
                assertThat(proxy.combinedHeaderAndStructureFetches.get()).isEqualTo(1)
                assertThat(proxy.fetchCommands.get()).isEqualTo(3)
                assertThat(proxy.listCommands.get()).isEqualTo(1)
            }
        }
        assertThat(detail.bodyText).contains("你好")
        assertThat(detail.bodyHtml).doesNotContain("<script")
        assertThat(detail.bodyHtml).contains("https://tracker.invalid/open") // Metadata only; client blocks remote image loading.
        assertThat(detail.contentVersion).isEqualTo(MAIL_CONTENT_VERSION)
        assertThat(detail.attachments).hasSize(1)
        assertThat(detail.attachments.single().contentId).isNull()
        val download=gateway.attachment(account,locator,detail.attachments[0].part)
        assertThat(String(download.bytes,Charsets.UTF_8)).contains("附件正文")
        assertThat(gateway.messages(account,"INBOX",30)[0].unread).isTrue()
        gateway.setSeen(account,locator,true)
        assertThat(gateway.messages(account,"INBOX",30)[0].unread).isFalse()
    }
    @Test fun `a larger attachment is downloaded intact in two bounded reads`() {
        val bytes = ByteArray(192 * 1024) { it.toByte() }
        val message = MimeMessage(Session.getInstance(Properties())).apply {
            setFrom(InternetAddress("sender@example.test"))
            setSubject("Attachment block fixture")
            setContent(MimeMultipart().apply {
                addBodyPart(MimeBodyPart().apply { setText("Body fixture") })
                addBodyPart(MimeBodyPart().apply {
                    dataHandler = DataHandler(ByteArrayDataSource(bytes,"application/octet-stream"))
                    fileName = "payload.bin"
                })
            })
            saveChanges()
        }
        connectedStore().use { store ->
            val archive = store.getFolder("Archive")
            archive.create(Folder.HOLDS_MESSAGES)
            archive.appendMessages(arrayOf(message))
        }
        val locator = ids.decode(gateway.messages(account,"Archive",1).single().id)

        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val proxied = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            val download = gateway.attachment(proxied,locator,"1")
            assertThat(download.name).isEqualTo("payload.bin")
            assertThat(download.bytes).isEqualTo(bytes)
            assertThat(proxy.partialBodyFetches.get()).isEqualTo(2)
            assertThat(proxy.listCommands.get()).isZero()
        }
        assertThat(gateway.messages(account,"Archive",1).single().unread).isTrue()
        connectedStore().use { store -> store.getFolder("Archive").delete(false) }
        assertThatThrownBy { gateway.attachment(account,locator,"1") }
            .isInstanceOf(RemoteMessageMissing::class.java)
    }
    @Test fun `related MIME keeps inline image content ids and original table styles`() {
        val message = MimeMessage(Session.getInstance(Properties())).apply {
            setFrom(InternetAddress("sender@example.test")); setRecipients(jakarta.mail.Message.RecipientType.TO,"alice@example.test")
            setSubject("inline-image-regression")
            val body = MimeBodyPart().apply { setContent("<table style='background-color:#eef2ff'><tr><td>正文<img src='cid:logo@test'></td></tr></table>","text/html; charset=UTF-8") }
            val image = MimeBodyPart().apply {
                setContent(byteArrayOf(1,2,3),"image/png"); setHeader("Content-ID","<logo@test>"); disposition="inline"
            }
            setContent(MimeMultipart("related").apply { addBodyPart(body); addBodyPart(image) }); saveChanges()
        }
        server.managers.userManager.getUser("alice").deliver(message)
        val locator = ids.decode(gateway.messages(account,"INBOX",1).single().id)
        val detail = IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val proxied=StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            gateway.detail(proxied,locator).also {
                assertThat(proxy.fetchCommands.get()).isEqualTo(3)
            }
        }
        assertThat(detail.bodyHtml).contains("background-color:#eef2ff","cid:logo@test")
        assertThat(detail.attachments.single().contentId).isEqualTo("logo@test")
        assertThat(detail.attachments.single().inline).isTrue()
        assertThat(gateway.attachment(account,ids.decode(detail.summary.id),detail.attachments.single().part).bytes).isEqualTo(byteArrayOf(1,2,3))
    }
    @Test fun `real SMTP submits the selected sender and recipient`() {
        val result=gateway.send(account,SendInput(UUID.randomUUID().toString(),"account","alice@example.test",listOf("alice@example.test"),subject="SMTP 测试",bodyText="实际 SMTP 协议测试"))
        assertThat(server.waitForIncomingEmail(3000,2)).isTrue()
        assertThat(server.receivedMessages.map { it.subject }).contains("SMTP 测试")
        assertThat(result.messageId).isNotBlank()
    }
    @Test fun `changed UIDVALIDITY cannot address another message`() {
        val locator=ids.decode(gateway.messages(account,"INBOX",1)[0].id)
        assertThatThrownBy {gateway.detail(account,locator.copy(uidValidity=locator.uidValidity+1))}.isInstanceOf(ApiException::class.java)
            .hasMessageContaining("标识已变化")
    }
    @Test fun `cached headers refresh flags and are invalidated by UIDVALIDITY`() {
        val first=gateway.messages(account,"INBOX",10).single()
        cache.upsert(account,first)
        val locator=ids.decode(first.id)
        gateway.setSeen(account,locator,true)
        clearInvocations(ids)
        assertThat(gateway.messages(account,"INBOX",10).single().unread).isFalse()
        verify(ids).encode(locator)
        cache.upsert(account,first.copy(id=ids.encode(locator.copy(uidValidity=locator.uidValidity+1)),subject="stale cache from a different UIDVALIDITY"))
        clearInvocations(ids)
        val refreshed=gateway.messages(account,"INBOX",10).single()
        verify(ids).encode(locator)
        assertThat(refreshed.subject).isEqualTo(first.subject)
        assertThat(refreshed.unread).isFalse()
    }

    @Test fun `uncached inbox metadata and flags are fetched in one IMAP command`() {
        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val proxied = StoredAccount(account.ownerId, account.view.copy(imap = account.view.imap.copy(port = proxy.port)),
                account.encryptedSecret)
            val first = gateway.messages(proxied, "INBOX", 10).single()
            assertThat(first.subject).isEqualTo("中文主题与附件")
            assertThat(first.unread).isTrue()
            assertThat(proxy.fetchCommands.get()).isEqualTo(1)

            cache.upsert(proxied, first)
            gateway.setSeen(account, ids.decode(first.id), true)
            assertThat(gateway.messages(proxied, "INBOX", 10).single().unread).isFalse()
            assertThat(proxy.fetchCommands.get()).isEqualTo(2)
        }
    }

    @Test fun `Gmail uses two header fetches for a cold inbox page of fifty messages`() {
        connectedStore().use { store ->
            val messages = (1..49).map { index ->
                MimeMessage(Session.getInstance(Properties())).apply {
                    setFrom("sender@example.test")
                    setSubject("Page fixture $index")
                    setText("Fixture")
                    saveChanges()
                }
            }.toTypedArray()
            store.getFolder("INBOX").appendMessages(messages)
        }
        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val view = account.view.copy(imap = account.view.imap.copy(port = proxy.port))
            fun proxied(providerId: String) = StoredAccount(account.ownerId,view.copy(providerId=providerId),account.encryptedSecret)
            val baseline = gateway.messages(proxied("custom"),"INBOX",50)
            assertThat(baseline).hasSize(50)
            assertThat(proxy.fetchCommands.get()).isEqualTo(5)

            val before = proxy.fetchCommands.get()
            assertThat(gateway.messages(proxied("gmail"),"INBOX",50)).isEqualTo(baseline)
            assertThat(proxy.fetchCommands.get() - before).isEqualTo(2)
        }
    }

    @Test fun `attachment history fetches new headers and MIME structure together`() {
        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val proxied = StoredAccount(account.ownerId, account.view.copy(imap = account.view.imap.copy(port = proxy.port)),
                account.encryptedSecret)
            val query = HistoryQuery(account.view.id, keyword = "说明", attachmentName = true)
            val first = gateway.history(proxied, query).messages.single()
            assertThat(first.subject).isEqualTo("中文主题与附件")
            assertThat(first.attachmentNames).containsExactly("说明.txt")
            assertThat(proxy.fetchCommands.get()).isEqualTo(1)

            cache.upsert(proxied, first.copy(attachmentNames = null))
            val second = gateway.history(proxied, query).messages.single()
            assertThat(second.attachmentNames).containsExactly("说明.txt")
            assertThat(proxy.fetchCommands.get()).isEqualTo(3)

            cache.upsert(proxied, second)
            assertThat(gateway.history(proxied, query).messages.single()).isEqualTo(second)
            assertThat(proxy.fetchCommands.get()).isEqualTo(4)

            server.managers.userManager.getUser("alice").deliver(MimeMessage(Session.getInstance(Properties())).apply {
                setFrom("sender@example.test")
                setSubject("plain history fixture")
                setText("No attachments")
                saveChanges()
            })
            val mixed = gateway.history(proxied, query).messages.associate { it.subject to it.attachmentNames }
            assertThat(mixed).containsEntry(first.subject, listOf("说明.txt"))
                .containsEntry("plain history fixture", emptyList())
            assertThat(proxy.fetchCommands.get()).isEqualTo(6)
        }
    }

    @Test fun `another attachment search reuses names from a previously unmatched message`() {
        val original = gateway.messages(account,"INBOX",10).single()
        cache.upsert(account,original)
        server.managers.userManager.getUser("alice").deliver(MimeMessage(Session.getInstance(Properties())).apply {
            setFrom("sender@example.test")
            setSubject("uncached history fixture")
            setText("No attachments")
            saveChanges()
        })
        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val proxied = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            val query = HistoryQuery(account.view.id,keyword="different-name",attachmentName=true)
            val firstPage = gateway.history(proxied,query).messages.associateBy { it.subject }
            val first = firstPage.getValue(original.subject)
            assertThat(query.matches(first)).isFalse()
            assertThat(first.attachmentNames).containsExactly("说明.txt")
            assertThat(firstPage.getValue("uncached history fixture").attachmentNames).isEmpty()
            assertThat(proxy.fetchCommands.get()).isEqualTo(3)
            assertThat(proxy.combinedHeaderAndStructureFetches.get()).isEqualTo(1)

            gateway.setSeen(account,ids.decode(original.id),true)
            val next = query.copy(keyword="说明")
            val secondPage = gateway.history(proxied,next).messages.associateBy { it.subject }
            val second = secondPage.getValue(original.subject)
            assertThat(next.matches(second)).isTrue()
            assertThat(second.unread).isFalse()
            assertThat(secondPage.getValue("uncached history fixture").attachmentNames).isEmpty()
            assertThat(proxy.fetchCommands.get()).isEqualTo(5)
            assertThat(proxy.combinedHeaderAndStructureFetches.get()).isEqualTo(1)

            server.managers.userManager.getUser("alice").deliver(MimeMessage(Session.getInstance(Properties())).apply {
                setFrom("sender@example.test")
                setSubject("new history fixture")
                setText("No attachments")
                saveChanges()
            })
            val beforeMixed = proxy.fetchCommands.get()
            val mixed = gateway.history(proxied,next).messages.associateBy { it.subject }
            assertThat(mixed.getValue("new history fixture").attachmentNames).isEmpty()
            assertThat(mixed.getValue(original.subject)).isEqualTo(second)
            assertThat(proxy.fetchCommands.get() - beforeMixed).isEqualTo(2)
        }
    }

    @Test fun `Gmail attachment history batches header-only reads even after a new message arrives`() {
        val original = gateway.messages(account,"INBOX",1).single()
        cache.upsert(account,original)
        connectedStore().use { store ->
            val messages = (1 until HISTORY_PAGE_SIZE).map { index ->
                MimeMessage(Session.getInstance(Properties())).apply {
                    setFrom("sender@example.test")
                    setSubject("History fixture $index")
                    setText("No attachments")
                    saveChanges()
                }
            }.toTypedArray()
            store.getFolder("INBOX").appendMessages(messages)
        }
        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val view = account.view.copy(providerId="gmail",imap=account.view.imap.copy(port=proxy.port))
            val proxied = StoredAccount(account.ownerId,view,account.encryptedSecret)
            val query = HistoryQuery(view.id,keyword="missing-name",attachmentName=true)
            val first = gateway.history(proxied,query).messages
            assertThat(first).hasSize(HISTORY_PAGE_SIZE).noneMatch(query::matches)
            val fetches = proxy.fetchCommands.get()
            val combined = proxy.combinedHeaderAndStructureFetches.get()

            val next = query.copy(keyword="说明")
            val repeated = gateway.history(proxied,next).messages
            assertThat(repeated).containsExactlyInAnyOrderElementsOf(first)
            assertThat(repeated.filter(next::matches).single().attachmentNames).containsExactly("说明.txt")
            assertThat(proxy.fetchCommands.get() - fetches).isEqualTo(2)
            assertThat(proxy.combinedHeaderAndStructureFetches.get()).isEqualTo(combined)

            server.managers.userManager.getUser("alice").deliver(MimeMessage(Session.getInstance(Properties())).apply {
                setFrom("sender@example.test")
                setSubject("New history fixture")
                setContent(MimeMultipart().apply {
                    addBodyPart(MimeBodyPart().apply { setText("New attachment") })
                    addBodyPart(MimeBodyPart().apply { setText("File"); fileName = "说明-new.txt" })
                })
                saveChanges()
            })
            val beforeNew = proxy.fetchCommands.get()
            val updated = gateway.history(proxied,next).messages
            assertThat(updated).hasSize(HISTORY_PAGE_SIZE)
            val fresh = updated.single { it.subject == "New history fixture" }
            assertThat(next.matches(fresh)).isTrue()
            assertThat(fresh.attachmentNames).containsExactly("说明-new.txt")
            assertThat(proxy.fetchCommands.get() - beforeNew).isEqualTo(3)
            assertThat(proxy.combinedHeaderAndStructureFetches.get() - combined).isEqualTo(1)
        }
    }

    @Test fun `an uncached folder fetches metadata and flags together even when inbox is cached`() {
        cache.upsert(account,gateway.messages(account,"INBOX",1).single())
        connectedStore().use { store ->
            val archive = store.getFolder("Archive")
            archive.create(Folder.HOLDS_MESSAGES)
            archive.appendMessages(arrayOf(MimeMessage(Session.getInstance(Properties())).apply {
                setFrom("sender@example.test")
                setSubject("Archive fixture")
                setText("Archived message")
                saveChanges()
            }))
        }
        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val proxied = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            val archived = gateway.messages(proxied,"Archive",1).single()
            assertThat(archived.subject).isEqualTo("Archive fixture")
            assertThat(archived.folder).isEqualTo("Archive")
            assertThat(archived.unread).isTrue()
            assertThat(proxy.fetchCommands.get()).isEqualTo(1)
            assertThat(proxy.listCommands.get()).isEqualTo(1)

            val detail = gateway.detail(proxied,ids.decode(archived.id))
            assertThat(detail.bodyText).contains("Archived message")
            assertThat(detail.summary.outgoing).isEqualTo(archived.outgoing)
            assertThat(detail.summary.inTrash).isEqualTo(archived.inTrash)
            assertThat(proxy.listCommands.get()).isEqualTo(2)
        }
    }

    @Test fun `snapshot checks old unread UIDs and returns only changed flags or missing locators`() {
        val original=gateway.messages(account,"INBOX",1).single()
        cache.upsert(account,original)
        connectedStore().use { store ->
            val inbox=store.getFolder("INBOX") as IMAPFolder
            inbox.open(Folder.READ_WRITE)
            repeat(3) { index ->
                inbox.appendMessages(arrayOf(MimeMessage(Session.getInstance(Properties())).apply {
                    setFrom("later@example.test");setSubject("new-$index");setText("new");saveChanges()
                }))
            }
            inbox.close(false)
        }
        val recent = gateway.messages(account,"INBOX",1).single()
        cache.upsert(account,recent)
        gateway.setSeen(account,ids.decode(recent.id),true)
        val present = IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val proxied = StoredAccount(account.ownerId, account.view.copy(imap = account.view.imap.copy(port = proxy.port)),
                account.encryptedSecret)
            gateway.snapshot(proxied, 1).also { assertThat(proxy.fetchCommands.get()).isEqualTo(2) }
        }
        assertThat(present.missingLocators).isEmpty()
        assertThat(present.messages.map { it.id }).containsExactly(recent.id)
        assertThat(present.messages.single().unread).isFalse()
        gateway.setStarred(account,ids.decode(original.id),true)
        val starred = gateway.snapshot(account,1).messages.single { it.id == original.id }
        assertThat(starred.starred).isTrue()
        assertThat(starred.unread).isTrue()
        IncorrectBodySizeProxy(server.imap.port, rejectUidFlags = true).use { proxy ->
            val proxied = StoredAccount(account.ownerId, account.view.copy(imap = account.view.imap.copy(port = proxy.port)),
                account.encryptedSecret)
            val fallback = gateway.snapshot(proxied, 1)
            assertThat(fallback.missingLocators).isEmpty()
            assertThat(fallback.messages.single { it.id == original.id }).isEqualTo(starred)
            assertThat(proxy.fetchCommands.get()).isEqualTo(4)
        }
        cache.upsert(account,starred)
        assertThat(gateway.snapshot(account,1).messages.map { it.id }).containsExactly(recent.id)
        gateway.setSeen(account,ids.decode(original.id),true)
        assertThat(gateway.snapshot(account,1).messages.single { it.id == original.id }.unread).isFalse()
        connectedStore().use { store ->
            val inbox=store.getFolder("INBOX") as IMAPFolder
            inbox.open(Folder.READ_WRITE)
            val message=inbox.getMessageByUID(ids.decode(original.id).uid)
            message.setFlag(Flags.Flag.DELETED,true)
            inbox.expunge(arrayOf(message));inbox.close(false)
        }
        val snapshot = gateway.snapshot(account,1)
        assertThat(snapshot.missingLocators).containsExactly(original.id)
        cache.removeMissing(account.ownerId,account.view.id,snapshot.missingLocators)
        assertThat(cache.headers(account.ownerId,account.view.id)).doesNotContainKey(original.id)
        assertThat(gateway.messages(account,"INBOX",10)).hasSize(3)
    }
    @Test fun `IMAP sync uses one folder listing for Inbox and Sent`() {
        connectedStore().use { store ->
            val sent = store.getFolder("Sent")
            sent.create(Folder.HOLDS_MESSAGES)
            sent.appendMessages(arrayOf(MimeMessage(Session.getInstance(Properties())).apply {
                setFrom("alice@example.test")
                setSubject("Sent sync fixture")
                setText("Sent")
                saveChanges()
            }))
        }
        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val proxied = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            val snapshot = gateway.snapshot(proxied,10)
            assertThat(snapshot.warnings).isEmpty()
            assertThat(snapshot.messages.map { it.folder }).containsExactly("INBOX","Sent")
            assertThat(snapshot.messages.map { it.outgoing }).containsExactly(false,true)
            assertThat(snapshot.messages.map { it.unread }).containsExactly(true,false)
            assertThat(proxy.listCommands.get()).isEqualTo(1)
        }
    }
    @Test fun `history shares folder discovery and header cache reads between inbox and sent matches`() {
        connectedStore().use { store ->
            val sent = store.getFolder("Sent")
            sent.create(Folder.HOLDS_MESSAGES)
            sent.appendMessages(arrayOf(MimeMessage(Session.getInstance(Properties())).apply {
                setFrom("sender@example.test")
                setSubject("sent history fixture")
                setText("sent")
                saveChanges()
            }))
        }
        val query = HistoryQuery(account.view.id,keyword="sender@example.test")
        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val proxied = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            val results = gateway.history(proxied,query)
            assertThat(results.messages.map { it.subject }).containsExactly("中文主题与附件","sent history fixture")
            assertThat(results.messages.map { it.outgoing }).containsExactly(false,true)
            assertThat(results.cursor).containsExactlyEntriesOf(mapOf("inbox" to "","sent" to ""))
            assertThat(proxy.listCommands.get()).isEqualTo(1)
            verify(cache).headers(account.ownerId,account.view.id)

            val sentOnly = gateway.history(proxied,query.copy(cursor=mapOf("inbox" to "")))
            assertThat(sentOnly.messages.map { it.subject }).containsExactly("sent history fixture")
            assertThat(proxy.listCommands.get()).isEqualTo(2)

            clearInvocations(cache)
            val inboxOnly = query.copy(keyword="no-result@example.test",cursor=mapOf("sent" to ""))
            assertThat(gateway.history(proxied,inboxOnly).messages).isEmpty()
            assertThat(proxy.listCommands.get()).isEqualTo(2)
            verify(cache,never()).headers(account.ownerId,account.view.id)
        }
    }
    @Test fun `history pagination keeps its boundary when new matches arrive`() {
        val user = server.managers.userManager.getUser("alice")
        fun deliver(subject: String, from: String = "paging@example.test") {
            user.deliver(MimeMessage(Session.getInstance(Properties())).apply {
                setFrom(from)
                setRecipients(jakarta.mail.Message.RecipientType.TO,"alice@example.test")
                setSubject(subject)
                setText("history paging fixture")
                saveChanges()
            })
        }
        val subjects = (1..HISTORY_PAGE_SIZE+5).map { "paging match $it" }
        subjects.forEachIndexed { index, subject ->
            if (index % 8 == 0) deliver("unrelated $index","unrelated@example.test")
            deliver(subject)
        }
        val query = HistoryQuery(account.view.id,keyword="paging@example.test")
        val first = gateway.history(account,query)
        assertThat(first.messages.map { it.subject })
            .containsExactlyInAnyOrderElementsOf(subjects.takeLast(HISTORY_PAGE_SIZE))
        assertThat(first.cursor["inbox"]).isNotBlank()

        deliver("paging match arrived later")
        for (rejectBoundedSearch in listOf(false,true)) {
            IncorrectBodySizeProxy(server.imap.port,rejectBoundedSearch=rejectBoundedSearch).use { proxy ->
                val proxied = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                    account.encryptedSecret)
                val second = gateway.history(proxied,query.copy(cursor=first.cursor))
                assertThat(second.messages.map { it.subject })
                    .containsExactlyInAnyOrderElementsOf(subjects.take(5))
                assertThat(second.cursor["inbox"]).isEmpty()
                assertThat(proxy.boundedSearches.get()).isEqualTo(1)
            }
        }

        connectedStore().use { store ->
            val inbox = store.getFolder("INBOX") as IMAPFolder
            inbox.open(Folder.READ_WRITE)
            val anchorUid = first.cursor.getValue("inbox").substringAfter(':').toLong()
            val anchor = inbox.getMessageByUID(anchorUid)
            anchor.setFlag(Flags.Flag.DELETED,true)
            inbox.expunge(arrayOf(anchor))
            inbox.close(false)
        }
        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val proxied = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            val resumed = gateway.history(proxied,query.copy(cursor=first.cursor))
            assertThat(resumed.messages.map { it.subject }).containsExactlyInAnyOrderElementsOf(subjects.take(5))
            assertThat(resumed.cursor["inbox"]).isEmpty()
            assertThat(proxy.fetchCommands.get()).isEqualTo(3)
        }
    }
    @Test fun `quoted printable text is not truncated when BODYSTRUCTURE incorrectly reports zero bytes`() {
        val message=MimeMessage(Session.getInstance(Properties())).apply {
            setFrom(InternetAddress("sender@example.test"));setRecipients(jakarta.mail.Message.RecipientType.TO,"alice@example.test")
            setSubject("zero-size-regression");setText("Short quoted-printable body with marker: body-size-test","UTF-8")
            setHeader("Content-Transfer-Encoding","quoted-printable");saveChanges()
        }
        server.managers.userManager.getUser("alice").deliver(message)
        IncorrectBodySizeProxy(server.imap.port).use {proxy ->
            val proxied=StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),account.encryptedSecret)
            val summary=gateway.messages(proxied,"INBOX",1).single()
            val detail=gateway.detail(proxied,ids.decode(summary.id))
            assertThat(detail.bodyText).contains("body-size-test")
            assertThat(proxy.replacements.get()).isPositive()
        }
    }
    private fun deliverTo(subject: String) {
        server.managers.userManager.getUser("alice").deliver(MimeMessage(Session.getInstance(Properties())).apply {
            setFrom("push@example.test")
            setRecipients(jakarta.mail.Message.RecipientType.TO,"alice@example.test")
            setSubject(subject)
            setText("push fixture")
            saveChanges()
        })
    }
    @Test fun `malformed address headers do not abort inbox synchronization or opening mail`() {
        val malformed = MimeMessage(Session.getInstance(Properties())).apply {
            setHeader("From","Broken <sender@example.test")
            setHeader("Sender","fallback@example.test")
            setHeader("To","Broken <recipient@example.test")
            setHeader("Cc","\"正常联系人\" <cc@example.test>")
            setHeader("Reply-To","Broken <reply@example.test")
            setHeader("Bcc","private@example.test")
            setSubject("Malformed address fixture","UTF-8")
            setText("body remains readable","UTF-8")
            saveChanges()
        }
        connectedStore().use { it.getFolder("INBOX").appendMessages(arrayOf(malformed)) }
        val snapshot = gateway.snapshot(account,100)
        assertThat(snapshot.messages).hasSize(2)
        val selected = snapshot.messages.single { it.subject == "Malformed address fixture" }
        assertThat(selected.from.email).isEqualTo("fallback@example.test")
        assertThat(selected.to).isEmpty()
        assertThat(selected.cc.single().email).isEqualTo("cc@example.test")
        assertThat(selected.replyTo).isEmpty()
        assertThat(selected.bcc.single().email).isEqualTo("private@example.test")
        val detail = gateway.detail(account,ids.decode(selected.id))
        assertThat(detail.bodyText).contains("body remains readable")
        assertThat(detail.summary.from.email).isEqualTo("fallback@example.test")
        assertThat(detail.cc.single().email).isEqualTo("cc@example.test")
        malformed.removeHeader("Sender")
        connectedStore().use { it.getFolder("INBOX").appendMessages(arrayOf(malformed)) }
        assertThat(gateway.messages(account,"INBOX",100).count { it.from.email.isEmpty() }).isEqualTo(1)
    }

    @Test fun `a dropped login connection is retried once before reading mail`() {
        IncorrectBodySizeProxy(server.imap.port,dropLoginCount=1).use { proxy ->
            val proxied = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            assertThat(gateway.messages(proxied,"INBOX",10)).hasSize(1)
            assertThat(proxy.connections.get()).isEqualTo(2)
            assertThat(proxy.droppedLogins.get()).isEqualTo(1)
        }
        IncorrectBodySizeProxy(server.imap.port,dropLoginCount=3).use { proxy ->
            val proxied = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            assertThatThrownBy { gateway.messages(proxied,"INBOX",10) }.isInstanceOf(ApiException::class.java)
            assertThat(proxy.connections.get()).isEqualTo(2)
        }
    }

    @Test fun `consecutive operations reuse one authenticated connection and a check logs in again`() {
        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val proxied = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            val summary = gateway.messages(proxied,"INBOX",10).single()
            gateway.setSeen(proxied,ids.decode(summary.id),true)
            gateway.detail(proxied,ids.decode(summary.id))
            assertThat(proxy.connections.get()).isEqualTo(1)

            // A changed setting never reuses the old connection.
            val renamed = StoredAccount(proxied.ownerId,proxied.view.copy(updatedAt=proxied.view.updatedAt+1),proxied.encryptedSecret)
            gateway.messages(renamed,"INBOX",10)
            assertThat(proxy.connections.get()).isEqualTo(2)

            // A connection check authenticates again even though an idle connection is available.
            gateway.check(renamed)
            assertThat(proxy.connections.get()).isEqualTo(3)
        }
    }
    @Test fun `an unchanged CONDSTORE mailbox skips folder listing and fetches until it changes`() {
        val modSeq = java.util.concurrent.atomic.AtomicLong(1)
        IncorrectBodySizeProxy(server.imap.port,modSeq=modSeq).use { proxy ->
            val proxied = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            val first = gateway.snapshot(proxied,100)
            assertThat(first.messages).isNotEmpty()
            cache.upsertSummaries(proxied,first.messages)
            val fetches = proxy.fetchCommands.get()
            assertThat(proxy.listCommands.get()).isEqualTo(1)

            val unchanged = gateway.snapshot(proxied,100)
            assertThat(unchanged.messages).isEmpty()
            assertThat(proxy.fetchCommands.get()).isEqualTo(fetches)
            assertThat(proxy.listCommands.get()).isEqualTo(1)

            deliverTo("after modseq")
            modSeq.incrementAndGet()
            val changed = gateway.snapshot(proxied,100)
            assertThat(changed.messages.map { it.subject }).contains("after modseq")
            assertThat(proxy.fetchCommands.get()).isGreaterThan(fetches)
            assertThat(proxy.listCommands.get()).isEqualTo(1)
        }
    }
    @Test fun `a server without CONDSTORE is always read in full`() {
        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val proxied = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            gateway.snapshot(proxied,100)
            val fetches = proxy.fetchCommands.get()
            gateway.snapshot(proxied,100)
            assertThat(proxy.fetchCommands.get()).isGreaterThan(fetches)
            assertThat(proxy.statusCommands.get()).isZero()
        }
    }
    @Test fun `IMAP IDLE reports newly delivered mail and stops when closed`() {
        val ready = java.util.concurrent.CountDownLatch(1)
        val changed = java.util.concurrent.CountDownLatch(1)
        var close: () -> Unit = {}
        val active = java.util.concurrent.atomic.AtomicBoolean(true)
        var supported: Boolean? = null
        val watcher = Thread {
            supported = runCatching {
                gateway.idleInbox(account,ready={ ready.countDown() },changed={ changed.countDown() },active={ active.get() },
                    register={ close = it })
            }.getOrDefault(true)
        }.apply { isDaemon = true; start() }

        assertThat(ready.await(10,java.util.concurrent.TimeUnit.SECONDS)).isTrue()
        deliverTo("pushed mail")
        assertThat(changed.await(10,java.util.concurrent.TimeUnit.SECONDS)).isTrue()

        active.set(false)
        close()
        watcher.join(10_000)
        assertThat(watcher.isAlive).isFalse()
        assertThat(supported).isTrue()
    }

    @Test fun `idle delivery publishes new inbox summaries without scanning other mailboxes or Sent`() {
        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val tracked = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            val other = tracked.view.copy(id="other",protocol=MailProtocol.JMAP)
            val accounts = mock(AccountRepository::class.java)
            `when`(accounts.list(account.ownerId)).thenReturn(listOf(tracked.view,other))
            `when`(accounts.get(account.ownerId,account.view.id)).thenReturn(tracked)
            val service = ConversationService(accounts,GatewayRegistry(listOf(gateway)),cache,mock(MailService::class.java))
            val watcher = MailPushWatcher(accounts,gateway,service,GmailMailRoute(fixtureProperties),fixtureProperties)
            try {
                val initial = changes.current(account.ownerId)
                watcher.touch(account.ownerId)
                val baseline = changes.await(account.ownerId,initial,10_000)
                assertThat(baseline).isNotEqualTo(initial)
                assertThat(cache.headers(account.ownerId,account.view.id).values.map { it.subject })
                    .containsExactly("中文主题与附件")

                val deliveredAt = System.nanoTime()
                deliverTo("first push")
                deliverTo("second push")
                var revision = baseline
                val deadline = deliveredAt + TimeUnit.SECONDS.toNanos(10)
                var subjects: List<String>
                do {
                    val remaining = TimeUnit.NANOSECONDS.toMillis(deadline - System.nanoTime()).coerceAtLeast(0)
                    revision = changes.await(account.ownerId,revision,remaining)
                    subjects = cache.headers(account.ownerId,account.view.id).values.map { it.subject }
                } while (subjects.size < 3 && System.nanoTime() < deadline)
                assertThat(subjects).containsExactlyInAnyOrder("中文主题与附件","first push","second push")
                println("Local inbox delivery to cache and change feed: ${TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - deliveredAt)} ms")
                assertThat(proxy.listCommands.get()).isZero()
                verify(accounts,never()).get(account.ownerId,other.id)
            } finally {
                watcher.close()
                service.stopSyncWorkers()
            }
        }
    }

    @Test fun `inbox UID cursor fills a gap and is rebuilt after UID validity changes`() {
        val initial = mutableListOf<MessageSummary>()
        val before = checkNotNull(gateway.inboxChanges(account,null,initial::addAll))
        assertThat(initial.map { it.subject }).containsExactly("中文主题与附件")
        val unchanged = mutableListOf<MessageSummary>()
        assertThat(gateway.inboxChanges(account,before,unchanged::addAll)).isEqualTo(before)
        assertThat(unchanged).isEmpty()

        deliverTo("arrived while disconnected")
        deliverTo("arrived after reconnect")
        val delta = mutableListOf<MessageSummary>()
        val after = checkNotNull(gateway.inboxChanges(account,before) {
            delta.addAll(it)
            deliverTo("arrived during fetch")
        })
        assertThat(after.nextUid).isGreaterThan(before.nextUid)
        assertThat(delta.map { it.subject }).containsExactlyInAnyOrder("arrived while disconnected","arrived after reconnect")
        val followUp = mutableListOf<MessageSummary>()
        val latest = gateway.inboxChanges(account,after,followUp::addAll)
        assertThat(followUp.map { it.subject }).containsExactly("arrived during fetch")

        val rebuilt = mutableListOf<MessageSummary>()
        assertThat(gateway.inboxChanges(account,before.copy(uidValidity=before.uidValidity + 1),rebuilt::addAll)).isEqualTo(latest)
        assertThat(rebuilt.map { it.subject }).containsExactlyInAnyOrder(
            "中文主题与附件","arrived while disconnected","arrived after reconnect","arrived during fetch")
    }

    @Test fun `proxied inbox polling reuses its connection and yields to readers`() {
        IncorrectBodySizeProxy(server.imap.port).use { proxy ->
            val props = fixtureProperties.copy(gmailProxyInboxPollMs=1_000)
            val tracked = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                account.encryptedSecret)
            val route = spy(GmailMailRoute(props))
            // Keep the admission and shared slot real, with an isolated IMAP server supplying the mailbox.
            org.mockito.Mockito.doReturn(true).`when`(route).proxies(tracked)
            val transport = ImapSmtpGateway(fixtureVault,EndpointPolicy(props),props,ids,cache=cache,gmailRoute=route)
            val accounts = mock(AccountRepository::class.java)
            `when`(accounts.list(account.ownerId)).thenReturn(listOf(tracked.view))
            `when`(accounts.get(account.ownerId,account.view.id)).thenReturn(tracked)
            val service = ConversationService(accounts,GatewayRegistry(listOf(transport)),cache,mock(MailService::class.java))
            val watcher = MailPushWatcher(accounts,transport,service,route,props)
            try {
                val initial = changes.current(account.ownerId)
                watcher.touch(account.ownerId)
                val baseline = changes.await(account.ownerId,initial,5_000)
                assertThat(baseline).isNotEqualTo(initial)
                assertThat(watcher.monitoring(account.ownerId)).isEqualTo(MailPushWatcher.Monitoring.FAST_POLL)
                val initialFetches = proxy.fetchCommands.get()

                assertThat(changes.await(account.ownerId,baseline,1_200)).isEqualTo(baseline)
                assertThat(proxy.statusCommands.get()).isPositive()
                assertThat(proxy.fetchCommands.get()).isEqualTo(initialFetches)

                route.operation(tracked) {
                    deliverTo("new through the shared route")
                    assertThat(changes.await(account.ownerId,baseline,1_200)).isEqualTo(baseline)
                    assertThat(cache.headers(account.ownerId,account.view.id).values.map { it.subject })
                        .containsExactly("中文主题与附件")
                }
                assertThat(changes.await(account.ownerId,baseline,5_000)).isNotEqualTo(baseline)
                assertThat(cache.headers(account.ownerId,account.view.id).values.map { it.subject })
                    .containsExactlyInAnyOrder("中文主题与附件","new through the shared route")
                assertThat(proxy.connections.get()).isEqualTo(1)
                assertThat(proxy.listCommands.get()).isZero()
            } finally {
                watcher.close()
                service.stopSyncWorkers()
                transport.closeIdleConnections()
            }
        }
    }
    private fun connectedStore(): IMAPStore {
        val store=Session.getInstance(Properties()).getStore("imap") as IMAPStore
        store.connect("127.0.0.1",server.imap.port,"alice","test-secret")
        return store
    }
    @Test fun `star flag survives reconnect refresh and cancellation`() {
        val summary=gateway.messages(account,"INBOX",1).single()
        cache.upsert(account,summary)
        gateway.setStarred(account,ids.decode(summary.id),true)
        assertThat(gateway.messages(account,"INBOX",1).single().starred).isTrue()
        gateway.setStarred(account,ids.decode(summary.id),false)
        assertThat(gateway.messages(account,"INBOX",1).single().starred).isFalse()
    }
    @Test fun `trash moves exactly one message and never expunges another deleted message`() {
        connectedStore().use { store ->
            store.getFolder("Trash").create(Folder.HOLDS_MESSAGES)
            val inbox=store.getFolder("INBOX") as IMAPFolder
            inbox.open(Folder.READ_WRITE)
            val other=MimeMessage(Session.getInstance(Properties())).apply { setFrom("other@example.test");setSubject("unrelated-deleted");setText("keep");saveChanges() }
            inbox.appendMessages(arrayOf(other))
            inbox.getMessage(2).setFlag(Flags.Flag.DELETED,true)
            inbox.close(false)
        }
        val selected=gateway.messages(account,"INBOX",10).first { it.subject == "中文主题与附件" }
        gateway.setStarred(account,ids.decode(selected.id),true)
        gateway.trash(account,ids.decode(selected.id))
        val remaining=gateway.messages(account,"INBOX",10)
        assertThat(remaining.map { it.subject }).containsExactly("unrelated-deleted")
        val trashed=gateway.messages(account,"Trash",10).single()
        assertThat(trashed.inTrash).isTrue()
        assertThat(trashed.starred).isTrue()
        assertThat(trashed.subject).isEqualTo(selected.subject)
        assertThatThrownBy { gateway.trash(account,ids.decode(trashed.id)) }.isInstanceOf(ApiException::class.java).hasMessageContaining("永久删除")
        assertThat(gateway.messages(account,"Trash",10)).hasSize(1)
    }
    @Test fun `unknown trash destination or stale locator never deletes original mail`() {
        val selected=gateway.messages(account,"INBOX",10).single()
        assertThatThrownBy { gateway.trash(account,ids.decode(selected.id)) }.isInstanceOf(ApiException::class.java).hasMessageContaining("垃圾箱")
        assertThat(gateway.messages(account,"INBOX",10)).hasSize(1)
        assertThatThrownBy { gateway.setStarred(account,ids.decode(selected.id).copy(uidValidity=1),true) }
            .isInstanceOf(ApiException::class.java).hasMessageContaining("标识已变化")
    }

    @Test fun `IMAP snapshot publishes inbox before fetching the sent folder`() {
        connectedStore().use { it.getFolder("Sent").create(Folder.HOLDS_MESSAGES) }
        val batches = mutableListOf<List<MessageSummary>>()
        val result = gateway.snapshot(account,10) { batch ->
            batches.add(batch)
            if (batches.size == 1) {
                assertThat(batch.single().folder).isEqualTo("INBOX")
                connectedStore().use { store ->
                    store.getFolder("Sent").appendMessages(arrayOf(MimeMessage(Session.getInstance(Properties())).apply {
                        setFrom("alice@example.test");setRecipients(jakarta.mail.Message.RecipientType.TO,"other@example.test")
                        setSubject("sent after inbox published");setText("fixture");saveChanges()
                    }))
                }
            }
        }
        assertThat(batches).hasSize(2)
        assertThat(batches.last().single().subject).isEqualTo("sent after inbox published")
        assertThat(result.messages).hasSize(2)
    }

    @Test fun `bulk IMAP read confirms selected UIDs and skips missing and unselected mail`() {
        val first = gateway.messages(account,"INBOX",10).single()
        connectedStore().use { store ->
            val inbox = store.getFolder("INBOX")
            inbox.appendMessages(listOf("second","leave unread").map { title ->
                MimeMessage(Session.getInstance(Properties())).apply {
                    setFrom("sender@example.test"); setSubject(title); setText(title); saveChanges()
                }
            }.toTypedArray())
        }
        val before = gateway.messages(account,"INBOX",10)
        val selected = listOf(ids.decode(first.id),ids.decode(before.single { it.subject == "second" }.id))
        val missing = selected.first().copy(uid=9999)
        val reports = mutableListOf<SeenBatch>()

        gateway.markRead(account,selected+missing,reports::add)

        assertThat(reports.flatMap { it.marked }).containsExactlyInAnyOrderElementsOf(selected)
        assertThat(reports.flatMap { it.missing }).containsExactly(missing)
        assertThat(gateway.messages(account,"INBOX",10).filter { it.unread }.map { it.subject })
            .containsExactly("leave unread")
    }

    @Test fun `permanent IMAP deletion removes one trash UID and its cache without expunging other deleted mail`() {
        val repository = mock(AccountRepository::class.java)
        `when`(repository.get(account.ownerId,account.view.id)).thenReturn(account)
        val mail = MailService(repository,GatewayRegistry(listOf(gateway)),ids,cache)
        connectedStore().use { store -> store.getFolder("Trash").create(Folder.HOLDS_MESSAGES) }
        val inbox = gateway.messages(account,"INBOX",10).single()
        assertThatThrownBy { mail.permanentlyDelete(account.ownerId,inbox.id) }
            .isInstanceOf(ApiException::class.java).hasMessageContaining("只能永久删除")
        mail.trash(account.ownerId,inbox.id)
        val target = gateway.messages(account,"Trash",10).single()
        val targetLocator = ids.decode(target.id)
        connectedStore().use { store ->
            val trash = store.getFolder("Trash")
            trash.open(Folder.READ_WRITE)
            val other = MimeMessage(Session.getInstance(Properties())).apply {
                setFrom("other@example.test"); setSubject("保留这封测试邮件"); setText("keep"); saveChanges()
            }
            trash.appendMessages(arrayOf(other))
            trash.getMessage(2).setFlag(Flags.Flag.DELETED,true)
            trash.close(false)
        }
        assertThat(gateway.folders(account).filter { it.inTrash }.map { it.path }).containsExactly("Trash")
        val other = gateway.messages(account,"Trash",10).single { it.id != target.id }
        val targetCache = cache.upsert(account,target,gateway.detail(account,targetLocator))
        val otherCache = cache.upsert(account,other)
        assertThatThrownBy { mail.permanentlyDelete(account.ownerId,ids.encode(targetLocator.copy(uidValidity=targetLocator.uidValidity+1))) }
            .isInstanceOf(RemoteMessageMissing::class.java).hasMessageContaining("标识已变化")
        IncorrectBodySizeProxy(server.imap.port,hideUidPlus=true).use { proxy ->
            val proxied = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),account.encryptedSecret)
            assertThatThrownBy { gateway.permanentlyDelete(proxied,targetLocator) }
                .isInstanceOf(ApiException::class.java).hasMessageContaining("不支持安全地永久删除")
        }
        assertThat(gateway.messages(account,"Trash",10)).hasSize(2)
        connectedStore().use { store ->
            val trash = store.getFolder("Trash") as IMAPFolder
            trash.open(Folder.READ_ONLY)
            assertThat(trash.getMessageByUID(targetLocator.uid).isSet(Flags.Flag.DELETED)).isFalse()
            trash.close(false)
        }

        mail.permanentlyDelete(account.ownerId,target.id)

        assertThatThrownBy { gateway.detail(account,targetLocator) }.isInstanceOf(RemoteMessageMissing::class.java)
        assertThatThrownBy { cache.get(account.ownerId,targetCache.id) }.isInstanceOf(ApiException::class.java)
        assertThat(cache.get(account.ownerId,otherCache.id).summary).isEqualTo(other)
        assertThatThrownBy { mail.permanentlyDelete(account.ownerId,target.id) }.isInstanceOf(RemoteMessageMissing::class.java)
        connectedStore().use { store ->
            val trash = store.getFolder("Trash") as IMAPFolder
            trash.open(Folder.READ_ONLY)
            assertThat(trash.messageCount).isEqualTo(1)
            assertThat(trash.getMessageByUID(ids.decode(other.id).uid).isSet(Flags.Flag.DELETED)).isTrue()
            trash.close(false)
        }
    }

}
