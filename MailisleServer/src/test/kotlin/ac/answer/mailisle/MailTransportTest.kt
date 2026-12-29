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
    private lateinit var fixtureJdbc: JdbcTemplate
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
        fixtureJdbc=JdbcTemplate(ds)
        cache=spy(MailCache(fixtureJdbc,jacksonObjectMapper(),changes))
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

    @Test fun `IMAP batch preflight rejects mixed locations and stale empty confirmations never delete new arrivals`() {
        val repo = AccountRepository(fixtureJdbc,jacksonObjectMapper())
        repo.save(account,updating=false)
        val service = MailService(repo,GatewayRegistry(listOf(gateway)),ids,cache)
        val owner = account.ownerId
        val id = account.view.id
        connectedStore().use { it.getFolder("Trash").create(Folder.HOLDS_MESSAGES) }
        repeat(3) { deliverTo("extra-$it") }
        val headers = service.inbox(owner,id,"INBOX",10).messages
        fun move(index: Int) = requireNotNull(service.trash(owner,headers[index].id).summary).id
        val targets = listOf(move(0),move(1))
        val first = service.trashPreview(owner,id)
        assertThat(first.count).isEqualTo(2)
        assertThatThrownBy { service.batch(owner,BatchMailInput(targets + headers[2].id,BatchMailAction.PERMANENT_DELETE)) }
            .isInstanceOf(ApiException::class.java)
        move(2)
        assertThatThrownBy { service.emptyTrash(owner,id,EmptyTrashInput(first.confirmation)) }
            .isInstanceOf(ApiException::class.java).hasMessageContaining("重新确认")
        assertThat(service.trashPreview(owner,id).count).isEqualTo(3)
        val result = service.batch(owner,BatchMailInput(targets,BatchMailAction.PERMANENT_DELETE))
        assertThat(result.succeeded).isEqualTo(targets)
        assertThat(result.undoToken).isNull()
        val last = service.trashPreview(owner,id)
        assertThat(last.count).isOne()
        assertThat(service.emptyTrash(owner,id,EmptyTrashInput(last.confirmation))).isEqualTo(EmptyTrashResult(1,0,0))
        assertThat(cache.list(owner).single().summary.id).isEqualTo(headers[3].id)
        assertThat(gateway.messages(account,"INBOX",10)).hasSize(1)
        assertThat(gateway.messages(account,"Trash",10)).isEmpty()
    }

    @Test fun `incoming rules defer both pushes apply only once and exclude history`() {
        val mapper = jacksonObjectMapper()
        val repo = AccountRepository(fixtureJdbc,mapper)
        repo.save(account,updating=false)
        val mobile = mock(MobilePush::class.java)
        val webhook = mock(WebhookPushService::class.java)
        val store = MailCache(fixtureJdbc,mapper,changes,mobile,webhook)
        val service = MailService(repo,GatewayRegistry(listOf(gateway)),ids,store)
        val rules = MailRuleService(fixtureJdbc,mapper,service,LabelService(fixtureJdbc,mapper),store,repo,MailboxLocks())
        val owner = account.ownerId
        val rule = rules.create(owner,MailRuleInput("已读",matchBody="你好",actionType="MARK_READ"))
        val header = gateway.messages(account,"INBOX",10).single().copy(receivedAt=rule.createdAt+1,unread=true)
        store.upsertSummaries(account,listOf(header),notifyNewMail=true)
        org.mockito.Mockito.verifyNoInteractions(mobile,webhook)
        assertThat(store.cachedInbox(owner,setOf(account.view.id),null,"INBOX",10)).isEmpty()
        assertThat(service.inbox(owner,account.view.id,"INBOX",10).messages).isEmpty()
        // Keep an arrival timestamp after rule creation even when the provider rounds to seconds.
        store.upsertSummaries(account,listOf(header),notifyNewMail=true)
        val before = changes.current(owner)
        rules.drain()
        assertThat(changes.current(owner)).isGreaterThan(before)
        assertThat(store.cachedInbox(owner,setOf(account.view.id),null,"INBOX",10)).hasSize(1)
        assertThat(store.list(owner).single().summary.unread).isFalse()
        org.mockito.Mockito.verifyNoInteractions(mobile,webhook)
        store.upsertSummaries(account,listOf(header),notifyNewMail=true)
        rules.drain()
        assertThat(rules.runAgainstRecent(owner).applied).isZero()
        assertThat(fixtureJdbc.queryForObject("SELECT status FROM mail_rule_run",String::class.java)).isEqualTo("DONE")
        deliverTo("old")
        val old = gateway.messages(account,"INBOX",10).first { it.subject=="old" }.copy(receivedAt=rule.createdAt-1)
        store.upsertSummaries(account,listOf(old),processRules=true)
        assertThat(fixtureJdbc.queryForObject("SELECT COUNT(*) FROM mail_rule_job",Int::class.java)).isZero()
    }

    @Test fun `search walks equal timestamps across pages and checks indexed and pending mail together`() {
        val source = gateway.messages(account,"INBOX",1).single()
        val headers = (1..510).map { n ->
            source.copy(id=ids.encode(MessageLocator(account.view.id,"INBOX",42,n.toLong())),
                messageId=null,subject="common ${n.toString().padStart(3,'0')}",receivedAt=1234)
        }
        cache.upsertSummaries(account,headers)
        val ordered = headers.sortedBy { sha256("${account.view.id}|${it.id}") }
        val target = ordered.last()
        val owner = account.ownerId
        assertThat(cache.search(owner,"subject:${target.subject.substringAfter(' ')}")
            .map { it.id }).contains(target.id)
        assertThat(cache.search(owner,"common",limit=100).map { it.id }).isEqualTo(ordered.take(100).map { it.id })
        cache.searchIndex.rebuildBatch(500)
        assertThat(cache.search(owner,"common").map { it.id }).isEqualTo(ordered.take(50).map { it.id })
        for (item in listOf(ordered.first(),target)) {
            assertThat(cache.search(owner,"subject:${item.subject.substringAfter(' ')}").map { it.id }).contains(item.id)
        }
    }

    @Test fun `search verifies decoded content during rebuild and trim leaves headers and remote mail intact`() {
        AccountRepository(fixtureJdbc,jacksonObjectMapper()).save(account,updating=false)
        val owner = account.ownerId
        fixtureJdbc.update("INSERT INTO app_owner(id,username,password_hash,created_at) VALUES(?,?,?,1)",owner,"fixture","x")
        val storage = MailStorage(fixtureJdbc,cache,changes)
        val header = gateway.messages(account,"INBOX",10).single()
        val detail = gateway.detail(account,ids.decode(header.id)).copy(bodyText="山水信件",bodyHtml=null)
        val entry = cache.upsert(account,header,detail)
        assertThat(cache.search(owner,"山水")).hasSize(1)
        assertThat(cache.search(owner,"has:attachment 说明").single().attachmentNames).contains("说明.txt")
        cache.searchIndex.rebuildBatch()
        assertThat(cache.search(owner,"in:inbox 水信 from:sender")).hasSize(1)
        assertThat(cache.search(owner,"bodyText")).isEmpty()
        assertThat(cache.search("other","山水")).isEmpty()
        assertThat(storage.view(owner).indexed).isOne()
        assertThat(storage.view(owner).reclaimableBytes).isPositive()
        assertThat(storage.trim(owner).removed).isZero()
        cache.cacheDetail(owner,entry.id,detail.copy(bodyText="更改正文"))
        assertThat(cache.search(owner,"更改")).hasSize(1)
        assertThat(cache.search(owner,"山水")).isEmpty()
        storage.save(owner,StoragePolicy(1))
        assertThat(storage.trim(owner,now=System.currentTimeMillis()+90000000).removed).isOne()
        assertThat(cache.search(owner,"更改")).isEmpty()
        assertThat(cache.search(owner,"中文主题")).hasSize(1)
        assertThat(cache.get(owner,entry.id).detail).isNull()
        assertThat(gateway.messages(account,"INBOX",10)).hasSize(1)
        cache.cacheDetail(owner,entry.id,detail)
        assertThat(storage.trim(owner,clear=true).removed).isOne()
        assertThat(storage.trim(owner,clear=true).removed).isZero()
        cache.cacheDetail(owner,entry.id,detail.copy(bodyText="z".repeat(1048577)))
        storage.save(owner,StoragePolicy(maxMiB=1))
        assertThat(storage.trim(owner).removed).isOne()
        val protected = header.copy(id="local:fixture",messageId="<local@fixture>",outgoing=true,folder="Sent")
        val local = cache.upsert(account,protected,detail.copy(summary=protected))
        assertThat(storage.trim(owner,clear=true).removed).isZero()
        assertThat(cache.get(owner,local.id).detail).isNotNull()
        val draft = header.copy(id=ids.encode(ids.decode(header.id).copy(folder="Drafts")),folder="Drafts",
            messageId="<draft@fixture>",folderRoles=mapOf("Drafts" to "drafts"))
        cache.upsert(account,draft,detail.copy(summary=draft))
        fixtureJdbc.update("UPDATE mail_membership SET folder_role='custom' WHERE folder_path='Drafts'")
        // Simulate a legacy IMAP summary with no role map.
        fixtureJdbc.update("UPDATE mail_cache SET summary_json=? WHERE id=(SELECT cache_id FROM mail_membership WHERE folder_path='Drafts')",
            jacksonObjectMapper().writeValueAsString(draft.copy(folderRoles=emptyMap())))
        repeat(2) { MailCache(fixtureJdbc,jacksonObjectMapper()).locations.migrateLegacyRoles() }
        assertThat(storage.trim(owner,clear=true).removed).isZero()
    }

    @Test fun `archive retains stable identity body search and contact and trash hides them until restored`() {
        AccountRepository(fixtureJdbc,jacksonObjectMapper()).save(account,updating=false)
        val repo = mock(AccountRepository::class.java)
        `when`(repo.get(account.ownerId,account.view.id)).thenReturn(account)
        val service = MailService(repo,GatewayRegistry(listOf(gateway)),ids,cache)
        connectedStore().use { it.getFolder("Trash").create(Folder.HOLDS_MESSAGES) }
        val header = gateway.messages(account,"INBOX",10).single()
        val entry = cache.upsert(account,header,gateway.detail(account,ids.decode(header.id)))
        val owner = account.ownerId
        val contact = ConversationKeys.contact(header.from.email)
        service.archive(owner,header.id)
        // A body fetch that started before MOVE may return after it.
        cache.storeFetchedDetail(account,entry.id,requireNotNull(entry.detail))
        val archived = cache.get(owner,entry.id)
        assertThat(archived.summary.folder).isEqualTo("Archive")
        assertThat(archived.summary.id).isEqualTo(gateway.messages(account,"Archive",10).single().id)
        assertThat(cache.cachedInbox(owner,setOf(account.view.id),null,"INBOX",50)).isEmpty()
        assertThat(cache.search(owner,"中文主题").single().id).isEqualTo(archived.summary.id)
        assertThat(cache.collectContact(owner,contact,20) { it }.single().id).isEqualTo(entry.id)
        assertThat(archived.detail?.bodyHtml).contains("MailIsle")
        cache.forEachContactGroup(owner) { assertThat(it.unread).isFalse() }
        cache.upsertSummaries(account,gateway.messages(account,"Archive",10))
        service.trash(owner,archived.summary.id)
        val trashed = cache.get(owner,entry.id)
        assertThat(trashed.summary.inTrash).isTrue()
        assertThat(cache.collectContact(owner,contact,20) { it }).isEmpty()
        assertThat(cache.search(owner,"中文主题")).isEmpty()
        assertThat(cache.search(owner,"in:trash 中文主题")).hasSize(1)
        service.move(owner,trashed.summary.id,"INBOX")
        assertThat(cache.list(owner).single().id).isEqualTo(entry.id)
        assertThat(cache.get(owner,entry.id).summary.inTrash).isFalse()
        assertThat(cache.search(owner,"中文主题")).hasSize(1)
    }

    @Test fun `batch archive verifies COPYUID before expunge and persists single use undo`() {
        val repo = AccountRepository(fixtureJdbc,jacksonObjectMapper())
        repo.save(account,updating=false)
        val service = MailService(repo,GatewayRegistry(listOf(gateway)),ids,cache)
        val owner = account.ownerId
        val mail = MimeMessage(Session.getInstance(Properties())).apply {
            setFrom("foo@example.test"); setRecipients(jakarta.mail.Message.RecipientType.TO,"alice@example.test")
            subject="batch"; setText("second"); saveChanges()
        }
        server.managers.userManager.getUser("alice").deliver(mail)
        val headers = service.inbox(owner,account.view.id,"INBOX",10).messages
        assertThat(headers).hasSize(2)
        val batch = service.batch(owner,BatchMailInput(headers.map { it.id } + "invalid",BatchMailAction.ARCHIVE))
        assertThat(batch.failed.map { it.id }).containsExactly("invalid")
        assertThat(batch.undoCount).isEqualTo(2)
        assertThat(gateway.messages(account,"Archive",10)).hasSize(2)
        val token = requireNotNull(batch.undoToken)
        assertThatThrownBy { service.undo("other",token) }.isInstanceOf(ApiException::class.java)
        val restarted = MailService(repo,GatewayRegistry(listOf(gateway)),ids,MailCache(fixtureJdbc,jacksonObjectMapper()))
        assertThat(restarted.undo(owner,token).succeeded).hasSize(2)
        assertThat(gateway.messages(account,"INBOX",10)).hasSize(2)
        assertThatThrownBy { service.undo(owner,token) }.isInstanceOf(ApiException::class.java)
        val archived = service.archive(owner,gateway.messages(account,"INBOX",10).first().id)
        fixtureJdbc.update("UPDATE mail_move_undo SET expires_at=0")
        assertThatThrownBy { service.undo(owner,requireNotNull(archived.undoToken)) }.isInstanceOf(ApiException::class.java)
        cache.expireUndo()
        assertThat(fixtureJdbc.queryForObject("SELECT COUNT(*) FROM mail_move_undo",Int::class.java)).isZero()
    }

    @Test fun `incomplete duplicate or unrelated COPYUID sets cannot authorize source deletion`() {
        val picked = listOf(1L,2L).map { MessageLocator("a","INBOX",1,it) }
        fun receipts(set: String) = copyReceipts(listOf("* OK [COPYUID 9 "+set+"] done"),picked,"Archive")
        assertThat(receipts("1:2 7:8").values.map { it.uid }).containsExactly(7,8)
        for (set in listOf("1 8","1:2 8,8","2:3 8:9","1:2 1:4294967295"))
            assertThat(receipts(set)).isEmpty()
    }

    @Test fun `read mail expunged outside the application disappears even from an empty inbox`() {
        val header = gateway.messages(account,"INBOX",10).single()
        cache.upsert(account,header.copy(unread=false))
        connectedStore().use { store ->
            val inbox = store.getFolder("INBOX") as IMAPFolder
            inbox.open(Folder.READ_WRITE)
            val m = inbox.getMessageByUID(ids.decode(header.id).uid)
            m.setFlag(Flags.Flag.DELETED,true)
            inbox.expunge(arrayOf(m))
            inbox.close(false)
        }
        val snapshot = gateway.snapshot(account,100)
        assertThat(snapshot.missingLocators).containsExactly(header.id)
        assertThat(snapshot.positionsOnly).isTrue()
        cache.detach(account.ownerId,account.view.id,snapshot.missingLocators)
        assertThat(cache.search(account.ownerId,"中文主题")).isEmpty()
        assertThat(cache.list(account.ownerId)).isEmpty()
        assertThat(cache.indexMissingContacts()).isZero()
        val restored = cache.upsert(account,header)
        assertThat(cache.get(account.ownerId,restored.id).summary).isEqualTo(header)
        assertThat(cache.search(account.ownerId,"中文主题")).hasSize(1)
    }

    @Test fun `separate provider locations with duplicate Message-ID stay separate and survive a move`() {
        val header = gateway.messages(account,"INBOX",10).single()
        val locator = ids.decode(header.id)
        val second = header.copy(id=ids.encode(locator.copy(uid=locator.uid+1)))
        cache.upsertSummaries(account,listOf(header,second))
        val rows = cache.list(account.ownerId)
        assertThat(rows).hasSize(2)
        val original = rows.single { it.summary.id == second.id }.id
        val next = locator.copy(folder="Archive",uid=79)
        cache.relocated(account,second.id,MailMove(next,"Archive",mapOf("Archive" to "archive")))
        cache.upsert(account,second.copy(id=ids.encode(next),folder="Archive"))
        assertThat(cache.get(account.ownerId,original).summary.id).isEqualTo(ids.encode(next))
        assertThat(cache.list(account.ownerId)).hasSize(2)
    }

    @Test fun `a refresh outside Sent keeps archived outgoing mail in its recipient history`() {
        val header = gateway.messages(account,"INBOX",10).single()
        val sent = header.copy(folder="Sent",outgoing=true,from=header.to.first(),to=listOf(header.from),
            id=ids.encode(ids.decode(header.id).copy(folder="Sent")),bcc=listOf(MailAddress("","private@example.test")))
        val entry = cache.upsert(account,sent)
        val target = ids.decode(sent.id).copy(folder="Archive",uid=77)
        val roles = mapOf("Archive" to "archive")
        cache.relocated(account,sent.id,MailMove(target,"Archive",roles))
        cache.upsertSummaries(account,listOf(sent.copy(id=ids.encode(target),folder="Archive",folderRoles=roles,
            outgoing=false,bcc=emptyList())))
        val archived = cache.collectContact(account.ownerId,ConversationKeys.contact(header.from.email),10) { it }.single()
        assertThat(archived.id).isEqualTo(entry.id)
        assertThat(archived.outgoing).isTrue()
        assertThat(archived.summary.bcc).isEqualTo(sent.bcc)
    }

    @Test fun `reading an empty remote archive detaches stale positions without deleting local history`() {
        val mapper = jacksonObjectMapper()
        val repo = AccountRepository(fixtureJdbc,mapper)
        repo.save(account,updating=false)
        val service = MailService(repo,GatewayRegistry(listOf(gateway)),ids,cache)
        val owner = account.ownerId
        val header = service.inbox(owner,account.view.id,"INBOX",10).messages.single()
        val archived = requireNotNull(service.archive(owner,header.id).summary)
        val key = cache.list(owner).single().id
        val labels = LabelService(fixtureJdbc,mapper)
        val label = labels.create(owner,MailLabelInput("保留","#145a46"))
        labels.setMessageLabels(owner,archived.id,listOf(label.id))
        gateway.move(account,ids.decode(archived.id),"INBOX")
        assertThat(service.inbox(owner,account.view.id,"Archive",10).messages).isEmpty()
        assertThat(cache.search(owner,"in:archive")).isEmpty()
        service.inbox(owner,account.view.id,"INBOX",10)
        val restored = cache.list(owner).single()
        assertThat(restored.id).isEqualTo(key)
        assertThat(labels.assignments(owner)[restored.summary.id]).containsExactly(label.id)
        repo.delete(owner,account.view.id)
        assertThat(labels.assignments(owner)).isEmpty()
    }

    @Test fun `legacy location migration is restartable and preserves contacts bodies and saved cursors`() {
        val source = DriverManagerDataSource("jdbc:h2:mem:"+UUID.randomUUID()+";MODE=MySQL;DB_CLOSE_DELAY=-1","sa","")
        ResourceDatabasePopulator(ClassPathResource("schema.sql")).execute(source)
        val jdbc = JdbcTemplate(source)
        val mapper = jacksonObjectMapper()
        val before = MailCache(jdbc,mapper)
        AccountRepository(jdbc,mapper).save(account,updating=false)
        val header = gateway.messages(account,"INBOX",10).single()
        val original = before.upsert(account,header,gateway.detail(account,ids.decode(header.id)))
        val owner = account.ownerId
        val labels = LabelService(jdbc,mapper)
        val tag = labels.create(owner,MailLabelInput("项目","#145a46"))
        jdbc.update("INSERT INTO mail_message_label(owner_id,message_key,label_id,created_at) VALUES(?,?,?,1)",
            owner,header.id,tag.id)
        jdbc.update("INSERT INTO mail_message_triage(owner_id,message_key,pinned,updated_at) VALUES(?,?,TRUE,1)",owner,header.id)
        jdbc.execute("DROP INDEX mail_search_pending")
        jdbc.execute("DROP INDEX mail_body_age")
        jdbc.execute("ALTER TABLE mail_cache DROP COLUMN search_ready")
        jdbc.execute("ALTER TABLE mail_cache DROP COLUMN body_cached_at")
        jdbc.execute("DROP TABLE mail_search_gram")
        jdbc.execute("DROP TABLE mail_search_document")
        jdbc.execute("DROP TABLE mail_membership")
        jdbc.execute("ALTER TABLE mail_cache DROP COLUMN detached")
        jdbc.execute("DROP TABLE mailbox_sync_state")
        jdbc.execute("DROP TABLE mail_move_undo")
        jdbc.execute("ALTER TABLE conversation_preference DROP COLUMN archived_at")
        ResourceDatabasePopulator(ClassPathResource("schema.sql")).execute(source)
        jdbc.execute("ALTER TABLE mailbox_sync_state DROP COLUMN window_min_uid")
        val migrated = MailCache(jdbc,mapper)
        migrated.searchIndex.migrate()
        val stamp = jdbc.queryForObject("SELECT body_cached_at FROM mail_cache",Long::class.java)
        assertThat(stamp).isPositive()
        assertThat(migrated.searchIndex.rebuildBatch()).isEqualTo(1)
        migrated.searchIndex.migrate()
        assertThat(jdbc.queryForObject("SELECT body_cached_at FROM mail_cache",Long::class.java)).isEqualTo(stamp)
        assertThat(migrated.searchIndex.rebuildBatch()).isZero()
        assertThat(migrated.search(owner,"你好")).hasSize(1)
        jdbc.execute("ALTER TABLE mail_rule DROP COLUMN match_body")
        jdbc.execute("ALTER TABLE mail_rule DROP COLUMN action_trash")
        jdbc.update("""INSERT INTO mail_rule(id,owner_id,name,enabled,match_from,match_subject,match_has_attachment,
            action_mark_read,action_archive,action_spam,created_at) VALUES('legacy',?,'legacy',TRUE,'','中文',FALSE,TRUE,FALSE,FALSE,1)""",owner)
        val repo = AccountRepository(jdbc,mapper)
        val mail = MailService(repo,GatewayRegistry(listOf(gateway)),ids,migrated)
        repeat(2) {
            val rules = MailRuleService(jdbc,mapper,mail,labels,migrated,repo,MailboxLocks())
            val rule = rules.list(owner).single()
            assertThat(rule.actionMarkRead).isTrue()
            assertThat(rule.matchBody).isEmpty()
            assertThat(rule.actionTrash).isFalse()
            assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM mail_rule_job",Int::class.java)).isZero()
        }
        val cursor = InboxPosition(10,28)
        migrated.locations.save(account,FolderCheckpoint("INBOX",cursor,123,firstUid=5))
        migrated.locations.save(account,FolderCheckpoint("INBOX",InboxPosition(10,22)))
        assertThat(migrated.locations.checkpoint(account,"INBOX")?.firstUid).isEqualTo(5)
        val restarted = MailCache(jdbc,mapper)
        restarted.locations.save(account,FolderCheckpoint("INBOX",InboxPosition(10,300),firstUid=200))
        assertThat(restarted.locations.position(account)).isEqualTo(cursor)
        assertThat(restarted.locations.position(StoredAccount(account.ownerId,account.view.copy(updatedAt=1),account.encryptedSecret))).isNull()
        assertThat(restarted.get(account.ownerId,original.id).detail?.bodyHtml).contains("MailIsle")
        assertThat(restarted.cachedInbox(account.ownerId,setOf(account.view.id),null,"INBOX",10).single().id).isEqualTo(header.id)
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM mail_membership",Int::class.java)).isEqualTo(1)
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM mail_contact",Int::class.java)).isEqualTo(1)
        val next = ids.decode(header.id).copy(folder="Archive",uid=30)
        restarted.relocated(account,header.id,MailMove(next,"Archive",mapOf("Archive" to "archive")))
        assertThat(restarted.search(owner,"in:archive 中文")).hasSize(1)
        val movedId = ids.encode(next)
        assertThat(labels.assignments(owner)[movedId]).containsExactly(tag.id)
        assertThat(labels.messagesForLabel(owner,tag.id).single().id).isEqualTo(movedId)
        val triage = MessageTriageService(jdbc)
        assertThat(triage.state(owner).pinnedIds).containsExactly(movedId)
        restarted.purge(owner,account.view.id,movedId)
        assertThat(labels.assignments(owner)).isEmpty()
        assertThat(triage.state(owner).pinnedIds).isEmpty()
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM mail_membership",Int::class.java)).isZero()
    }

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
    @Test fun `persisted IMAP state drives CHANGEDSINCE and QRESYNC VANISHED without republishing the full window`() {
        connectedStore().use { it.getFolder("Sent").create(Folder.HOLDS_MESSAGES) }
        val repo = AccountRepository(fixtureJdbc,jacksonObjectMapper())
        repo.save(account,updating=false)
        for (quick in listOf(false,true)) {
            val mod = java.util.concurrent.atomic.AtomicLong(1)
            IncorrectBodySizeProxy(server.imap.port,modSeq=mod,qresync=quick).use { proxy ->
                val current = StoredAccount(account.ownerId,account.view.copy(imap=account.view.imap.copy(port=proxy.port)),
                    account.encryptedSecret)
                val first = gateway.snapshot(current,100)
                cache.upsertSummaries(current,first.messages)
                first.checkpoints.forEach { cache.locations.save(current,it) }
                val original = first.messages.first()
                val locator = ids.decode(original.id)
                if (quick) proxy.vanished = locator.uid else gateway.setSeen(current,locator,true)
                mod.incrementAndGet()
                val result = gateway.syncPage(current,100) {}
                assertThat(proxy.deltaCommands.get()).isPositive()
                if (quick) assertThat(result.missingLocators).containsExactly(original.id)
                else assertThat(result.messages.single().unread).isFalse()
            }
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
    @Test fun `sync after a disconnect fills a gap larger than the visible IMAP window`() {
        AccountRepository(fixtureJdbc,jacksonObjectMapper()).save(account,updating=false)
        fun sync() {
            val page = gateway.syncPage(account,2) { cache.upsertSummaries(account,it) }
            page.checkpoints.forEach { cache.locations.save(account,it) }
        }
        sync()
        val start = requireNotNull(cache.locations.position(account))
        repeat(5) { deliverTo("gap-"+it) }
        sync()
        assertThat(cache.list(account.ownerId)).hasSize(6)
        assertThat(requireNotNull(cache.locations.position(account)).nextUid).isGreaterThan(start.nextUid)
        sync()
        assertThat(cache.list(account.ownerId)).hasSize(6)
    }

    @Test fun `offline worker syncs persisted mailboxes without a long poll and supports disabling`() {
        val accounts = AccountRepository(fixtureJdbc,jacksonObjectMapper())
        accounts.save(account,updating=false)
        val registry = GatewayRegistry(listOf(gateway))
        val service = ConversationService(accounts,registry,cache,MailService(accounts,registry,ids,cache))
        val route = GmailMailRoute(fixtureProperties)
        val disabled = MailPushWatcher(accounts,gateway,service,route,fixtureProperties.copy(backgroundSyncSeconds=0))
        val enabled = MailPushWatcher(accounts,gateway,service,route,fixtureProperties)
        try {
            disabled.syncOwners()
            assertThat(service.syncStatus(account.ownerId).syncing).isFalse()
            enabled.syncOwners()
            val end = System.nanoTime() + java.util.concurrent.TimeUnit.SECONDS.toNanos(5)
            while (service.syncStatus(account.ownerId).syncing && System.nanoTime() < end) Thread.sleep(20)
            assertThat(service.syncStatus(account.ownerId).failures).isEmpty()
            assertThat(cache.list(account.ownerId)).hasSize(1)
            assertThat(cache.locations.position(account)).isNotNull()
        } finally {
            enabled.close()
            disabled.close()
            service.stopSyncWorkers()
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

    @Test fun `search index isolates owners, migrates legacy grams, handles overflow, and skips flag-only reindex`() {
        val mapper = jacksonObjectMapper()
        val cache = MailCache(fixtureJdbc,mapper)
        val repo = AccountRepository(fixtureJdbc,mapper)
        repo.save(account,updating=false)
        val secondView = account.view.copy(id="account-b",email="other@example.test")
        val secondAccount = StoredAccount("owner-b",secondView,account.encryptedSecret)
        repo.save(secondAccount,updating=false)

        // Owner isolation: identical query text hashes into distinct owner-scoped 32-bit buckets outside legacy 0..2047.
        val gramsA = cache.searchIndex.grams(account.ownerId,"报销发票")
        val gramsB = cache.searchIndex.grams(secondAccount.ownerId,"报销发票")
        assertThat(gramsA).isNotEmpty()
        assertThat(gramsA).doesNotContainAnyElementsOf(gramsB)
        assertThat(gramsA).allMatch { it !in -2048..2047 }

        // Flag-only update should keep search_ready=TRUE; subject change should invalidate it.
        val summary = MessageSummary(
            ids.encode(MessageLocator(account.view.id,"INBOX",1,10)),
            account.view.id,account.view.name,account.view.email,"INBOX",
            "季度报销审批",MailAddress("Alice","alice@example.test"),1_000_000L,true,
            listOf(MailAddress("Bob","bob@example.test")),emptyList(),"<m-idx-1@example.test>",null,
        )
        val row = cache.upsert(account,summary)
        assertThat(cache.searchIndex.rebuildBatch()).isEqualTo(1)
        assertThat(fixtureJdbc.queryForObject("SELECT search_ready FROM mail_cache WHERE id=?",Boolean::class.java,row.id)).isTrue()

        cache.upsertSummaries(account,listOf(summary.copy(unread=false,starred=true)))
        assertThat(fixtureJdbc.queryForObject("SELECT search_ready FROM mail_cache WHERE id=?",Boolean::class.java,row.id)).isTrue()

        cache.upsertSummaries(account,listOf(summary.copy(unread=false,starred=true,subject="季度报销审批-补充")))
        assertThat(fixtureJdbc.queryForObject("SELECT search_ready FROM mail_cache WHERE id=?",Boolean::class.java,row.id)).isFalse()
        assertThat(cache.searchIndex.rebuildBatch()).isEqualTo(1)

        // Legacy 11-bit grams (0..2047) trigger automatic index rebuild on migrate().
        val docId = fixtureJdbc.queryForObject("SELECT doc_id FROM mail_search_document WHERE cache_id=?",Long::class.java,row.id)!!
        fixtureJdbc.update("DELETE FROM mail_search_gram WHERE doc_id=?",docId)
        fixtureJdbc.update("INSERT INTO mail_search_gram(gram,doc_id) VALUES(42,?)",docId)
        cache.searchIndex.migrate()
        assertThat(fixtureJdbc.queryForObject("SELECT search_ready FROM mail_cache WHERE id=?",Boolean::class.java,row.id)).isFalse()
        assertThat(cache.searchIndex.rebuildBatch()).isEqualTo(1)
        assertThat(fixtureJdbc.queryForObject("SELECT COUNT(*) FROM mail_search_gram WHERE gram BETWEEN 0 AND 2047",Int::class.java)).isZero()
        assertThat(cache.search(account.ownerId,"补充")).hasSize(1)

        // Overflow document (>4096 distinct bigrams) stores 1 sentinel row and still matches a tail term.
        val hugeBody = buildString {
            for (c in 0x4e00 until 0x4e00 + 4200) {
                append(c.toChar())
                append((c + 1).toChar())
                append(' ')
            }
            append("tailneedle")
        }
        val hugeSummary = summary.copy(
            id=ids.encode(MessageLocator(account.view.id,"INBOX",1,11)),
            subject="超长正文",
            messageId="<m-idx-2@example.test>",
            receivedAt=2_000_000L,
        )
        val hugeRow = cache.upsert(account,hugeSummary,MessageDetail(hugeSummary,hugeSummary.to,emptyList(),hugeBody,null,emptyList(),hugeSummary.messageId,MAIL_CONTENT_VERSION))
        assertThat(cache.searchIndex.rebuildBatch()).isEqualTo(1)
        val hugeDocId = fixtureJdbc.queryForObject("SELECT doc_id FROM mail_search_document WHERE cache_id=?",Long::class.java,hugeRow.id)!!
        assertThat(fixtureJdbc.queryForObject("SELECT COUNT(*) FROM mail_search_gram WHERE doc_id=?",Int::class.java,hugeDocId)).isEqualTo(1)
        assertThat(cache.search(account.ownerId,"tailneedle").map { it.id }).containsExactly(hugeSummary.id)
        assertThat(cache.search(secondAccount.ownerId,"tailneedle")).isEmpty()
    }

    @Test fun `rule-driven archive moves do not leave orphaned undo receipts`() {
        val mapper = jacksonObjectMapper()
        val cache = MailCache(fixtureJdbc,mapper)
        val repo = AccountRepository(fixtureJdbc,mapper)
        repo.save(account,updating=false)
        connectedStore().use { store ->
            val inbox = store.getFolder("INBOX")
            inbox.open(Folder.READ_WRITE)
            val msg = MimeMessage(Session.getInstance(Properties())).apply {
                setFrom("billing@example.test"); setSubject("每月账单通知"); setText("invoice"); saveChanges()
            }
            inbox.appendMessages(arrayOf(msg))
            inbox.close(false)
        }
        val header = gateway.messages(account,"INBOX",10).single { it.subject == "每月账单通知" }
        cache.upsert(account,header)
        val mail = MailService(repo,GatewayRegistry(listOf(gateway)),ids,cache)
        val labels = LabelService(fixtureJdbc,mapper)
        val rules = MailRuleService(fixtureJdbc,mapper,mail,labels,cache,repo,MailboxLocks())
        rules.create(account.ownerId,MailRuleInput(name="自动归档账单",matchSubject="账单",actionArchive=true))

        val result = rules.runAgainstRecent(account.ownerId)
        assertThat(result.applied).isEqualTo(1)
        assertThat(gateway.messages(account,"Archive",10).map { it.subject }).contains("每月账单通知")
        assertThat(fixtureJdbc.queryForObject("SELECT COUNT(*) FROM mail_move_undo",Int::class.java)).isZero()
    }

    @Test fun `inbox unread search returns older unread mail, excludes pending rule jobs, and hydrates snippets`() {
        val mapper = jacksonObjectMapper()
        val cache = MailCache(fixtureJdbc,mapper)
        val repo = AccountRepository(fixtureJdbc,mapper)
        repo.save(account,updating=false)

        val olderUnread = MessageSummary(
            ids.encode(MessageLocator(account.view.id,"INBOX",1,100)),
            account.view.id,account.view.name,account.view.email,"INBOX",
            "历史未读邮件",MailAddress("Alice","alice@example.test"),1_000_000L,true,
            listOf(MailAddress("Bob","bob@example.test")),emptyList(),"<older-unread@example.test>",null,
        )
        cache.upsert(account,olderUnread,MessageDetail(olderUnread,olderUnread.to,emptyList(),"这是一封较早的未读正文预览",null,emptyList(),olderUnread.messageId,MAIL_CONTENT_VERSION))
        val pendingUnread = olderUnread.copy(
            id=ids.encode(MessageLocator(account.view.id,"INBOX",1,101)),
            subject="规则待处理未读",
            messageId="<pending-unread@example.test>",
            receivedAt=1_500_000L,
        )
        val pendingRow = cache.upsert(account,pendingUnread)
        fixtureJdbc.update(
            "INSERT INTO mail_rule_job(cache_id,owner_id,account_id,account_version,queued_at,notify_new) VALUES(?,?,?,?,?,TRUE)",
            pendingRow.id,account.ownerId,account.view.id,account.view.updatedAt,System.currentTimeMillis(),
        )
        val newerRead = (1..55).map { i ->
            olderUnread.copy(
                id=ids.encode(MessageLocator(account.view.id,"INBOX",1,200L + i)),
                subject="已读邮件 $i",
                messageId="<read-$i@example.test>",
                receivedAt=2_000_000L + i * 1000L,
                unread=false,
            )
        }
        cache.upsertSummaries(account,newerRead)

        // Top 50 inbox contains only read messages, while search(in:inbox, unreadOnly=true) returns the older unread with snippet.
        val page50 = cache.cachedInbox(account.ownerId,setOf(account.view.id),account.view.id,"INBOX",50)
        assertThat(page50).hasSize(50)
        assertThat(page50.none { it.unread }).isTrue()

        val unread = cache.search(account.ownerId,"in:inbox",account.view.id,unreadOnly=true,limit=100)
        assertThat(unread.map { it.id }).containsExactly(olderUnread.id)
        assertThat(unread.single().snippet).contains("较早的未读正文预览")
    }

    @Test fun `stale UIDVALIDITY detaches expired folder generation and folder sync refreshes valid IDs`() {
        val repository = AccountRepository(fixtureJdbc,jacksonObjectMapper())
        repository.save(account,updating=false)
        val mail = MailService(repository,GatewayRegistry(listOf(gateway)),ids,cache)
        connectedStore().use { store -> store.getFolder("Trash").create(Folder.HOLDS_MESSAGES) }

        val live = gateway.messages(account,"INBOX",10).single()
        val liveLocator = ids.decode(live.id)
        val staleId = ids.encode(liveLocator.copy(uidValidity=liveLocator.uidValidity + 99))
        cache.upsert(account,live.copy(id=staleId,subject="过期标识邮件"))

        assertThat(cache.search(account.ownerId,"过期标识",account.view.id)).hasSize(1)

        assertThatThrownBy { mail.trash(account.ownerId,staleId) }
            .isInstanceOf(RemoteMessageMissing::class.java)
            .hasMessageContaining("标识已变化")

        // The expired UIDVALIDITY generation is detached so search no longer returns dead IDs.
        assertThat(cache.search(account.ownerId,"过期标识",account.view.id)).isEmpty()

        // Syncing the folder restores the live message ID so trash succeeds.
        val synced = mail.inbox(account.ownerId,account.view.id,"INBOX",20)
        assertThat(synced.failures).isEmpty()
        assertThat(synced.messages.map { it.id }).contains(live.id)
        mail.trash(account.ownerId,live.id)
    }

}
