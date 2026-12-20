package ac.answer.mailisle

import com.fasterxml.jackson.core.type.TypeReference
import com.fasterxml.jackson.databind.ObjectMapper
import org.assertj.core.api.Assertions.assertThat
import org.assertj.core.api.Assertions.assertThatThrownBy
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test
import org.mockito.Mockito.clearInvocations
import org.mockito.Mockito.mock
import org.mockito.Mockito.mockingDetails
import org.mockito.Mockito.never
import org.mockito.Mockito.spy
import org.mockito.Mockito.verify
import org.mockito.Mockito.`when`
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.boot.test.context.TestConfiguration
import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.Import
import org.springframework.context.annotation.Primary
import org.springframework.core.io.ClassPathResource
import org.springframework.http.MediaType
import org.springframework.http.HttpMethod
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.core.RowMapper
import org.springframework.jdbc.datasource.DriverManagerDataSource
import org.springframework.jdbc.datasource.init.ResourceDatabasePopulator
import org.springframework.jdbc.support.JdbcTransactionManager
import org.springframework.mock.web.MockMultipartFile
import org.springframework.test.context.DynamicPropertyRegistry
import org.springframework.test.context.DynamicPropertySource
import org.springframework.test.web.servlet.MockMvc
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.*
import org.springframework.test.web.servlet.result.MockMvcResultMatchers.content
import org.springframework.test.web.servlet.result.MockMvcResultMatchers.header
import org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath
import org.springframework.test.web.servlet.result.MockMvcResultMatchers.status
import org.springframework.test.web.servlet.setup.MockMvcBuilders
import org.springframework.transaction.support.TransactionTemplate
import java.nio.file.Files
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

@SpringBootTest
@AutoConfigureMockMvc
@Import(ApiIntegrationTest.Fixtures::class)
class ApiIntegrationTest {
    companion object {
        private val directory = Files.createTempDirectory("mailisle-api-test-")
        @JvmStatic @DynamicPropertySource fun properties(registry: DynamicPropertyRegistry) {
            registry.add("mailisle.data-directory") { directory.toString() }
            registry.add("spring.datasource.url") { "jdbc:h2:mem:mailisle_api;MODE=MySQL;DB_CLOSE_DELAY=-1" }
            registry.add("mailisle.allowed-mail-hosts") { "localhost,imap.gmail.com,smtp.gmail.com" }
            registry.add("mailisle.allow-private-mail-hosts") { "true" }
            registry.add("mailisle.allow-insecure-mail") { "true" }
            registry.add("mailisle.oauth.google.client-id") { "test-client" }
            registry.add("mailisle.oauth.google.client-secret") { "test-client-secret" }
            registry.add("mailisle.oauth.google.redirect-uri") { "http://127.0.0.1:8086/api/v1/oauth/callback/google" }
        }
    }
    @TestConfiguration class Fixtures {
        @Bean fun fakeMail() = FakeMail()
        @Bean @Primary fun testRegistry(fake: FakeMail) = GatewayRegistry(listOf(fake))
        @Bean @Primary fun fakeOAuthRemote() = FakeOAuthRemote()
    }
    class FakeOAuthRemote : OAuthRemote {
        var calls = 0
        var lastFields = emptyMap<String,String>()
        override fun token(provider: OAuthProvider, fields: Map<String,String>): OAuthTokens {
            synchronized(this) { calls++; lastFields=fields }
            return OAuthTokens("test-access-$calls","test-refresh-$calls",3600,"https://mail.google.com/")
        }
    }
    class FakeMail : MailGateway {
        override val protocol = MailProtocol.IMAP_SMTP
        var sendCount = 0
        var ambiguous = false
        var failAccount: String? = null
        val starredAccounts=ConcurrentHashMap.newKeySet<String>()
        val seenAccounts=ConcurrentHashMap.newKeySet<String>()
        val trashedAccounts=ConcurrentHashMap.newKeySet<String>()
        var failMutation=false
        var missingRemote=false
        var missingLocators=emptySet<String>()
        var beforeSnapshotReturn: ((StoredAccount) -> Unit)? = null
        var afterInboxPublish: ((StoredAccount) -> Unit)? = null
        override fun check(account: StoredAccount) {}
        override fun snapshot(account: StoredAccount,limit: Int) = super.snapshot(account,limit).copy(missingLocators=missingLocators)
        override fun snapshot(account: StoredAccount,limit: Int,publish: (List<MessageSummary>) -> Unit): MailboxSnapshot {
            val result = snapshot(account,limit)
            publish(result.messages)
            afterInboxPublish?.invoke(account)
            return result
        }
        override fun folders(account: StoredAccount) = listOf(FolderView("INBOX","INBOX"))
        override fun messages(account: StoredAccount,folder: String,limit: Int): List<MessageSummary> {
            if (account.view.id == failAccount) throw ApiException(422,"邮箱授权失败")
            if (account.view.id in trashedAccounts && folder == "INBOX") return emptyList()
            val result=listOf(MessageSummary(MessageIds(com.fasterxml.jackson.module.kotlin.jacksonObjectMapper()).encode(MessageLocator(account.view.id,folder,1,1)),account.view.id,account.view.name,account.view.email,folder,"协议测试",MailAddress("测试","sender@example.test"),123456,account.view.id !in seenAccounts,
                to=listOf(MailAddress("",account.view.email)),messageId="<incoming@example.test>",starred=account.view.id in starredAccounts))
            beforeSnapshotReturn?.invoke(account)
            return result
        }
        override fun detail(account: StoredAccount,locator: MessageLocator): MessageDetail = throw ApiException(404,"not found")
        override fun attachment(account: StoredAccount,locator: MessageLocator,part: String): AttachmentDownload = throw ApiException(404,"not found")
        override fun setSeen(account: StoredAccount,locator: MessageLocator,seen: Boolean) {
            if (missingRemote) throw RemoteMessageMissing()
            if (failMutation || account.view.id == failAccount) throw ApiException(502,"operation failed")
            if (seen) seenAccounts.add(account.view.id) else seenAccounts.remove(account.view.id)
        }
        override fun setStarred(account: StoredAccount,locator: MessageLocator,starred: Boolean) {
            if (failMutation) throw ApiException(502,"operation failed")
            if (starred) starredAccounts.add(account.view.id) else starredAccounts.remove(account.view.id)
        }
        override fun trash(account: StoredAccount,locator: MessageLocator) {
            if (failMutation) throw ApiException(502,"operation failed")
            trashedAccounts.add(account.view.id)
        }
        override fun permanentlyDelete(account: StoredAccount,locator: MessageLocator) {
            if (failMutation) throw ApiException(502,"operation failed")
            if (locator.folder != "Trash") throw ApiException(409,"只能永久删除垃圾箱中的邮件")
        }
        override fun send(account: StoredAccount,input: SendInput,attachments: List<OutboundAttachment>): TransportSendResult {
            sendCount++
            if(ambiguous) throw ApiException(502,"发信结果待确认")
            return TransportSendResult("<test-message@example.test>",false)
        }
    }
    @Autowired lateinit var mvc: MockMvc
    @Autowired lateinit var mapper: ObjectMapper
    @Autowired lateinit var jdbc: JdbcTemplate
    @Autowired lateinit var fake: FakeMail
    @Autowired lateinit var remote: FakeOAuthRemote
    @Autowired lateinit var accountRepository: AccountRepository
    @Autowired lateinit var tokenStore: OAuthTokenStore
    @Autowired lateinit var oauthService: OAuthService
    @Autowired lateinit var cache: MailCache
    @Autowired lateinit var conversations: ConversationService
    private lateinit var token: String

    @BeforeEach fun initialize() {
        listOf("oauth_flow","oauth_grant","mail_cache","send_attempt","mail_account","app_session","app_owner").forEach { jdbc.update("DELETE FROM $it") }
        fake.sendCount=0;fake.ambiguous=false;fake.failAccount=null;fake.starredAccounts.clear();fake.seenAccounts.clear();fake.trashedAccounts.clear();fake.failMutation=false;fake.beforeSnapshotReturn=null
        remote.calls=0;remote.lastFields=emptyMap();fake.missingRemote=false;fake.missingLocators=emptySet();fake.afterInboxPublish=null
        val body=mapOf("username" to "tester","password" to "test-password-long","setupToken" to Files.readString(directory.resolve("setup-token")))
        val response=mvc.perform(post("/api/v1/auth/setup").contentType(MediaType.APPLICATION_JSON).content(mapper.writeValueAsString(body))).andExpect(status().isOk).andReturn()
        token=mapper.readTree(response.response.contentAsString)["data"]["token"].asText()
    }
    @Test fun `setup requires at least six password characters`() {
        jdbc.update("DELETE FROM app_session")
        jdbc.update("DELETE FROM app_owner")
        fun setup(password: String) = mvc.perform(post("/api/v1/auth/setup")
            .contentType(MediaType.APPLICATION_JSON)
            .content(mapper.writeValueAsString(mapOf("username" to "tester", "password" to password,
                "setupToken" to Files.readString(directory.resolve("setup-token"))))))

        setup("abcde").andExpect(status().isBadRequest)
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM app_owner", Long::class.java)).isZero()
        setup("abcdef").andExpect(status().isOk)
        mvc.perform(post("/api/v1/auth/login").contentType(MediaType.APPLICATION_JSON)
            .content(mapper.writeValueAsString(mapOf("username" to "tester", "password" to "abcdef"))))
            .andExpect(status().isOk)
    }

    @Test fun `rotating client addresses cannot bypass login failure limits for one username`() {
        fun login(username: String, password: String, address: String) = mvc.perform(post("/api/v1/auth/login")
            .with { it.remoteAddr = address; it }
            .contentType(MediaType.APPLICATION_JSON)
            .content(mapper.writeValueAsString(mapOf("username" to username, "password" to password))))

        repeat(20) { login("rotation-target", "wrong-password", "198.51.100.$it").andExpect(status().isUnauthorized) }
        login("Rotation-Target ", "wrong-password", "198.51.100.200").andExpect(status().isTooManyRequests)
        // Another username keeps its own budget.
        login("tester", "test-password-long", "198.51.100.201").andExpect(status().isOk)
    }

    private fun add(email:String="alice@example.test"):String {
        val body=mapOf("name" to "个人","email" to email,"imap" to mapOf("host" to "localhost","port" to 1143,"security" to "NONE"),
            "smtp" to mapOf("host" to "localhost","port" to 1025,"security" to "NONE"),"username" to email,"secret" to "private-mail-secret")
        val response=mvc.perform(post("/api/v1/accounts").header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON).content(mapper.writeValueAsString(body)))
            .andExpect(status().isCreated).andReturn()
        assertThat(response.response.contentAsString).doesNotContain("private-mail-secret","secretCipher","encryptedSecret")
        return mapper.readTree(response.response.contentAsString)["data"]["id"].asText()
    }
    private fun sendBody(accountId:String,id:String=UUID.randomUUID().toString())=mapOf("requestId" to id,"accountId" to accountId,"from" to "alice@example.test",
        "to" to listOf("receiver@example.test"),"subject" to "test","bodyText" to "body")

    @Test fun `devices share draft files and stale drafts cannot overwrite or send a newer version`() {
        val account = add()
        val second = mapper.readTree(mvc.perform(post("/api/v1/auth/login").contentType(MediaType.APPLICATION_JSON)
            .content("""{"username":"tester","password":"test-password-long"}""")).andExpect(status().isOk)
            .andReturn().response.contentAsString)["data"]["token"].asText()
        val id = UUID.randomUUID().toString()
        val path = "/api/v1/drafts/$id"
        val first = UUID.randomUUID().toString()
        val latest = UUID.randomUUID().toString()
        val content = DraftContent(account,"alice@example.test","receiver@example.test",subject="测试草稿",bodyText="手机")
        val create = DraftWrite("draft",first,content=content,fileIds=listOf("test-file"))
        val bytes = byteArrayOf(1,0,-2,10)
        fun saveOriginal(input: DraftWrite = create) = mvc.perform(multipart(HttpMethod.PUT,path)
            .file(MockMultipartFile("message","",MediaType.APPLICATION_JSON_VALUE,mapper.writeValueAsBytes(input)))
            .file(MockMultipartFile("attachments","草稿附件.txt",MediaType.APPLICATION_OCTET_STREAM_VALUE,bytes))
            .header("Authorization","Bearer $token")).andExpect(status().isOk)
        saveOriginal()
        saveOriginal(create.copy(content=content.copy(subject="重试请求的主题",bodyText="重试请求的正文")))
            .andExpect(jsonPath("$.data.subject").value("测试草稿"))
            .andExpect(jsonPath("$.data.preview").value("手机"))
        mvc.perform(get("/api/v1/drafts")).andExpect(status().isUnauthorized)
        fun listDrafts() = get("/api/v1/drafts").header("Authorization","Bearer $second")
        val draftTag = requireNotNull(mvc.perform(listDrafts()).andExpect(status().isOk).andReturn().response.getHeader("ETag"))
        assertThat(draftTag).startsWith("W/\"mailisle-drafts-")
        mvc.perform(listDrafts().header("If-None-Match",draftTag)).andExpect(status().isNotModified)
            .andExpect(header().string("Cache-Control","no-store")).andExpect(content().bytes(byteArrayOf()))
        mvc.perform(get("/api/v1/drafts").header("If-None-Match",draftTag)).andExpect(status().isUnauthorized)
        val view = mapper.readTree(mvc.perform(get(path).header("Authorization","Bearer $second")).andExpect(status().isOk)
            .andReturn().response.contentAsString)["data"]
        assertThat(view["content"]["bodyText"].asText()).isEqualTo("手机")
        assertThat(view["files"][0]["name"].asText()).isEqualTo("草稿附件.txt")
        assertThat(view["files"][0].path("sha256").asText()).isEqualTo(sha256(bytes))
        assertThat(view["fileRevalidation"].asBoolean()).isTrue()
        val updated = create.copy(revision=latest,expectedRevision=first,content=content.copy(bodyText="手机和电脑"),reuseFiles=true)
        fun save(input: DraftWrite) = mvc.perform(put(path).header("Authorization","Bearer $second")
            .contentType(MediaType.APPLICATION_JSON).content(mapper.writeValueAsBytes(input)))
        save(updated).andExpect(status().isOk)
        mvc.perform(get(path).header("Authorization","Bearer $second")).andExpect(status().isOk)
            .andExpect(jsonPath("$.data.files[0].sha256").value(sha256(bytes)))
        mvc.perform(listDrafts().header("If-None-Match",draftTag)).andExpect(status().isOk)
            .andExpect(jsonPath("$.data.drafts[0].preview").value("手机和电脑"))
        save(updated.copy(revision=UUID.randomUUID().toString())).andExpect(status().isConflict)
        mvc.perform(get("/api/v1/drafts").param("slot","draft").header("Authorization","Bearer $token"))
            .andExpect(status().isOk).andExpect(jsonPath("$.data.drafts[0].preview").value("手机和电脑"))
        mvc.perform(get("$path/files/test-file").param("revision",first).header("Authorization","Bearer $token"))
            .andExpect(status().isNotFound)
        val downloaded = mvc.perform(get("$path/files/test-file").param("revision",latest).header("Authorization","Bearer $token"))
            .andExpect(status().isOk).andReturn().response
        assertThat(downloaded.contentAsByteArray).isEqualTo(bytes)
        val tag = "W/\"mailisle-draft-file-${sha256(bytes)}\""
        assertThat(downloaded.getHeader("ETag")).isEqualTo(tag)
        mvc.perform(get("$path/files/test-file").param("revision",latest).header("Authorization","Bearer $second")
            .header("If-None-Match",tag)).andExpect(status().isNotModified).andExpect(content().bytes(byteArrayOf()))
        mvc.perform(get("$path/files/test-file").param("revision",first).header("Authorization","Bearer $token")
            .header("If-None-Match",tag)).andExpect(status().isNotFound)
        fun send(revision: String) = mvc.perform(post("/api/v1/send").header("Authorization","Bearer $second")
            .contentType(MediaType.APPLICATION_JSON).content(mapper.writeValueAsBytes(sendBody(account,revision) + ("draftId" to id))))
        send(first).andExpect(status().isConflict)
        assertThat(fake.sendCount).isZero()
        send(latest).andExpect(status().isOk)
        send(latest).andExpect(status().isOk)
        assertThat(fake.sendCount).isEqualTo(1)
        mvc.perform(get(path).header("Authorization","Bearer $token")).andExpect(status().isNotFound)
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM mail_draft_file",Long::class.java)).isZero()
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM mail_draft WHERE list_preview IS NOT NULL",Long::class.java)).isZero()
        save(updated.copy(revision=UUID.randomUUID().toString(),expectedRevision=latest)).andExpect(status().isConflict)
    }

    @Test fun `mailbox lists and selection do not load encrypted credentials`() {
        val accountId = add()
        val ownerId = jdbc.queryForObject("SELECT id FROM app_owner",String::class.java)!!
        val expected = accountRepository.get(ownerId,accountId).view
        val trackedJdbc = spy(JdbcTemplate(requireNotNull(jdbc.dataSource)))
        val repository = AccountRepository(trackedJdbc,mapper)

        assertThat(repository.list(ownerId)).containsExactly(expected)
        assertThat(repository.name(ownerId,accountId)).isEqualTo(expected.name)

        val accountQueries = mockingDetails(trackedJdbc).invocations.filter {
            it.method.name == "query" && it.method.parameterTypes.getOrNull(1) == RowMapper::class.java
        }.map { it.arguments[0] as String }
        assertThat(accountQueries).hasSize(2).allSatisfy { sql ->
            assertThat(sql).contains("FROM mail_account WHERE owner_id=?").doesNotContain("*","secret_cipher")
        }
        assertThat(accountQueries.last()).startsWith("SELECT name FROM mail_account")
        assertThatThrownBy { repository.name(UUID.randomUUID().toString(),accountId) }
            .isInstanceOfSatisfying(ApiException::class.java) { assertThat(it.status).isEqualTo(404) }
    }

    @Test fun `account list validation checks authentication and returns changed settings`() {
        val id = add()
        val path = "/api/v1/accounts"
        fun list() = get(path).header("Authorization","Bearer $token")
        val initial = mvc.perform(list()).andExpect(status().isOk).andReturn().response
        val tag = requireNotNull(initial.getHeader("ETag"))
        assertThat(tag).startsWith("W/\"mailisle-accounts-")
        mvc.perform(list().header("If-None-Match",tag)).andExpect(status().isNotModified)
            .andExpect(header().string("Cache-Control","no-store")).andExpect(content().bytes(byteArrayOf()))
        mvc.perform(get(path).header("If-None-Match",tag)).andExpect(status().isUnauthorized)

        jdbc.update("UPDATE mail_account SET name=? WHERE id=?","Updated mailbox",id)
        mvc.perform(list().header("If-None-Match",tag)).andExpect(status().isOk)
            .andExpect(jsonPath("$.data[0].name").value("Updated mailbox"))
    }

    @Test fun `draft saves verify account ownership without loading credentials`() {
        val accountId = add()
        val ownerId = jdbc.queryForObject("SELECT id FROM app_owner",String::class.java)!!
        val trackedJdbc = spy(JdbcTemplate(requireNotNull(jdbc.dataSource)))
        val service = DraftService(jdbc,mapper,AccountRepository(trackedJdbc,mapper))
        val input = DraftWrite("draft",UUID.randomUUID().toString(),content=DraftContent(accountId,bodyText="草稿正文"))

        assertThat(service.save(ownerId,UUID.randomUUID().toString(),input,emptyList()).accountId).isEqualTo(accountId)
        val accountQueries = mockingDetails(trackedJdbc).invocations
            .mapNotNull { it.arguments.firstOrNull() as? String }
            .filter { it.contains("FROM mail_account") }.distinct()
        assertThat(accountQueries).containsExactly("SELECT EXISTS(SELECT 1 FROM mail_account WHERE owner_id=? AND id=?)")

        assertThatThrownBy { service.save(UUID.randomUUID().toString(),UUID.randomUUID().toString(),
            input.copy(revision=UUID.randomUUID().toString()),emptyList()) }
            .isInstanceOfSatisfying(ApiException::class.java) { assertThat(it.status).isEqualTo(404) }
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM mail_draft",Long::class.java)).isEqualTo(1)
    }

    @Test fun `draft list reads stored previews and falls back for older revisions`() {
        val account = add()
        val ownerId = jdbc.queryForObject("SELECT id FROM app_owner",String::class.java)!!
        val first = UUID.randomUUID().toString()
        val old = UUID.randomUUID().toString()
        val content = DraftContent(account,toText="receiver@example.test",subject="新草稿",bodyText="  " + "长".repeat(100_000))
        val initial = DraftWrite("draft",UUID.randomUUID().toString(),content=content)
        val service = DraftService(jdbc,mapper,accountRepository)
        service.save(ownerId,first,initial,emptyList())
        val oldContent = content.copy(subject="旧草稿",bodyText="  旧正文  ")
        jdbc.update("INSERT INTO mail_draft(id,owner_id,account_id,slot,revision,payload,updated_at) VALUES(?,?,?,?,?,?,?)",
            old,ownerId,account,"draft",UUID.randomUUID().toString(),mapper.writeValueAsString(oldContent),1L)
        val trackingMapper = spy(mapper.copy())
        val trackingJdbc = spy(JdbcTemplate(requireNotNull(jdbc.dataSource)))
        val reader = DraftService(trackingJdbc,trackingMapper,accountRepository)
        fun bodyReads() = mockingDetails(trackingMapper).invocations.count {
            it.method.name == "readValue" && it.arguments.getOrNull(1) == DraftContent::class.java
        }

        val retry = reader.save(ownerId,first,initial.copy(content=oldContent),emptyList())
        assertThat(retry.preview).isEqualTo("长".repeat(100))
        assertThat(retry.subject).isEqualTo(content.subject)
        assertThat(bodyReads()).isZero()

        val previews = reader.list(ownerId,"draft")
        assertThat(previews.map { it.preview }).containsExactly("长".repeat(100),"旧正文")
        assertThat(bodyReads()).isEqualTo(1)
        clearInvocations(trackingJdbc)
        val opened = reader.get(ownerId,first)
        assertThat(opened.content).isEqualTo(content)
        assertThat(opened.files).isEmpty()
        val openQueries = mockingDetails(trackingJdbc).invocations.mapNotNull { it.arguments.firstOrNull() as? String }
            .filter { it.startsWith("SELECT") && it.contains("mail_draft") }.distinct()
        assertThat(openQueries).hasSize(1)

        val requests = MockMvcBuilders.standaloneSetup(DraftController(reader,trackingMapper)).build()
        fun listRequest() = get("/api/v1/drafts").requestAttr("mailisleOwner",Owner(ownerId,"tester"))
        fun encoded() = mockingDetails(trackingMapper).invocations.count { it.method.name == "writeValueAsBytes" }
        val response = requests.perform(listRequest()).andExpect(status().isOk).andReturn().response
        val tag = requireNotNull(response.getHeader("ETag"))
        requests.perform(listRequest().header("If-None-Match",tag)).andExpect(status().isNotModified)
            .andExpect(content().bytes(byteArrayOf()))
        assertThat(encoded()).isEqualTo(1)

        val changed = content.copy(subject="旧服务更新",bodyText="  新版本正文  ")
        val changedRevision = UUID.randomUUID().toString()
        jdbc.update("UPDATE mail_draft SET revision=?,payload=? WHERE id=?",changedRevision,mapper.writeValueAsString(changed),first)
        val updated = reader.list(ownerId,null).first()
        assertThat(updated.subject).isEqualTo(changed.subject)
        assertThat(updated.preview).isEqualTo("新版本正文")
        requests.perform(listRequest().header("If-None-Match",tag)).andExpect(status().isOk)
            .andExpect(jsonPath("$.data.drafts[0].preview").value("新版本正文"))
        assertThat(encoded()).isEqualTo(2)
        assertThat(reader.save(ownerId,first,initial.copy(revision=changedRevision),emptyList())).isEqualTo(updated)
    }

    @Test fun `draft saves batch attachment writes and check only IDs for reuse`() {
        val account = add()
        val owner = jdbc.queryForObject("SELECT id FROM app_owner",String::class.java)!!
        val source = requireNotNull(jdbc.dataSource)
        val tracked = spy(JdbcTemplate(source))
        val drafts = DraftService(tracked,mapper,accountRepository)
        val transaction = TransactionTemplate(JdbcTransactionManager(source))
        val id = UUID.randomUUID().toString()
        val input = DraftWrite("draft",UUID.randomUUID().toString(),content=DraftContent(account),fileIds=listOf("z","a"))
        val files = listOf(
            MockMultipartFile("attachments","z.bin",MediaType.APPLICATION_OCTET_STREAM_VALUE,byteArrayOf(1,0)),
            MockMultipartFile("attachments","a.bin",MediaType.APPLICATION_OCTET_STREAM_VALUE,byteArrayOf(-2,3)),
        )
        fun save(write: DraftWrite, uploads: List<MockMultipartFile>) =
            transaction.execute { drafts.save(owner,id,write,uploads) }!!
        fun fileStatements() = mockingDetails(tracked).invocations.filter {
            (it.arguments.firstOrNull() as? String)?.contains("mail_draft_file") == true
        }
        clearInvocations(tracked)
        save(input,files)
        val writes = fileStatements()
        assertThat(writes.count { it.method.name == "batchUpdate" && it.method.parameterCount == 2 &&
            it.method.parameterTypes[1] == List::class.java }).isEqualTo(1)
        assertThat(writes.map { it.method.name }).doesNotContain("update")
        assertThat(drafts.get(owner,id).files.map { it.id to it.sha256 })
            .containsExactly("z" to sha256(files[0].bytes),"a" to sha256(files[1].bytes))
        assertThat(drafts.attachment(owner,id,input.revision,"a",null).bytes).isEqualTo(files[1].bytes)

        clearInvocations(tracked)
        val updated = input.copy(revision=UUID.randomUUID().toString(),expectedRevision=input.revision,
            content=input.content.copy(bodyText="更新正文"),reuseFiles=true)
        save(updated,emptyList())
        assertThat(fileStatements().map { it.arguments[0] as String }.distinct())
            .containsExactly("SELECT file_id FROM mail_draft_file WHERE draft_id=? ORDER BY position_index")
        assertThat(drafts.get(owner,id).files.map { it.id }).containsExactly("z","a")
    }

    @Test fun `validated draft attachments skip the blob read and older files still work`() {
        val account = add()
        val ownerId = jdbc.queryForObject("SELECT id FROM app_owner",String::class.java)!!
        val id = UUID.randomUUID().toString()
        val revision = UUID.randomUUID().toString()
        val bytes = byteArrayOf(1,0,-2,3)
        val input = DraftWrite("draft",revision,content=DraftContent(account),fileIds=listOf("file"))
        DraftService(jdbc,mapper,accountRepository).save(ownerId,id,input,
            listOf(MockMultipartFile("attachments","file.bin","application/octet-stream",bytes)))
        val trackedJdbc = spy(JdbcTemplate(requireNotNull(jdbc.dataSource)))
        val controller = DraftController(DraftService(trackedJdbc,mapper,accountRepository),mapper)
        val requests = MockMvcBuilders.standaloneSetup(controller).build()
        val etag = "W/\"mailisle-draft-file-${sha256(bytes)}\""
        fun download() = get("/api/v1/drafts/$id/files/file").param("revision",revision)
            .requestAttr("mailisleOwner",Owner(ownerId,"tester"))

        requests.perform(download().header("If-None-Match",etag)).andExpect(status().isNotModified)
            .andExpect(header().string("ETag",etag)).andExpect(header().string("Cache-Control","no-store"))
            .andExpect(content().bytes(byteArrayOf()))
        fun fileReads() = mockingDetails(trackedJdbc).invocations.mapNotNull { it.arguments.firstOrNull() as? String }
            .filter { it.contains("FROM mail_draft_file") }.distinct()
        val hashQuery = fileReads().single()
        assertThat(hashQuery).startsWith("SELECT f.file_sha256").doesNotContain("file_content")

        requests.perform(download().header("If-None-Match","W/\"older-validator\""))
            .andExpect(status().isOk).andExpect(content().bytes(bytes)).andExpect(header().string("ETag",etag))
        jdbc.update("UPDATE mail_draft_file SET file_sha256=NULL WHERE draft_id=?",id)
        requests.perform(download().header("If-None-Match",etag)).andExpect(status().isNotModified)
        assertThat(jdbc.queryForObject("SELECT file_sha256 FROM mail_draft_file WHERE draft_id=?",String::class.java,id))
            .isEqualTo(sha256(bytes))
        clearInvocations(trackedJdbc)
        requests.perform(download().header("If-None-Match",etag)).andExpect(status().isNotModified)
        assertThat(fileReads()).containsExactly(hashQuery)
        requests.perform(download()).andExpect(status().isOk).andExpect(content().bytes(bytes))
            .andExpect(header().string("ETag",etag))

        jdbc.update("UPDATE mail_draft_file SET file_sha256=NULL WHERE draft_id=?",id)
        val newerRevision = UUID.randomUUID().toString()
        val newBytes = byteArrayOf(4,0,-2,3)
        val changingJdbc = object : JdbcTemplate(requireNotNull(jdbc.dataSource)) {
            override fun <T : Any?> query(sql: String, rowMapper: RowMapper<T>, vararg args: Any?): MutableList<T> {
                val rows = super.query(sql,rowMapper,*args)
                if (sql.startsWith("SELECT f.file_sha256,f.file_content")) {
                    jdbc.update("UPDATE mail_draft SET revision=? WHERE id=?",newerRevision,id)
                    jdbc.update("UPDATE mail_draft_file SET file_content=? WHERE draft_id=?",newBytes,id)
                }
                return rows
            }
        }
        val original = DraftService(changingJdbc,mapper,accountRepository).attachment(ownerId,id,revision,"file",null)
        assertThat(original.bytes).isEqualTo(bytes)
        assertThat(jdbc.queryForObject("SELECT file_sha256 FROM mail_draft_file WHERE draft_id=?",String::class.java,id))
            .isNull()
    }

    @Test fun `older draft tables gain the preview and attachment hash columns on startup`() {
        val source = DriverManagerDataSource("jdbc:h2:mem:draft_preview_${UUID.randomUUID()};MODE=MySQL;DB_CLOSE_DELAY=-1","sa","")
        ResourceDatabasePopulator(ClassPathResource("schema.sql")).execute(source)
        val database = JdbcTemplate(source)
        database.execute("ALTER TABLE mail_draft DROP COLUMN list_preview")
        database.execute("ALTER TABLE mail_draft_file DROP COLUMN file_sha256")
        val accounts = AccountRepository(database,mapper)

        repeat(2) { DraftService(database,mapper,accounts) }

        assertThat(database.queryForList("SELECT list_preview FROM mail_draft")).isEmpty()
        assertThat(database.queryForList("SELECT file_sha256 FROM mail_draft_file")).isEmpty()
    }

    @Test fun `a shared draft remains locked when delivery is ambiguous`() {
        val account = add()
        val id = UUID.randomUUID().toString()
        val revision = UUID.randomUUID().toString()
        val path = "/api/v1/drafts/$id"
        val input = DraftWrite("draft",revision,content=DraftContent(account,bodyText="待发送"))
        fun save(draft: DraftWrite) = mvc.perform(put(path).header("Authorization","Bearer $token")
            .contentType(MediaType.APPLICATION_JSON).content(mapper.writeValueAsBytes(draft)))
        save(input).andExpect(status().isOk)
        fake.ambiguous = true
        val send = sendBody(account,revision) + ("draftId" to id)
        repeat(2) {
            mvc.perform(post("/api/v1/send").header("Authorization","Bearer $token")
                .contentType(MediaType.APPLICATION_JSON).content(mapper.writeValueAsBytes(send))).andExpect(status().isAccepted)
        }
        assertThat(fake.sendCount).isEqualTo(1)
        val draft = mapper.readTree(mvc.perform(get(path).header("Authorization","Bearer $token")).andExpect(status().isOk)
            .andReturn().response.contentAsString)["data"]
        assertThat(draft["summary"]["status"].asText()).isEqualTo("UNKNOWN")
        save(input.copy(revision=UUID.randomUUID().toString(),expectedRevision=revision)).andExpect(status().isConflict)
        mvc.perform(delete(path).param("revision",revision).header("Authorization","Bearer $token")).andExpect(status().isConflict)
    }

    @Test fun `independent device sessions share mailboxes conversations and flags without sharing mailbox secrets`() {
        val login=mvc.perform(post("/api/v1/auth/login").contentType(MediaType.APPLICATION_JSON)
            .content("""{"username":"tester","password":"test-password-long"}""")).andExpect(status().isOk).andReturn()
        val second=mapper.readTree(login.response.contentAsString)["data"]["token"].asText()
        assertThat(second).isNotEqualTo(token)
        val (ownerId,entry)=cachedIncoming()
        val list=mvc.perform(get("/api/v1/accounts").header("Authorization","Bearer $second")).andExpect(status().isOk).andReturn()
        assertThat(mapper.readTree(list.response.contentAsString)["data"]).hasSize(1)
        assertThat(list.response.contentAsString).doesNotContain("private-mail-secret","secretCipher","encryptedSecret")
        mvc.perform(patch(actionPath(entry,"starred")).header("Authorization","Bearer $token")
            .contentType(MediaType.APPLICATION_JSON).content("{\"starred\":true}")).andExpect(status().isOk)
        val messages=mvc.perform(get("/api/v1/conversations/${ConversationKeys.contact(entry.summary.from.email)}")
            .header("Authorization","Bearer $second")).andExpect(status().isOk).andReturn()
        assertThat(mapper.readTree(messages.response.contentAsString)["data"][0]["summary"]["starred"].asBoolean()).isTrue()
        mvc.perform(delete("/api/v1/accounts/${entry.summary.accountId}").header("Authorization","Bearer $token")).andExpect(status().isOk)
        val removed=mvc.perform(get("/api/v1/accounts").header("Authorization","Bearer $second")).andExpect(status().isOk).andReturn()
        assertThat(mapper.readTree(removed.response.contentAsString)["data"]).isEmpty()
        assertThat(cache.list(ownerId)).isEmpty()
        mvc.perform(post("/api/v1/auth/logout").header("Authorization","Bearer $second")).andExpect(status().isOk)
        mvc.perform(get("/api/v1/auth/me").header("Authorization","Bearer $second")).andExpect(status().isUnauthorized)
        mvc.perform(get("/api/v1/auth/me").header("Authorization","Bearer $token")).andExpect(status().isOk)
    }


    @Test fun `storage and empty trash require authentication and explicit confirmation`() {
        val path = "/api/v1/storage/cache"
        val auth = "Bearer $token"
        val trash = "/api/v1/accounts/${add()}/trash"
        mvc.perform(get(path)).andExpect(status().isUnauthorized)
        mvc.perform(get("$trash/preview")).andExpect(status().isUnauthorized)
        mvc.perform(post("$trash/empty").header("Authorization",auth).contentType(MediaType.APPLICATION_JSON)
            .content("{}")).andExpect(status().isBadRequest)
        mvc.perform(get(path).header("Authorization",auth)).andExpect(status().isOk)
            .andExpect(jsonPath("$.data.policy.maxMiB").value(0))
        fun save(days: Int, size: Int) = mvc.perform(put(path).header("Authorization",auth)
            .contentType(MediaType.APPLICATION_JSON).content("""{"retentionDays":$days,"maxMiB":$size}"""))
        save(-1,1).andExpect(status().isBadRequest)
        save(30,1048577).andExpect(status().isBadRequest)
        save(30,64).andExpect(status().isOk).andExpect(jsonPath("$.data.policy.maxMiB").value(64))
        mvc.perform(post("$path/clear").header("Authorization",auth).contentType(MediaType.APPLICATION_JSON)
            .content("""{"confirm":false}""")).andExpect(status().isBadRequest)
        mvc.perform(post("$path/clear").header("Authorization",auth).contentType(MediaType.APPLICATION_JSON)
            .content("""{"confirm":true}""")).andExpect(status().isOk)
            .andExpect(jsonPath("$.data.policy.retentionDays").value(30))
    }

    @Test fun `legacy Flutter rules map to server fields and unsafe combinations are rejected`() {
        val path = "/api/v1/rules"
        fun create(json: String) = mvc.perform(post(path).header("Authorization","Bearer $token")
            .contentType(MediaType.APPLICATION_JSON).content(json))
        create("""{"name":"legacy","matchBody":"发票","actionType":"TRASH"}""")
            .andExpect(status().isCreated).andExpect(jsonPath("$.data.matchBody").value("发票"))
            .andExpect(jsonPath("$.data.actionTrash").value(true))
        create("""{"name":"conflict","matchSubject":"项目","actionTrash":true,"actionArchive":true}""")
            .andExpect(status().isBadRequest)
        create("""{"name":"blank","actionType":"TRASH"}""").andExpect(status().isBadRequest)
    }

    private fun cachedIncoming(): Pair<String,CachedMail> {
        val accountId=add()
        val ownerId=jdbc.queryForObject("SELECT id FROM app_owner",String::class.java)!!
        val account=accountRepository.get(ownerId,accountId)
        val entry=cache.upsert(account,fake.messages(account,"INBOX",1).single())
        return ownerId to entry
    }
    @Test fun `conversation archive is scoped reversible and only fresh incoming mail reopens it`() {
        val (owner,entry) = cachedIncoming()
        val account = accountRepository.get(owner,entry.summary.accountId)
        val contact = ConversationKeys.contact(entry.summary.from.email)
        val path = "/api/v1/conversations/$contact/archive"
        fun toggle(value: Boolean) {
            mvc.perform(patch(path).header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON)
                .content(mapper.writeValueAsString(mapOf("archived" to value)))).andExpect(status().isOk)
            assertThat(conversations.list(owner).single().archived).isEqualTo(value)
        }
        mvc.perform(patch(path).contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isUnauthorized)
        conversations.setMuted(owner,contact,true)
        toggle(true)
        assertThat(cache.get(owner,entry.id).summary).isEqualTo(entry.summary)
        toggle(false)
        toggle(true)
        cache.upsert(account,entry.summary.copy(id="old",messageId="<old@example.test>"))
        assertThat(conversations.list(owner).single().archived).isTrue()
        cache.upsert(account,entry.summary.copy(id="fresh",messageId="<new@example.test>",receivedAt=System.currentTimeMillis()+10))
        val reopened = conversations.list(owner).single()
        assertThat(reopened.archived).isFalse()
        assertThat(reopened.muted).isTrue()
    }

    @Test fun `contact deltas include removals and fall back on expired or unrelated revisions`() {
        val (owner,entry) = cachedIncoming()
        val contact = ConversationKeys.contact(entry.summary.from.email)
        fun changes(since: Long) = mvc.perform(get("/api/v1/conversations/changes")
            .param("after",since.toString()).param("delta","true").header("Authorization","Bearer $token"))
            .andExpect(status().isOk)
        val previous = changeFeed.current(owner)
        cache.flags(owner,entry.id,starred=true)
        changes(previous).andExpect(jsonPath("$.data.updated[0].id").value(contact))
        val start = changeFeed.current(owner)
        cache.flags(owner,entry.id,inTrash=true)
        changes(start).andExpect(jsonPath("$.data.removed[0]").value(contact))
        changes(1).andExpect(jsonPath("$.data.reset").value(true))
        assertThat(changeFeed.contacts("other",start,changeFeed.current(owner))).isNull()
    }

    private fun actionPath(entry: CachedMail, action: String) = "/api/v1/conversations/${ConversationKeys.contact(entry.summary.from.email)}/messages/${entry.id}/$action"

    @Test fun `conversation lists can be revalidated only after authentication`() {
        val (ownerId, entry) = cachedIncoming()
        val path = "/api/v1/conversations"
        val origin = "http://localhost:7357"
        val initial = mvc.perform(get(path).header("Authorization", "Bearer $token").header("Origin", origin))
            .andExpect(status().isOk)
            .andExpect(header().string("Cache-Control", "no-store"))
            .andExpect(header().string("Access-Control-Expose-Headers", "ETag"))
            .andExpect(jsonPath("$.data[0].unreadCount").value(1))
            .andReturn().response
        val tag = requireNotNull(initial.getHeader("ETag"))
        assertThat(tag).startsWith("W/\"mailisle-conversations-")

        val preflight = mvc.perform(options(path).header("Origin", origin)
            .header("Access-Control-Request-Method", "GET")
            .header("Access-Control-Request-Headers", "Authorization, If-None-Match"))
            .andExpect(status().isOk).andReturn().response
        assertThat(preflight.getHeader("Access-Control-Allow-Headers")).contains("Authorization", "If-None-Match")

        mvc.perform(get(path).header("Authorization", "Bearer $token").header("If-None-Match", tag))
            .andExpect(status().isNotModified)
            .andExpect(header().string("ETag", tag))
            .andExpect(header().string("Cache-Control", "no-store"))
            .andExpect(content().bytes(byteArrayOf()))
        mvc.perform(get(path).header("If-None-Match", tag)).andExpect(status().isUnauthorized)

        cache.flags(ownerId, entry.id, unread = false)
        val changed = mvc.perform(get(path).header("Authorization", "Bearer $token").header("If-None-Match", tag))
            .andExpect(status().isOk)
            .andExpect(jsonPath("$.data[0].unreadCount").value(0))
            .andReturn().response
        assertThat(changed.getHeader("ETag")).isNotNull().isNotEqualTo(tag)
    }

    @Test fun `conversation list revalidation encodes only changed results`() {
        val (ownerId,entry) = cachedIncoming()
        val tracked = spy(mapper.copy())
        val requests = MockMvcBuilders.standaloneSetup(ConversationController(conversations,tracked)).build()
        fun list() = get("/api/v1/conversations").requestAttr("mailisleOwner",Owner(ownerId,"tester"))
        fun encoded() = mockingDetails(tracked).invocations.count { it.method.name == "writeValueAsBytes" }

        val initial = requests.perform(list()).andExpect(status().isOk).andReturn().response
        val tag = requireNotNull(initial.getHeader("ETag"))
        val contact = ConversationKeys.contact(entry.summary.from.email)
        requests.perform(get("/api/v1/conversations/$contact").requestAttr("mailisleOwner",Owner(ownerId,"tester")))
            .andExpect(status().isOk)
        requests.perform(list().header("If-None-Match",tag)).andExpect(status().isNotModified)
            .andExpect(header().string("ETag",tag)).andExpect(content().bytes(byteArrayOf()))
        assertThat(encoded()).isEqualTo(2)

        cache.flags(ownerId,entry.id,unread=false)
        requests.perform(list().header("If-None-Match",tag)).andExpect(status().isOk)
            .andExpect(jsonPath("$.data[0].unreadCount").value(0))
        assertThat(encoded()).isEqualTo(3)
    }

    @Test fun `inbox revalidation checks authentication and still reports flag changes and provider failures`() {
        val accountId = add()
        val path = "/api/v1/messages"
        val initial = mvc.perform(get(path).header("Authorization","Bearer $token"))
            .andExpect(status().isOk)
            .andExpect(jsonPath("$.data.messages[0].unread").value(true))
            .andReturn().response
        val tag = requireNotNull(initial.getHeader("ETag"))
        assertThat(tag).startsWith("W/\"mailisle-inbox-")

        fun recheck(validator: String) = mvc.perform(get(path).header("Authorization","Bearer $token").header("If-None-Match",validator))
        recheck(tag).andExpect(status().isNotModified).andExpect(content().bytes(byteArrayOf()))
            .andExpect(header().string("Cache-Control","no-store"))
        mvc.perform(get(path).header("If-None-Match",tag)).andExpect(status().isUnauthorized)

        fake.seenAccounts.add(accountId)
        val changed = recheck(tag).andExpect(status().isOk)
            .andExpect(jsonPath("$.data.messages[0].unread").value(false)).andReturn().response
        val newTag = requireNotNull(changed.getHeader("ETag"))
        assertThat(newTag).isNotEqualTo(tag)

        fake.failAccount = accountId
        recheck(newTag).andExpect(status().isOk).andExpect(jsonPath("$.data.failures[0].accountId").value(accountId))
    }

    @Test fun `classic mail revalidation serializes only changed lists and bodies`() {
        val (ownerId,entry) = cachedIncoming()
        val summary = entry.summary
        val inbox = InboxView(listOf(summary),emptyList())
        val body = MessageDetail(summary,emptyList(),emptyList(),"Cached mail ".repeat(2000),null,emptyList())
        val service = mock(MailService::class.java)
        `when`(service.inbox(ownerId,null,"INBOX",50)).thenReturn(inbox,inbox.copy(messages=listOf(summary.copy())),
            inbox.copy(messages=listOf(summary.copy(unread=false))))
        `when`(service.detail(ownerId,summary.id)).thenReturn(body,body.copy(),body.copy(bodyText="Updated body"))
        val tracked = spy(mapper.copy())
        val requests = MockMvcBuilders.standaloneSetup(MailController(service,mock(SendService::class.java),tracked)).build()
        fun inboxRequest() = get("/api/v1/messages").requestAttr("mailisleOwner",Owner(ownerId,"tester"))
        fun detailRequest() = get("/api/v1/messages/${summary.id}").requestAttr("mailisleOwner",Owner(ownerId,"tester"))
        fun encoded() = mockingDetails(tracked).invocations.count { it.method.name == "writeValueAsBytes" }

        val inboxTag = requireNotNull(requests.perform(inboxRequest()).andExpect(status().isOk).andReturn().response.getHeader("ETag"))
        val detailTag = requireNotNull(requests.perform(detailRequest()).andExpect(status().isOk).andReturn().response.getHeader("ETag"))
        requests.perform(inboxRequest().header("If-None-Match",inboxTag))
            .andExpect(status().isNotModified).andExpect(content().bytes(byteArrayOf()))
        requests.perform(detailRequest().header("If-None-Match",detailTag))
            .andExpect(status().isNotModified).andExpect(content().bytes(byteArrayOf()))
        assertThat(encoded()).isEqualTo(2)

        requests.perform(inboxRequest().header("If-None-Match",inboxTag))
            .andExpect(status().isOk).andExpect(jsonPath("$.data.messages[0].unread").value(false))
        requests.perform(detailRequest().header("If-None-Match",detailTag))
            .andExpect(status().isOk).andExpect(jsonPath("$.data.bodyText").value("Updated body"))
        assertThat(encoded()).isEqualTo(4)
    }

    @Test fun `unchanged summaries skip database writes while flag changes preserve the cached body`() {
        val (ownerId,entry) = cachedIncoming()
        val account = accountRepository.get(ownerId,entry.summary.accountId)
        val body = MessageDetail(entry.summary,entry.summary.to,emptyList(),"cached body",null,emptyList())
        cache.cacheDetail(ownerId,entry.id,body)
        val trackedJdbc = spy(JdbcTemplate(requireNotNull(jdbc.dataSource)))
        val trackedCache = MailCache(trackedJdbc,mapper)

        assertThat(trackedCache.upsert(account,entry.summary)).isEqualTo(entry)
        assertThat(mockingDetails(trackedJdbc).invocations.map { it.method.name }).doesNotContain("update")

        trackedCache.upsertSummaries(account,listOf(entry.summary.copy(unread=false)))
        val updated = cache.get(ownerId,entry.id)
        assertThat(updated.summary.unread).isFalse()
        assertThat(updated.detail?.bodyText).isEqualTo("cached body")
    }

    @Test fun `a mailbox snapshot looks up unchanged rows once and handles duplicate keys in order`() {
        val (ownerId,entry) = cachedIncoming()
        val account = accountRepository.get(ownerId,entry.summary.accountId)
        val summaries = (1..100).map { entry.summary.copy(id="mail-$it",messageId="<mail-$it@test>") }
        cache.upsertSummaries(account,summaries)
        val trackedJdbc = spy(JdbcTemplate(requireNotNull(jdbc.dataSource)))
        val trackedCache = MailCache(trackedJdbc,mapper)

        trackedCache.upsertSummaries(account,summaries)

        val calls = mockingDetails(trackedJdbc).invocations
        assertThat(calls.count { it.method.name == "query" && it.method.parameterTypes.getOrNull(1) == RowMapper::class.java })
            .isEqualTo(1)
        assertThat(calls.map { it.method.name }).doesNotContain("update")

        val privateMail = entry.summary.copy(id="private-sent",messageId="<private-sent@test>",outgoing=true,
            bcc=listOf(MailAddress("Secret","secret@example.test")))
        trackedCache.upsertSummaries(account,listOf(privateMail,privateMail.copy(id="provider-copy",bcc=emptyList())))
        val saved = cache.list(ownerId).single { it.summary.messageId == privateMail.messageId }
        assertThat(saved.summary.id).isEqualTo("provider-copy")
        assertThat(saved.summary.bcc).isEqualTo(privateMail.bcc)
    }

    @Test fun `conversation lists and timelines load owned addresses only for outgoing mail`() {
        val (ownerId,entry) = cachedIncoming()
        val account = accountRepository.get(ownerId,entry.summary.accountId)
        val alias = Identity("self-alias@example.test","别名")
        accountRepository.save(StoredAccount(ownerId,account.view.copy(identities=account.view.identities+alias),
            account.encryptedSecret),updating=true)
        val trackedJdbc = spy(JdbcTemplate(requireNotNull(jdbc.dataSource)))
        val service = ConversationService(AccountRepository(trackedJdbc,mapper),mock(GatewayRegistry::class.java),
            cache,mock(MailService::class.java))
        fun addressQueries() = mockingDetails(trackedJdbc).invocations.filter {
            it.method.name == "query" && it.method.parameterTypes.getOrNull(1) == RowMapper::class.java
        }.map { it.arguments[0] }

        val contact = ConversationKeys.contact(entry.summary.from.email)
        assertThat(service.list(ownerId).single().unreadCount).isEqualTo(1)
        assertThat(service.messages(ownerId,contact).map { it.id }).containsExactly(entry.id)
        assertThat(addressQueries()).isEmpty()

        val sent = cache.upsert(account,entry.summary.copy(id="sent-with-alias",messageId="<sent-with-alias@test>",outgoing=true,
            receivedAt=entry.summary.receivedAt+1,to=listOf(MailAddress(alias.name," SELF-ALIAS@example.test "),entry.summary.from)))

        val query = "SELECT email,identities_json FROM mail_account WHERE owner_id=?"
        assertThat(service.list(ownerId).map { it.participants.single().email }).containsExactly(entry.summary.from.email)
        assertThat(addressQueries()).containsExactly(query)
        assertThat(service.messages(ownerId,contact).map { it.id }).containsExactly(entry.id,sent.id)
        assertThat(addressQueries()).containsExactly(query,query)
        assertThat(service.messages(ownerId,ConversationKeys.contact(alias.email))).isEmpty()
    }

    @Test fun `history looks up one page of cached matches in one query`() {
        val (ownerId,entry) = cachedIncoming()
        val account = accountRepository.get(ownerId,entry.summary.accountId)
        val summaries = (1..HISTORY_PAGE_SIZE).map { index ->
            entry.summary.copy(id="history-$index",messageId="<history-$index@test>",
                subject="history fixture $index",receivedAt=entry.summary.receivedAt+index)
        }
        cache.upsertSummaries(account,summaries)
        val excluded = entry.summary.copy(id="excluded",messageId="<excluded@test>")
        val query = HistoryQuery(account.view.id,keyword="history fixture")
        val cursor = mapOf("inbox" to "next", "sent" to "")
        val gateway = mock(MailGateway::class.java)
        `when`(gateway.protocol).thenReturn(account.view.protocol)
        `when`(gateway.history(account,query)).thenReturn(HistoryBatch(summaries + excluded,cursor,listOf("fixture warning")))
        val searchAccounts = mock(AccountRepository::class.java)
        `when`(searchAccounts.get(ownerId,account.view.id)).thenReturn(account)
        val alias = Identity("self-alias@example.test","别名")
        `when`(searchAccounts.addresses(ownerId)).thenReturn(listOf(account.view.email,alias.email))
        val trackedJdbc = spy(JdbcTemplate(requireNotNull(jdbc.dataSource)))
        val service = ConversationService(searchAccounts,GatewayRegistry(listOf(gateway)),
            MailCache(trackedJdbc,mapper),mock(MailService::class.java))

        val result = service.history(ownerId,query)

        verify(searchAccounts,never()).addresses(ownerId)
        assertThat(result.messages.map { it.summary }).isEqualTo(summaries.asReversed())
        assertThat(result.more).isTrue()
        assertThat(result.cursor).isEqualTo(cursor)
        assertThat(result.warnings).containsExactly("fixture warning")
        val calls = mockingDetails(trackedJdbc).invocations
        assertThat(calls.count { it.method.name == "query" && it.method.parameterTypes.getOrNull(1) == RowMapper::class.java })
            .isEqualTo(1)
        assertThat(calls.map { it.method.name }).doesNotContain("update")

        val sentQuery = query.copy(keyword="sent fixture")
        val matchingRecipient = MailAddress("Sent Fixture 项目","hidden@example.test")
        val sent = summaries.take(2).mapIndexed { index, summary ->
            summary.copy(id="sent-$index",messageId="<sent-$index@test>",subject="sent fixture",outgoing=true,
                to=listOf(MailAddress(alias.name,alias.email),entry.summary.from),
                bcc=if (index == 1) listOf(matchingRecipient) else emptyList())
        }
        `when`(gateway.history(account,sentQuery)).thenReturn(HistoryBatch(sent,emptyMap()))

        val sentMatches = service.history(ownerId,sentQuery).messages
        assertThat(sentMatches.map { it.participants.single().email to it.blindCopy })
            .containsExactly(matchingRecipient.email to true,entry.summary.from.email to false)
        assertThat(sentMatches.map { it.conversationId }).containsExactly(
            ConversationKeys.contact(matchingRecipient.email),ConversationKeys.contact(entry.summary.from.email))
        verify(searchAccounts).addresses(ownerId)
        val writes = mockingDetails(trackedJdbc).invocations.filter {
            it.method.name == "update" && it.method.isVarArgs &&
                it.method.parameterTypes.firstOrNull() == String::class.java
        }
        assertThat(writes.map { (it.arguments[0] as String).substringBefore(' ') })
            .containsExactly("INSERT","INSERT")
    }

    @Test fun `a history page can start while the previous page is projecting contacts`() {
        val (ownerId,entry) = cachedIncoming()
        val account = accountRepository.get(ownerId,entry.summary.accountId)
        val projecting = CountDownLatch(1)
        val releaseProjection = CountDownLatch(1)
        val accounts = mock(AccountRepository::class.java)
        `when`(accounts.get(ownerId,account.view.id)).thenReturn(account)
        `when`(accounts.addresses(ownerId)).thenAnswer {
            projecting.countDown()
            check(releaseProjection.await(10,TimeUnit.SECONDS))
            listOf(account.view.email)
        }
        val sentQuery = HistoryQuery(account.view.id,keyword="sent fixture")
        val inboxQuery = sentQuery.copy(keyword="inbox fixture")
        val sent = entry.summary.copy(id="sent-history",messageId="<sent-history@test>",
            subject="sent fixture",outgoing=true,to=listOf(entry.summary.from))
        val incoming = entry.summary.copy(subject="inbox fixture")
        val gateway = mock(MailGateway::class.java)
        `when`(gateway.protocol).thenReturn(account.view.protocol)
        `when`(gateway.history(account,sentQuery)).thenReturn(HistoryBatch(listOf(sent),emptyMap()))
        `when`(gateway.history(account,inboxQuery)).thenReturn(HistoryBatch(listOf(incoming),emptyMap()))
        val service = ConversationService(accounts,GatewayRegistry(listOf(gateway)),cache,mock(MailService::class.java))

        val first = CompletableFuture.supplyAsync { service.history(ownerId,sentQuery) }
        val next = CompletableFuture.supplyAsync {
            check(projecting.await(5,TimeUnit.SECONDS))
            service.history(ownerId,inboxQuery)
        }
        try {
            assertThat(next.get(3,TimeUnit.SECONDS).messages.map { it.summary }).containsExactly(incoming)
            assertThat(first.isDone).isFalse()
        } finally {
            releaseProjection.countDown()
            CompletableFuture.allOf(first,next).get(5,TimeUnit.SECONDS)
        }
        assertThat(first.join().messages.map { it.summary }).containsExactly(sent)
    }

    @Test fun `a sent snapshot correlates recorded message IDs in one batch`() {
        val (ownerId, entry) = cachedIncoming()
        val account = accountRepository.get(ownerId, entry.summary.accountId)
        val recorded = (1..100).map { "<recorded-$it@example.test>" }
        val summaries = recorded.mapIndexed { index, _ ->
            entry.summary.copy(id = "provider-copy-$index", folder = "Sent", outgoing = true, unread = false,
                messageId = "<provider-copy-$index@example.test>", clientRequestId = UUID.randomUUID().toString())
        }
        jdbc.batchUpdate("""INSERT INTO send_attempt(id,owner_id,account_id,request_hash,delivery_status,message_id,
            sent_copy_saved,created_at,updated_at) VALUES(?,?,?,?,'SENT',?,FALSE,1,1)""",
            summaries.zip(recorded).map { (summary, messageId) ->
                arrayOf<Any?>(summary.clientRequestId, ownerId, account.view.id, "fixture-hash", messageId)
            })
        val trackedJdbc = spy(JdbcTemplate(requireNotNull(jdbc.dataSource)))
        val trackedCache = MailCache(trackedJdbc, mapper)

        val ids = buildList { trackedCache.upsertSummaries(account, summaries) { add(it.id) } }

        assertThat(ids).isEqualTo(recorded.map { sha256("${account.view.id}|$it") })
        val lookups = mockingDetails(trackedJdbc).invocations.count {
            (it.method.name == "queryForList" ||
                it.method.name == "query" && it.method.parameterTypes.getOrNull(1) == RowMapper::class.java) &&
                (it.arguments[0] as String).contains("FROM send_attempt")
        }
        assertThat(lookups).isEqualTo(1)

        val other = accountRepository.get(ownerId, add("other@example.test"))
        val foreignCopy = summaries.first().copy(accountId = other.view.id, accountEmail = other.view.email)
        val otherIds = buildList { trackedCache.upsertSummaries(other, listOf(foreignCopy)) { add(it.id) } }
        assertThat(otherIds).containsExactly(sha256("${other.view.id}|${foreignCopy.messageId}"))
    }

    @Test fun `read and star changes skip the cached body and stored participants`() {
        val (ownerId,entry) = cachedIncoming()
        val body = MessageDetail(entry.summary,entry.summary.to,emptyList(),"cached body",null,emptyList())
        cache.cacheDetail(ownerId,entry.id,body)
        val trackingMapper = spy(mapper.copy())
        val service = ConversationService(accountRepository,mock(GatewayRegistry::class.java),
            MailCache(jdbc,trackingMapper),mock(MailService::class.java))
        val contact = ConversationKeys.contact(entry.summary.from.email)

        service.markRead(ownerId,contact,entry.id)
        service.starred(ownerId,contact,entry.id,true)

        assertThat(mockingDetails(trackingMapper).invocations.none {
            it.method.name == "readValue" && it.arguments.getOrNull(1) == MessageDetail::class.java
        }).isTrue()
        val participantDecodes = mockingDetails(trackingMapper).invocations.count {
            it.method.name == "readValue" && it.arguments.getOrNull(1) is TypeReference<*>
        }
        assertThat(participantDecodes).isZero()
        val updated = cache.get(ownerId,entry.id)
        assertThat(updated.detail?.bodyText).isEqualTo("cached body")
        assertThat(updated.summary.unread).isFalse()
        assertThat(updated.summary.starred).isTrue()
    }

    @Test fun `opening a cached unread body writes only its read status`() {
        val (ownerId,entry) = cachedIncoming()
        val body = MessageDetail(entry.summary,entry.summary.to,emptyList(),"Cached mail ".repeat(12_000),null,
            emptyList(),contentVersion=MAIL_CONTENT_VERSION)
        cache.cacheDetail(ownerId,entry.id,body,updateSummary=false)
        fun storedBody() = jdbc.queryForObject("SELECT detail_json FROM mail_cache WHERE owner_id=? AND id=?",
            String::class.java,ownerId,entry.id)
        val before = storedBody()
        val trackedJdbc = spy(JdbcTemplate(requireNotNull(jdbc.dataSource)))
        val mail = mock(MailService::class.java)
        val service = ConversationService(accountRepository,mock(GatewayRegistry::class.java),MailCache(trackedJdbc,mapper),mail)

        val detail = service.detail(ownerId,ConversationKeys.contact(entry.summary.from.email),entry.id)

        assertThat(detail.bodyText).isEqualTo(body.bodyText)
        assertThat(detail.summary.unread).isFalse()
        verify(mail).seen(ownerId,entry.summary.id,true)
        verify(mail,never()).detail(ownerId,entry.summary.id)
        val writes = mockingDetails(trackedJdbc).invocations
            .filter { it.method.name == "update" && it.method.isVarArgs }.map { it.arguments[0] }
        assertThat(writes).containsExactly("UPDATE mail_cache SET summary_json=? WHERE owner_id=? AND id=?")
        assertThat(storedBody()).isEqualTo(before)
        assertThat(cache.get(ownerId,entry.id).detail?.summary?.unread).isFalse()
    }

    @Test fun `opening already read mail without cached content skips the optimistic body read`() {
        val (ownerId,entry) = cachedIncoming()
        val read = cache.flags(ownerId,entry.id,unread=false)
        val trackedJdbc = spy(JdbcTemplate(requireNotNull(jdbc.dataSource)))
        val mail = mock(MailService::class.java)
        val remote = MessageDetail(read,emptyList(),emptyList(),"Remote body",null,emptyList(),
            contentVersion=MAIL_CONTENT_VERSION)
        var readsBeforeFetch = 0
        `when`(mail.detail(ownerId,entry.summary.id)).thenAnswer {
            readsBeforeFetch = mockingDetails(trackedJdbc).invocations.count {
                it.method.name == "query" && it.method.parameterTypes.getOrNull(1) == RowMapper::class.java
            }
            remote
        }
        val service = ConversationService(accountRepository,mock(GatewayRegistry::class.java),MailCache(trackedJdbc,mapper),mail)

        val detail = service.detail(ownerId,ConversationKeys.contact(entry.summary.from.email),entry.id)

        assertThat(detail.bodyText).isEqualTo(remote.bodyText)
        assertThat(detail.summary.unread).isFalse()
        assertThat(readsBeforeFetch).isEqualTo(2)
        verify(mail,never()).seen(ownerId,entry.summary.id,true)
        val summaryOnly = cache.get(ownerId,entry.id,includeDetail=false)
        assertThat(summaryOnly.detail).isNull()
        assertThat(summaryOnly.hasStoredDetail).isTrue()
        assertThat(mapper.writeValueAsString(summaryOnly)).doesNotContain("\"hasStoredDetail\"")
    }

    @Test fun `loading a body without marking it seen stores only the body and keeps the cached summary`() {
        val (ownerId,entry) = cachedIncoming()
        cache.flags(ownerId,entry.id,starred=true)
        val trackedJdbc = spy(JdbcTemplate(requireNotNull(jdbc.dataSource)))
        val mail = mock(MailService::class.java)
        val remote = MessageDetail(entry.summary.copy(unread=false),emptyList(),emptyList(),
            "New cached body",null,emptyList(),contentVersion=MAIL_CONTENT_VERSION)
        `when`(mail.detail(ownerId,entry.summary.id)).thenReturn(remote)
        val service = ConversationService(accountRepository,mock(GatewayRegistry::class.java),MailCache(trackedJdbc,mapper),mail)

        val detail = service.detail(ownerId,ConversationKeys.contact(entry.summary.from.email),entry.id,markSeen=false)

        assertThat(detail.summary.unread).isTrue()
        assertThat(detail.summary.starred).isTrue()
        val persisted = cache.get(ownerId,entry.id)
        assertThat(persisted.summary).isEqualTo(detail.summary)
        assertThat(persisted.detail?.bodyText).isEqualTo(remote.bodyText)
        val calls = mockingDetails(trackedJdbc).invocations
        val reads = calls.filter { it.method.name == "query" && it.method.parameterTypes.getOrNull(1) == RowMapper::class.java }
        assertThat(reads).hasSize(2)
        val writes = calls.filter { it.method.name == "update" && it.method.isVarArgs }.map { it.arguments[0] }
        assertThat(writes)
            .containsExactly("UPDATE mail_cache SET search_ready=FALSE,body_cached_at=?,detail_json=? WHERE owner_id=? AND id=?")
    }

    @Test fun `mail actions are authenticated contact scoped and update persistent cache after remote success`() {
        val (ownerId,entry)=cachedIncoming()
        val path=actionPath(entry,"starred")
        mvc.perform(patch(path).contentType(MediaType.APPLICATION_JSON).content("{\"starred\":true}")).andExpect(status().isUnauthorized)
        mvc.perform(post(actionPath(entry,"trash"))).andExpect(status().isUnauthorized)
        mvc.perform(patch(path).header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isBadRequest)
        mvc.perform(patch(path).header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON).content("{\"starred\":null}")).andExpect(status().isBadRequest)
        mvc.perform(patch(path.replace(ConversationKeys.contact(entry.summary.from.email),ConversationKeys.contact("other@example.test")))
            .header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON).content("{\"starred\":true}")).andExpect(status().isNotFound)
        mvc.perform(patch(path).header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON).content("{\"starred\":true}")).andExpect(status().isOk)
        assertThat(cache.get(ownerId,entry.id).summary.starred).isTrue()
        conversations.sync(ownerId)
        assertThat(cache.get(ownerId,entry.id).summary.starred).isTrue()
        cache.cacheDetail(ownerId,entry.id,MessageDetail(entry.summary,emptyList(),emptyList(),"old body",null,emptyList()))
        assertThat(cache.get(ownerId,entry.id).summary.starred).isTrue()
        mvc.perform(patch(path).header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON).content("{\"starred\":false}")).andExpect(status().isOk)
        assertThat(cache.get(ownerId,entry.id).summary.starred).isFalse()
        mvc.perform(post(actionPath(entry,"trash")).header("Authorization","Bearer $token")).andExpect(status().isOk)
        assertThat(cache.get(ownerId,entry.id).summary.inTrash).isTrue()
        assertThat(conversations.list(ownerId)).isEmpty()
        conversations.sync(ownerId)
        assertThat(conversations.list(ownerId)).isEmpty()
        mvc.perform(get(actionPath(entry,"").trimEnd('/')).header("Authorization","Bearer $token")).andExpect(status().isNotFound)
    }
    @Test fun `mail actions affect only the selected mailbox copy of a shared contact message`() {
        val (ownerId,entry)=cachedIncoming()
        val otherAccount=accountRepository.get(ownerId,add("second@example.test"))
        val other=cache.upsert(otherAccount,fake.messages(otherAccount,"INBOX",1).single())
        val contact=ConversationKeys.contact(entry.summary.from.email)
        conversations.starred(ownerId,contact,entry.id,true)
        assertThat(cache.get(ownerId,other.id).summary.starred).isFalse()
        conversations.trash(ownerId,contact,entry.id)
        assertThat(cache.get(ownerId,other.id).summary.inTrash).isFalse()
        val remaining=conversations.list(ownerId).single()
        assertThat(remaining.messageCount).isEqualTo(1)
        assertThat(remaining.accountIds).containsExactly(otherAccount.view.id)
        val foreign=cache.upsert(StoredAccount("foreign-owner",otherAccount.view.copy(id="foreign-account"),"encrypted"),other.summary.copy(accountId="foreign-account"))
        assertThatThrownBy {conversations.starred(ownerId,contact,foreign.id,true)}.isInstanceOf(ApiException::class.java)
    }
    @Test fun `failed remote mutation never creates a local favorite or hides a message`() {
        val (ownerId,entry)=cachedIncoming()
        fake.failMutation=true
        mvc.perform(patch(actionPath(entry,"starred")).header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON).content("{\"starred\":true}")).andExpect(status().isBadGateway)
        mvc.perform(post(actionPath(entry,"trash")).header("Authorization","Bearer $token")).andExpect(status().isBadGateway)
        assertThat(cache.get(ownerId,entry.id).summary.starred).isFalse()
        assertThat(cache.get(ownerId,entry.id).summary.inTrash).isFalse()
        assertThat(conversations.list(ownerId)).hasSize(1)
    }
    @Test fun `permanent delete requires authentication and an owned account before purging cached mail`() {
        val (ownerId,entry) = cachedIncoming()
        val ids = MessageIds(mapper)
        val locator = ids.decode(entry.summary.id)
        val trashId = ids.encode(locator.copy(folder="Trash"))
        val account = accountRepository.get(ownerId,locator.accountId)
        val trashed = cache.upsert(account,entry.summary.copy(id=trashId,folder="Trash",inTrash=true))
        val path = "/api/v1/messages/$trashId"
        mvc.perform(delete(path)).andExpect(status().isUnauthorized)
        val foreignId = ids.encode(locator.copy(accountId="other-account",folder="Trash"))
        mvc.perform(delete("/api/v1/messages/$foreignId").header("Authorization","Bearer $token"))
            .andExpect(status().isNotFound)
        fake.failMutation = true
        mvc.perform(delete(path).header("Authorization","Bearer $token")).andExpect(status().isBadGateway)
        assertThat(cache.get(ownerId,trashed.id).summary.id).isEqualTo(trashId)
        fake.failMutation = false
        mvc.perform(delete(path).header("Authorization","Bearer $token")).andExpect(status().isOk)
            .andExpect(jsonPath("$.data").value(true))
        assertThatThrownBy { cache.get(ownerId,trashed.id) }.isInstanceOf(ApiException::class.java)
    }
    @Test fun `a snapshot started before a star mutation cannot overwrite the resulting flag`() {
        val (ownerId,entry)=cachedIncoming()
        val fetched=java.util.concurrent.CountDownLatch(1);val release=java.util.concurrent.CountDownLatch(1)
        fake.beforeSnapshotReturn={fetched.countDown();check(release.await(5,java.util.concurrent.TimeUnit.SECONDS))}
        val sync=java.util.concurrent.CompletableFuture.runAsync {conversations.sync(ownerId)}
        check(fetched.await(3,java.util.concurrent.TimeUnit.SECONDS))
        val star=java.util.concurrent.CompletableFuture.runAsync {conversations.starred(ownerId,ConversationKeys.contact(entry.summary.from.email),entry.id,true)}
        try {
            assertThatThrownBy {star.get(100,java.util.concurrent.TimeUnit.MILLISECONDS)}.isInstanceOf(java.util.concurrent.TimeoutException::class.java)
        } finally {release.countDown()}
        sync.get(5,java.util.concurrent.TimeUnit.SECONDS);star.get(5,java.util.concurrent.TimeUnit.SECONDS)
        assertThat(cache.get(ownerId,entry.id).summary.starred).isTrue()
    }
    @Test fun `read confirmation survives an older concurrent snapshot and immediately updates cached unread count`() {
        val (ownerId,entry)=cachedIncoming()
        cache.cacheDetail(ownerId,entry.id,MessageDetail(entry.summary,entry.summary.to,emptyList(),"body",null,emptyList(),contentVersion=MAIL_CONTENT_VERSION))
        val fetched=java.util.concurrent.CountDownLatch(1);val release=java.util.concurrent.CountDownLatch(1)
        fake.beforeSnapshotReturn={fetched.countDown();check(release.await(5,java.util.concurrent.TimeUnit.SECONDS))}
        val sync=java.util.concurrent.CompletableFuture.runAsync {conversations.sync(ownerId)}
        check(fetched.await(3,java.util.concurrent.TimeUnit.SECONDS))
        val read=java.util.concurrent.CompletableFuture.supplyAsync {
            conversations.detail(ownerId,ConversationKeys.contact(entry.summary.from.email),entry.id)
        }
        try {
            assertThatThrownBy {read.get(100,java.util.concurrent.TimeUnit.MILLISECONDS)}.isInstanceOf(java.util.concurrent.TimeoutException::class.java)
        } finally {release.countDown()}
        sync.get(5,java.util.concurrent.TimeUnit.SECONDS)
        assertThat(read.get(5,java.util.concurrent.TimeUnit.SECONDS).summary.unread).isFalse()
        assertThat(cache.get(ownerId,entry.id).summary.unread).isFalse()
        assertThat(conversations.list(ownerId).single().unreadCount).isZero()
    }
    @Test fun `opening or confirming an already read cached message does not wait for mailbox sync`() {
        val (ownerId,entry) = cachedIncoming()
        val body = MessageDetail(entry.summary.copy(unread=false),entry.summary.to,emptyList(),"cached read body",null,
            emptyList(),contentVersion=MAIL_CONTENT_VERSION)
        cache.cacheDetail(ownerId,entry.id,body)
        val syncing = CountDownLatch(1)
        val release = CountDownLatch(1)
        fake.beforeSnapshotReturn = {
            syncing.countDown()
            check(release.await(10,TimeUnit.SECONDS))
        }
        val sync = CompletableFuture.runAsync { conversations.sync(ownerId) }
        val opening = CompletableFuture.supplyAsync {
            check(syncing.await(5,TimeUnit.SECONDS))
            val contact = ConversationKeys.contact(entry.summary.from.email)
            val detail = conversations.detail(ownerId,contact,entry.id)
            conversations.markRead(ownerId,contact,entry.id)
            detail
        }
        try {
            val detail = opening.get(3,TimeUnit.SECONDS)
            assertThat(detail.bodyText).isEqualTo(body.bodyText)
            assertThat(detail.summary.unread).isFalse()
            assertThat(sync.isDone).isFalse()
            assertThat(fake.seenAccounts).isEmpty()
        } finally {
            release.countDown()
            CompletableFuture.allOf(sync,opening).get(5,TimeUnit.SECONDS)
        }
    }

    @Test fun `mark all read respects mailbox scope and keeps unconfirmed unread counts`() {
        val (ownerId,first) = cachedIncoming()
        val other = accountRepository.get(ownerId,add("other@example.test"))
        val second = cache.upsert(other,fake.messages(other,"INBOX",1).single())
        val trashed = cache.upsert(other,second.summary.copy(id=MessageIds(mapper).encode(MessageLocator(other.view.id,"Trash",1,2)),
            messageId="<trash@example.test>",inTrash=true))
        val path = "/api/v1/conversations/seen"
        fun request(accountId: String? = null) = mvc.perform(post(path).header("Authorization","Bearer $token")
            .contentType(MediaType.APPLICATION_JSON).content(mapper.writeValueAsString(MarkReadInput(accountId))))

        mvc.perform(post(path).contentType(MediaType.APPLICATION_JSON).content("{}")).andExpect(status().isUnauthorized)
        request("unknown-account").andExpect(status().isNotFound)
        request(first.summary.accountId).andExpect(status().isOk).andExpect(jsonPath("$.data.marked").value(1))
        assertThat(conversations.list(ownerId).single().unreadCount).isEqualTo(1)
        assertThat(fake.seenAccounts).containsExactly(first.summary.accountId)

        cache.flags(ownerId,first.id,unread=true)
        fake.seenAccounts.remove(first.summary.accountId)
        fake.failAccount = other.view.id
        request().andExpect(status().isOk).andExpect(jsonPath("$.data.marked").value(1))
            .andExpect(jsonPath("$.data.remaining").value(1))
        assertThat(cache.get(ownerId,first.id).summary.unread).isFalse()
        assertThat(cache.get(ownerId,second.id).summary.unread).isTrue()
        fake.failAccount = null
        request().andExpect(status().isOk).andExpect(jsonPath("$.data.marked").value(1))
        assertThat(conversations.list(ownerId).single().unreadCount).isZero()
        assertThat(cache.get(ownerId,trashed.id).summary.unread).isTrue()
    }

    @Test fun `opening a contact marks only that contacts mail across mailboxes and preserves failures`() {
        val (ownerId,first) = cachedIncoming()
        val other = accountRepository.get(ownerId,add("other@example.test"))
        val second = cache.upsert(other,fake.messages(other,"INBOX",1).single())
        val unrelated = cache.upsert(other,second.summary.copy(
            id=MessageIds(mapper).encode(MessageLocator(other.view.id,"INBOX",1,2)),
            messageId="<unrelated@example.test>",from=MailAddress("Other","another@example.test")))
        val trashed = cache.upsert(other,second.summary.copy(
            id=MessageIds(mapper).encode(MessageLocator(other.view.id,"Trash",1,3)),
            messageId="<trashed@example.test>",inTrash=true))
        val contact = ConversationKeys.contact(first.summary.from.email)
        val path = "/api/v1/conversations/$contact/seen"
        mvc.perform(post(path)).andExpect(status().isUnauthorized)
        fake.failAccount=other.view.id
        mvc.perform(post(path).header("Authorization","Bearer $token"))
            .andExpect(status().isOk).andExpect(jsonPath("$.data.marked").value(1))
            .andExpect(jsonPath("$.data.remaining").value(1))
        assertThat(cache.get(ownerId,first.id).summary.unread).isFalse()
        assertThat(cache.get(ownerId,second.id).summary.unread).isTrue()
        fake.failAccount=null
        mvc.perform(post(path).header("Authorization","Bearer $token"))
            .andExpect(status().isOk).andExpect(jsonPath("$.data.marked").value(1))
            .andExpect(jsonPath("$.data.remaining").value(0))
        assertThat(cache.get(ownerId,unrelated.id).summary.unread).isTrue()
        assertThat(cache.get(ownerId,trashed.id).summary.unread).isTrue()
        mvc.perform(post(path).header("Authorization","Bearer $token"))
            .andExpect(status().isOk).andExpect(jsonPath("$.data.marked").value(0))
    }

    @Test fun `failed provider read confirmation leaves cached unread count unchanged`() {
        val (ownerId,entry)=cachedIncoming()
        cache.cacheDetail(ownerId,entry.id,MessageDetail(entry.summary,entry.summary.to,emptyList(),"body",null,emptyList(),contentVersion=MAIL_CONTENT_VERSION))
        fake.failMutation=true
        assertThatThrownBy {conversations.detail(ownerId,ConversationKeys.contact(entry.summary.from.email),entry.id)}.isInstanceOf(ApiException::class.java)
        assertThat(cache.get(ownerId,entry.id).summary.unread).isTrue()
        assertThat(conversations.list(ownerId).single().unreadCount).isEqualTo(1)
    }
    @Test fun `body can be displayed without Seen and badge only clears after successful confirmation`() {
        val (ownerId,entry)=cachedIncoming()
        cache.cacheDetail(ownerId,entry.id,MessageDetail(entry.summary,entry.summary.to,emptyList(),"cached body",null,emptyList(),contentVersion=MAIL_CONTENT_VERSION))
        val seenPath=actionPath(entry,"seen")
        fake.failMutation=true
        mvc.perform(get(seenPath.removeSuffix("/seen")).param("markSeen","false").header("Authorization","Bearer $token"))
            .andExpect(status().isOk)
            .andExpect(jsonPath("$.data.bodyText").value("cached body"))
            .andExpect(jsonPath("$.data.summary.unread").value(true))
        mvc.perform(patch(seenPath).header("Authorization","Bearer $token")).andExpect(status().isBadGateway)
        assertThat(conversations.list(ownerId).single().unreadCount).isEqualTo(1)
        fake.failMutation=false
        mvc.perform(patch(seenPath).header("Authorization","Bearer $token")).andExpect(status().isOk)
        assertThat(conversations.list(ownerId).single().unreadCount).isZero()
    }
    @Test fun `timeline revalidation reuses unchanged bodies and serialized responses`() {
        val (ownerId,entry) = cachedIncoming()
        val body = MessageDetail(entry.summary,emptyList(),emptyList(),"Cached mail ".repeat(2000),null,
            emptyList(),contentVersion=MAIL_CONTENT_VERSION)
        cache.cacheDetail(ownerId,entry.id,body,updateSummary=false)
        val tracked = spy(mapper.copy())
        val service = ConversationService(accountRepository,mock(GatewayRegistry::class.java),
            MailCache(jdbc,tracked),mock(MailService::class.java))
        val requests = MockMvcBuilders.standaloneSetup(ConversationController(service,tracked)).build()
        val contact = ConversationKeys.contact(entry.summary.from.email)
        fun timeline() = get("/api/v1/conversations/$contact").requestAttr("mailisleOwner",Owner(ownerId,"tester"))
        fun detail() = get("/api/v1/conversations/$contact/messages/${entry.id}").param("markSeen","false")
            .requestAttr("mailisleOwner",Owner(ownerId,"tester"))
        fun decoded() = mockingDetails(tracked).invocations.count {
            it.method.name == "readValue" && it.arguments.getOrNull(1) == MessageDetail::class.java
        }
        fun encoded() = mockingDetails(tracked).invocations.count {
            it.method.name == "writeValueAsBytes" && (it.arguments[0] as? ApiResponse<*>)?.data is List<*>
        }
        fun encodedBodies() = mockingDetails(tracked).invocations.count {
            it.method.name == "writeValueAsBytes" && (it.arguments[0] as? ApiResponse<*>)?.data is MessageDetail
        }

        val first = requests.perform(timeline()).andExpect(status().isOk).andReturn().response
        val firstTag = requireNotNull(first.getHeader("ETag"))
        requests.perform(timeline().header("If-None-Match",firstTag)).andExpect(status().isNotModified)
            .andExpect(header().string("ETag",firstTag)).andExpect(content().bytes(byteArrayOf()))
        assertThat(decoded()).isEqualTo(1)
        assertThat(encoded()).isEqualTo(1)

        cache.flags(ownerId,entry.id,unread=false)
        val bodyResponse = requests.perform(detail()).andExpect(status().isOk)
            .andExpect(jsonPath("$.data.bodyText").value(body.bodyText))
            .andExpect(jsonPath("$.data.summary.unread").value(false)).andReturn().response
        val bodyTag = requireNotNull(bodyResponse.getHeader("ETag"))
        requests.perform(detail()).andExpect(status().isOk).andExpect(content().bytes(bodyResponse.contentAsByteArray))
        requests.perform(detail().header("If-None-Match",bodyTag)).andExpect(status().isNotModified)
            .andExpect(header().string("Cache-Control","no-store")).andExpect(content().bytes(byteArrayOf()))
        assertThat(encodedBodies()).isEqualTo(1)
        assertThat(decoded()).isEqualTo(1)

        val seen = requests.perform(timeline().header("If-None-Match",firstTag)).andExpect(status().isOk)
            .andExpect(jsonPath("$.data[0].detail.summary.unread").value(false)).andReturn().response
        assertThat(decoded()).isEqualTo(1)
        assertThat(encoded()).isEqualTo(2)

        val newBody = body.bodyText.replace('C','c')
        cache.cacheDetail(ownerId,entry.id,body.copy(bodyText=newBody),updateSummary=false)
        requests.perform(timeline().header("If-None-Match",requireNotNull(seen.getHeader("ETag"))))
            .andExpect(status().isOk).andExpect(jsonPath("$.data[0].detail.bodyText").value(newBody))
        assertThat(decoded()).isEqualTo(2)
        assertThat(encoded()).isEqualTo(3)

        val latestBody = "$newBody updated"
        cache.cacheDetail(ownerId,entry.id,body.copy(bodyText=latestBody),updateSummary=false)
        val updatedBody = requests.perform(detail().header("If-None-Match",bodyTag)).andExpect(status().isOk)
            .andExpect(jsonPath("$.data.bodyText").value(latestBody)).andReturn().response
        val updatedTag = requireNotNull(updatedBody.getHeader("ETag"))
        assertThat(decoded()).isEqualTo(3)

        cache.flags(ownerId,entry.id,unread=true)
        requests.perform(detail().header("If-None-Match",updatedTag)).andExpect(status().isOk)
            .andExpect(jsonPath("$.data.bodyText").value(latestBody))
            .andExpect(jsonPath("$.data.summary.unread").value(true))
        assertThat(decoded()).isEqualTo(3)
        assertThat(encodedBodies()).isEqualTo(3)
    }
    @Test fun `long conversations defer older and oversized cached bodies until requested`() {
        val (ownerId,first)=cachedIncoming()
        val account=accountRepository.get(ownerId,first.summary.accountId)
        val messages=listOf(first)+(1..23).map { offset ->
            cache.upsert(account,first.summary.copy(
                messageId="<timeline-$offset@example.test>",receivedAt=first.summary.receivedAt+offset,
            ))
        }
        val body="Cached mail content ".repeat(500)
        val oversized=messages.last()
        val largeHtml="<p>${"正文段落".repeat(6_000)}</p>"
        messages.forEach { entry ->
            cache.cacheDetail(ownerId,entry.id,MessageDetail(entry.summary,emptyList(),emptyList(),
                body,largeHtml.takeIf { entry.id == oversized.id },emptyList(),contentVersion=MAIL_CONTENT_VERSION))
        }
        val path="/api/v1/conversations/${ConversationKeys.contact(first.summary.from.email)}"
        val response=mvc.perform(get(path).header("Authorization","Bearer $token"))
            .andExpect(status().isOk).andExpect(header().string("Cache-Control", "no-store")).andReturn().response
        assertThat(response.contentAsByteArray.size).isLessThan(200_000)
        val timeline=mapper.readTree(response.contentAsByteArray)["data"].toList()
        assertThat(timeline.map { it["id"].asText() }).isEqualTo(messages.map { it.id })
        assertThat(timeline.take(8).none { it.hasNonNull("detail") }).isTrue()
        assertThat(timeline.subList(8,23).map { it.path("detail").path("bodyText").asText() }).containsOnly(body)
        assertThat(timeline.last().hasNonNull("detail")).isFalse()

        val tag = requireNotNull(response.getHeader("ETag"))
        mvc.perform(get(path).header("Authorization", "Bearer $token").header("If-None-Match", tag))
            .andExpect(status().isNotModified)
            .andExpect(content().bytes(byteArrayOf()))
        mvc.perform(get(path).header("If-None-Match", tag)).andExpect(status().isUnauthorized)

        val recent = messages[messages.lastIndex - 1]
        cache.flags(ownerId, recent.id, unread = false)
        mvc.perform(get(path).header("Authorization", "Bearer $token").header("If-None-Match", tag))
            .andExpect(status().isOk)
            .andExpect(jsonPath("$.data[22].summary.unread").value(false))
            .andExpect(jsonPath("$.data[22].detail.summary.unread").value(false))

        // This gateway has no remote detail. The older body still comes from the existing cache.
        mvc.perform(get("$path/messages/${first.id}").param("markSeen","false").header("Authorization","Bearer $token"))
            .andExpect(status().isOk)
            .andExpect(jsonPath("$.data.bodyText").value(body))
            .andExpect(jsonPath("$.data.summary.unread").value(true))
        mvc.perform(get("$path/messages/${oversized.id}").param("markSeen","false").header("Authorization","Bearer $token"))
            .andExpect(status().isOk)
            .andExpect(jsonPath("$.data.bodyHtml").value(largeHtml))
    }
    @Test fun `provider confirmed missing mail clears only its cache and returns gone to the client`() {
        val (ownerId,entry)=cachedIncoming()
        val second=add("second@example.test")
        val other=cache.upsert(accountRepository.get(ownerId,second),entry.summary.copy(accountId=second))
        cache.cacheDetail(ownerId,entry.id,MessageDetail(entry.summary,entry.summary.to,emptyList(),"cached body",null,emptyList(),contentVersion=MAIL_CONTENT_VERSION))
        fake.missingRemote=true
        mvc.perform(get(actionPath(entry,"unused").removeSuffix("/unused")).header("Authorization","Bearer $token"))
            .andExpect(status().isGone)
        assertThat(cache.list(ownerId).map { it.id }).containsExactly(other.id)
        assertThat(conversations.list(ownerId).single().unreadCount).isEqualTo(1)
        assertThat(fake.sendCount).isZero()
    }
    @Test fun `missing cache removal is locator owner and account scoped and preserves updated locations`() {
        val (ownerId,entry)=cachedIncoming()
        cache.removeMissing("another-owner",entry.summary.accountId,setOf(entry.summary.id))
        cache.removeMissing(ownerId,"another-account",setOf(entry.summary.id))
        cache.removeMissing("another-owner",entry)
        cache.removeMissing(ownerId,entry.copy(summary=entry.summary.copy(accountId="another-account")))
        assertThat(cache.get(ownerId,entry.id).summary.unread).isTrue()
        val account=accountRepository.get(ownerId,entry.summary.accountId)
        assertThat(cache.headers(ownerId,account.view.id)).containsKey(entry.summary.id)
        val relocated=cache.upsert(account,entry.summary.copy(id="new-locator",folder="Archive",unread=false))
        cache.removeMissing(ownerId,entry.summary.accountId,setOf(entry.summary.id))
        cache.removeMissing(ownerId,entry)
        assertThat(cache.get(ownerId,relocated.id).summary.id).isEqualTo("new-locator")
    }
    @Autowired lateinit var changeFeed: ChangeFeed
    @Autowired lateinit var maintenance: MailMaintenance

    @Test fun `change feed returns at once for a stale revision and waits for the next change`() {
        val (ownerId,entry)=cachedIncoming()
        val path="/api/v1/conversations/changes"
        fun revision(after: Long?) = mapper.readTree(mvc.perform(get(path).apply { if (after != null) param("after",after.toString()) }
            .header("Authorization","Bearer $token")).andExpect(status().isOk).andReturn().response.contentAsString)["data"]
        val first=revision(null)
        assertThat(first["live"].asBoolean()).isFalse()
        assertThat(first["fastPolling"].asBoolean()).isFalse()
        val current=first["revision"].asLong()
        assertThat(revision(current-1)["revision"].asLong()).isEqualTo(current)

        val waiting=CompletableFuture.supplyAsync { changeFeed.await(ownerId,current,10_000) }
        Thread.sleep(200)
        assertThat(waiting.isDone).isFalse()
        cache.flags(ownerId,entry.id,starred=true)
        assertThat(waiting.get(5,TimeUnit.SECONDS)).isGreaterThan(current)
        // Another owner's revision is independent.
        assertThat(changeFeed.await("someone-else",changeFeed.current("someone-else"),50))
            .isEqualTo(changeFeed.current("someone-else"))
        mvc.perform(get(path)).andExpect(status().isUnauthorized)
    }
    @Test fun `maintenance drops archived sent attachments and finished send records but keeps the only copies`() {
        val (ownerId,entry)=cachedIncoming()
        val now=System.currentTimeMillis()
        val old=now-SENT_ATTACHMENT_RETENTION_MS-1
        fun sent(id: String, locator: String, receivedAt: Long) {
            jdbc.update("""INSERT INTO mail_cache(id,owner_id,account_id,conversation_id,received_at,summary_json,detail_json,outgoing,participants_json)
                VALUES(?,?,?,?,?,?,'{"body":"cached"}',TRUE,'[]')""",id,ownerId,entry.summary.accountId,"sent",receivedAt,
                mapper.writeValueAsString(entry.summary.copy(id=locator,outgoing=true)))
            jdbc.update("INSERT INTO sent_attachment(request_id,part_index,cache_id,file_name,file_content) VALUES(?,0,?,'a.txt',?)",
                UUID.randomUUID().toString(),id,byteArrayOf(1,2,3))
        }
        sent("archived",entry.summary.id,old)
        sent("never-archived","local:${UUID.randomUUID()}",old)
        sent("recent",entry.summary.id,now)
        fun attempt(id: String, status: String, updatedAt: Long) = jdbc.update("""INSERT INTO send_attempt
            (id,owner_id,account_id,request_hash,delivery_status,sent_copy_saved,created_at,updated_at) VALUES(?,?,?,'h',?,FALSE,?,?)""",
            id,ownerId,entry.summary.accountId,status,updatedAt,updatedAt)
        val stale=now-SEND_ATTEMPT_RETENTION_MS-1
        attempt("old-sent","SENT",stale)
        attempt("old-unknown","UNKNOWN",stale)
        attempt("new-sent","SENT",now)
        attempt("draft-revision","SENT",stale)
        jdbc.update("""INSERT INTO mail_draft(id,owner_id,account_id,slot,revision,updated_at) VALUES(?,?,?,'draft','draft-revision',?)""",
            UUID.randomUUID().toString(),ownerId,entry.summary.accountId,now)

        val report=maintenance.run(now)

        assertThat(report.sentAttachments).isEqualTo(1)
        assertThat(report.sendAttempts).isEqualTo(1)
        assertThat(jdbc.queryForList("SELECT cache_id FROM sent_attachment ORDER BY cache_id",String::class.java))
            .containsExactly("never-archived","recent")
        assertThat(jdbc.queryForObject("SELECT detail_json FROM mail_cache WHERE id='archived'",String::class.java)).isNull()
        assertThat(jdbc.queryForObject("SELECT detail_json FROM mail_cache WHERE id='never-archived'",String::class.java)).isNotNull()
        assertThat(jdbc.queryForList("SELECT id FROM send_attempt ORDER BY id",String::class.java))
            .containsExactly("draft-revision","new-sent","old-unknown")
        assertThat(maintenance.run(now)).isEqualTo(MaintenanceReport(0,0,0,0))
    }
    @Test fun `contact timelines reach mail older than the recent cache window`() {
        val (ownerId,entry)=cachedIncoming()
        val newer=mapper.writeValueAsString(entry.summary.copy(id="other-sender",from=MailAddress("Other","other@example.test")))
        jdbc.batchUpdate("""INSERT INTO mail_cache
            (id,owner_id,account_id,conversation_id,received_at,summary_json,outgoing,participants_json)
            VALUES(?,?,?,?,?,?,FALSE,'[]')""",
            (1..5000).map { index ->
                arrayOf<Any>("newer-$index",ownerId,entry.summary.accountId,"other",entry.summary.receivedAt+index,newer)
            },
        )
        val contact=ConversationKeys.contact(entry.summary.from.email)

        assertThat(conversations.messages(ownerId,contact).map { it.id }).containsExactly(entry.id)
        // Rows written without the index are found once the startup backfill indexes them.
        assertThat(conversations.messages(ownerId,ConversationKeys.contact("other@example.test"))).isEmpty()
        assertThat(cache.indexMissingContacts()).isEqualTo(5000)
        assertThat(cache.indexMissingContacts()).isZero()
        assertThat(conversations.messages(ownerId,ConversationKeys.contact("other@example.test"))).hasSize(100)
    }
    @Test fun `contact timelines skip trashed candidates and keep filling the page`() {
        val (ownerId,entry)=cachedIncoming()
        val account=accountRepository.get(ownerId,entry.summary.accountId)
        val mails=(1..150).map { index ->
            cache.upsert(account,entry.summary.copy(id="page-$index",messageId="<page-$index@test>",
                receivedAt=entry.summary.receivedAt+index))
        }
        mails.takeLast(40).forEach { cache.flags(ownerId,it.id,inTrash=true) }

        val timeline=conversations.messages(ownerId,ConversationKeys.contact(entry.summary.from.email))

        // The newest 40 are trashed, so the first index page is not enough to fill 100.
        assertThat(timeline).hasSize(100)
        assertThat(timeline.first().id).isEqualTo(mails[10].id)
        assertThat(timeline.last().id).isEqualTo(mails[109].id)
        assertThat(timeline.none { it.summary.inTrash }).isTrue()
    }
    @Test fun `unread timeline and earlier cursor keep equal timestamp messages separate`() {
        val (ownerId,entry) = cachedIncoming()
        val account = accountRepository.get(ownerId,entry.summary.accountId)
        val contact = ConversationKeys.contact(entry.summary.from.email)
        val originals = (1..35).map { index ->
            cache.upsert(account,entry.summary.copy(id="older-$index",messageId="<older-$index@test>",unread=false))
        }
        val ids = (originals + entry).map { it.id }
        fun page(view: String, cursor: com.fasterxml.jackson.databind.JsonNode? = null) = mapper.readTree(
            mvc.perform(get("/api/v1/conversations/$contact").param("view",view).apply {
                if (cursor != null) {
                    param("beforeAt",cursor["at"].asText())
                    param("beforeId",cursor["id"].asText())
                }
            }.header("Authorization","Bearer $token")).andExpect(status().isOk).andReturn().response.contentAsString
        )["data"]
        assertThat(page("unread")["entries"].map { it["id"].asText() }).containsExactly(entry.id)
        val first = page("earlier")
        val second = page("earlier",first["next"])
        assertThat(first["entries"]).hasSize(30)
        assertThat(second["next"].isNull).isTrue()
        assertThat((first["entries"].toList() + second["entries"].toList()).map { it["id"].asText() })
            .containsExactlyInAnyOrderElementsOf(ids)
    }
    @Test fun `removing an alias shows earlier mail sent to it under that address`() {
        val (ownerId,entry)=cachedIncoming()
        val account=accountRepository.get(ownerId,entry.summary.accountId)
        val alias=Identity("old-alias@example.test","旧别名")
        accountRepository.save(StoredAccount(ownerId,account.view.copy(identities=account.view.identities+alias),
            account.encryptedSecret),updating=true)
        val withAlias=accountRepository.get(ownerId,account.view.id)
        val sent=cache.upsert(withAlias,entry.summary.copy(id="to-alias",messageId="<to-alias@test>",outgoing=true,
            to=listOf(MailAddress(alias.name,alias.email),MailAddress("Friend","friend@example.test"))))
        val aliasContact=ConversationKeys.contact(alias.email)
        // While the alias is the owner's own address, this mail belongs only to the other recipient.
        assertThat(conversations.messages(ownerId,aliasContact)).isEmpty()
        assertThat(conversations.messages(ownerId,ConversationKeys.contact("friend@example.test")).map { it.id })
            .containsExactly(sent.id)

        accountRepository.save(StoredAccount(ownerId,account.view,account.encryptedSecret),updating=true)

        assertThat(conversations.messages(ownerId,aliasContact).map { it.id }).containsExactly(sent.id)
    }
    @Test fun `recent conversation responses are reused while switching between them`() {
        val (ownerId,entry)=cachedIncoming()
        val account=accountRepository.get(ownerId,entry.summary.accountId)
        cache.upsert(account,entry.summary.copy(id="second-contact",messageId="<second-contact@test>",
            from=MailAddress("Second","second@example.test")))
        val tracked=spy(mapper.copy())
        val requests=MockMvcBuilders.standaloneSetup(ConversationController(conversations,tracked)).build()
        fun open(email: String) = requests.perform(get("/api/v1/conversations/${ConversationKeys.contact(email)}")
            .requestAttr("mailisleOwner",Owner(ownerId,"tester"))).andExpect(status().isOk)
        fun encoded() = mockingDetails(tracked).invocations.count { it.method.name == "writeValueAsBytes" }

        repeat(3) {
            open(entry.summary.from.email)
            open("second@example.test")
        }

        assertThat(encoded()).isEqualTo(2)
    }
    @Test fun `opening missing historical mail removes it beyond the recent cache window`() {
        val (ownerId,entry)=cachedIncoming()
        val otherSummary=mapper.writeValueAsString(entry.summary.copy(id="other-locator"))
        jdbc.batchUpdate("""INSERT INTO mail_cache
            (id,owner_id,account_id,conversation_id,received_at,summary_json,outgoing,participants_json)
            VALUES(?,?,?,?,?,?,FALSE,'[]')""",
            (1..5000).map { index ->
                arrayOf<Any>("fixture-$index",ownerId,entry.summary.accountId,entry.conversationId,
                    entry.summary.receivedAt+index,otherSummary)
            },
        )
        cache.cacheDetail(ownerId,entry.id,MessageDetail(entry.summary,emptyList(),emptyList(),
            "cached body",null,emptyList(),contentVersion=MAIL_CONTENT_VERSION))
        fake.missingRemote=true
        mvc.perform(get(actionPath(entry,"unused").removeSuffix("/unused")).header("Authorization","Bearer $token"))
            .andExpect(status().isGone)
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM mail_cache WHERE owner_id=?",Long::class.java,ownerId))
            .isEqualTo(5000L)
        mvc.perform(get(actionPath(entry,"unused").removeSuffix("/unused")).header("Authorization","Bearer $token"))
            .andExpect(status().isNotFound)
    }
    @Test fun `sync removes only provider confirmed missing cache and never treats a partial window or failure as deletion`() {
        val (ownerId,entry)=cachedIncoming()
        val account=accountRepository.get(ownerId,entry.summary.accountId)
        val another=cache.upsert(account,entry.summary.copy(id="other-missing",messageId="<other@test>"))
        val local=cache.upsert(account,entry.summary.copy(id="local:pending",messageId="<local@test>",outgoing=true))
        fake.trashedAccounts.add(entry.summary.accountId) // Empty recent window alone is not proof.
        conversations.sync(ownerId)
        assertThat(cache.get(ownerId,entry.id).summary.unread).isTrue()
        fake.missingLocators=setOf(entry.summary.id,another.summary.id,local.summary.id)
        fake.failAccount=entry.summary.accountId
        assertThat(conversations.sync(ownerId).failures).hasSize(1)
        assertThat(cache.get(ownerId,entry.id).summary.unread).isTrue()
        fake.failAccount=null
        assertThat(conversations.sync(ownerId).failures).isEmpty()
        assertThat(cache.list(ownerId).map { it.id }).containsExactly(local.id)
        assertThat(accountRepository.list(ownerId)).hasSize(1)
        assertThat(fake.sendCount).isZero()
    }
    @Test fun `mailbox discovery requires login and returns presets without credentials`() {
        val body = mapper.writeValueAsBytes(mapOf("email" to "person@qq.com"))
        mvc.perform(post("/api/v1/providers/discover").contentType(MediaType.APPLICATION_JSON).content(body)).andExpect(status().isUnauthorized)
        val response = mvc.perform(post("/api/v1/providers/discover").header("Authorization", "Bearer $token")
            .contentType(MediaType.APPLICATION_JSON).content(body)).andExpect(status().isOk).andReturn().response.contentAsString
        assertThat(mapper.readTree(response)["data"]["provider"]["imap"]["host"].asText()).isEqualTo("imap.qq.com")
        assertThat(response).doesNotContain("secret", "password", "token")
    }

    @Test fun `independent providers sync while Gmail route accounts wait in order`() {
        val slow = add()
        val sameRoute = add("same-route@example.test")
        val fast = add("fast@example.test")
        val laterFast = add("later-fast@example.test")
        val ownerId = jdbc.queryForObject("SELECT id FROM app_owner",String::class.java)!!
        listOf(slow,sameRoute,fast,laterFast).forEachIndexed { index,id ->
            jdbc.update("UPDATE mail_account SET created_at=? WHERE id=?",index,id)
        }
        jdbc.update("UPDATE mail_account SET imap_host='imap.gmail.com',imap_port=993,imap_security='TLS' WHERE id=?",slow)
        jdbc.update("UPDATE mail_account SET smtp_host='smtp.gmail.com',smtp_port=465,smtp_security='TLS' WHERE id=?",sameRoute)
        jdbc.update("UPDATE mail_account SET imap_host='127.0.0.1' WHERE id IN (?,?)",fast,laterFast)

        val slowStarted = CountDownLatch(1)
        val releaseSlow = CountDownLatch(1)
        val sameRouteStarted = CountDownLatch(1)
        val laterFastStarted = CountDownLatch(1)
        fake.beforeSnapshotReturn = { account ->
            when (account.view.id) {
                slow -> {
                    slowStarted.countDown()
                    check(releaseSlow.await(5,TimeUnit.SECONDS))
                }
                sameRoute -> sameRouteStarted.countDown()
                laterFast -> laterFastStarted.countDown()
            }
        }
        val pending = CompletableFuture.supplyAsync { conversations.sync(ownerId) }
        try {
            assertThat(slowStarted.await(2,TimeUnit.SECONDS)).isTrue()
            assertThat(laterFastStarted.await(2,TimeUnit.SECONDS)).isTrue()
            assertThat(cache.list(ownerId).map { it.summary.accountId }).contains(fast)
            assertThat(sameRouteStarted.count).isEqualTo(1L)
            assertThat(conversations.sync(ownerId).syncing).isTrue()
        } finally {
            releaseSlow.countDown()
        }
        assertThat(pending.get(5,TimeUnit.SECONDS).failures).isEmpty()
        assertThat(cache.list(ownerId).map { it.summary.accountId }).containsExactlyInAnyOrder(slow,sameRoute,fast,laterFast)
    }

    @Test fun `background sync publishes inbox mail before a slow maintenance phase and joins across devices`() {
        val accountId = add()
        val ownerId = jdbc.queryForObject("SELECT id FROM app_owner",String::class.java)!!
        val published = CountDownLatch(1)
        val release = CountDownLatch(1)
        fake.afterInboxPublish = {
            published.countDown()
            check(release.await(5,TimeUnit.SECONDS))
        }
        mvc.perform(get("/api/v1/conversations/sync")).andExpect(status().isUnauthorized)
        mvc.perform(post("/api/v1/conversations/sync?background=true")).andExpect(status().isUnauthorized)
        val started = conversations.startSync(ownerId)
        try {
            assertThat(started.syncing).isTrue()
            assertThat(published.await(2,TimeUnit.SECONDS)).isTrue()
            val progress = conversations.syncStatus(ownerId)
            assertThat(progress.syncing).isTrue()
            assertThat(progress.revision).isGreaterThan(started.revision!!)
            assertThat(conversations.list(ownerId).single().accountId).isEqualTo(accountId)
            assertThat(conversations.startSync(ownerId)).isEqualTo(progress)
        } finally { release.countDown() }
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
        while (conversations.syncStatus(ownerId).syncing && System.nanoTime() < deadline) Thread.sleep(10)
        assertThat(conversations.syncStatus(ownerId).syncing).isFalse()
        assertThat(conversations.syncStatus(ownerId).failures).isEmpty()
    }

    @Test fun `uncached read only body bypasses a busy mailbox lock and preserves current flags`() {
        val (ownerId,entry) = cachedIncoming()
        val locks = MailboxLocks()
        val mail = mock(MailService::class.java)
        `when`(mail.detail(ownerId,entry.summary.id)).thenReturn(MessageDetail(entry.summary.copy(unread=false),
            emptyList(),emptyList(),"ready without waiting",null,emptyList(),contentVersion=MAIL_CONTENT_VERSION))
        val service = ConversationService(accountRepository,mock(GatewayRegistry::class.java),cache,mail,locks)
        val busy = CountDownLatch(1)
        val release = CountDownLatch(1)
        val locked = CompletableFuture.runAsync {
            locks.withAccount(entry.summary.accountId) { busy.countDown();check(release.await(5,TimeUnit.SECONDS)) }
        }
        try {
            assertThat(busy.await(2,TimeUnit.SECONDS)).isTrue()
            cache.flags(ownerId,entry.id,starred=true)
            val read = CompletableFuture.supplyAsync {
                service.detail(ownerId,ConversationKeys.contact(entry.summary.from.email),entry.id,markSeen=false)
            }.get(2,TimeUnit.SECONDS)
            assertThat(read.bodyText).isEqualTo("ready without waiting")
            assertThat(read.summary.unread).isTrue()
            assertThat(read.summary.starred).isTrue()
            assertThat(cache.get(ownerId,entry.id).summary).isEqualTo(read.summary)
        } finally { release.countDown();locked.get(3,TimeUnit.SECONDS) }
    }

    @Test fun `another device can join an active sync and removal cannot be undone by its late snapshot`() {
        val (ownerId,entry)=cachedIncoming()
        val fetched=java.util.concurrent.CountDownLatch(1);val release=java.util.concurrent.CountDownLatch(1)
        fake.beforeSnapshotReturn={fetched.countDown();check(release.await(5,java.util.concurrent.TimeUnit.SECONDS))}
        val sync=java.util.concurrent.CompletableFuture.runAsync {conversations.sync(ownerId)}
        check(fetched.await(3,java.util.concurrent.TimeUnit.SECONDS))
        assertThat(conversations.sync(ownerId).syncing).isTrue()
        val remove=java.util.concurrent.CompletableFuture.runAsync {
            mvc.perform(delete("/api/v1/accounts/${entry.summary.accountId}").header("Authorization","Bearer $token")).andExpect(status().isOk)
        }
        try {
            assertThatThrownBy {remove.get(100,java.util.concurrent.TimeUnit.MILLISECONDS)}.isInstanceOf(java.util.concurrent.TimeoutException::class.java)
        } finally {release.countDown()}
        sync.get(5,java.util.concurrent.TimeUnit.SECONDS);remove.get(5,java.util.concurrent.TimeUnit.SECONDS)
        assertThat(accountRepository.list(ownerId)).isEmpty()
        assertThat(cache.list(ownerId)).isEmpty()
    }

    @Test fun `authentication and logout protect the API`() {
        mvc.perform(get("/api/v1/accounts")).andExpect(status().isUnauthorized)
        mvc.perform(get("/api/v1/accounts").header("Authorization","Bearer $token")).andExpect(status().isOk)
        val stored=jdbc.queryForObject("SELECT token_hash FROM app_session",String::class.java)
        assertThat(stored).isNotEqualTo(token)
        mvc.perform(post("/api/v1/auth/logout").header("Authorization","Bearer $token")).andExpect(status().isOk)
        mvc.perform(get("/api/v1/accounts").header("Authorization","Bearer $token")).andExpect(status().isUnauthorized)
    }
    @Test fun `mail credentials are encrypted and persisted`() {
        add()
        val encrypted=jdbc.queryForObject("SELECT secret_cipher FROM mail_account",String::class.java)
        assertThat(encrypted).doesNotContain("private-mail-secret")
        mvc.perform(get("/api/v1/accounts").header("Authorization","Bearer $token")).andExpect(status().isOk)
        assertThat(jdbc.queryForObject("SELECT password_hash FROM app_owner",String::class.java)).doesNotContain("test-password-long")
    }
    @Test fun `repeating a send request never resends the email`() {
        val body=mapper.writeValueAsString(sendBody(add()))
        repeat(2){mvc.perform(post("/api/v1/send").header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON).content(body)).andExpect(status().isOk)}
        assertThat(fake.sendCount).isEqualTo(1)
    }
    @Test fun `ambiguous SMTP delivery is retained and never retried automatically`() {
        val body=mapper.writeValueAsString(sendBody(add()))
        fake.ambiguous=true
        repeat(2){mvc.perform(post("/api/v1/send").header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON).content(body)).andExpect(status().isAccepted)}
        assertThat(fake.sendCount).isEqualTo(1)
        assertThat(jdbc.queryForObject("SELECT delivery_status FROM send_attempt",String::class.java)).isEqualTo("UNKNOWN")
    }
    @Test fun `a scoped inbox decodes account configuration once and reports mailbox failures`() {
        val accountId = add()
        val ownerId = jdbc.queryForObject("SELECT id FROM app_owner",String::class.java)!!
        val trackedMapper = spy(mapper.copy())
        val trackedAccounts = AccountRepository(jdbc,trackedMapper)
        val service = MailService(trackedAccounts,GatewayRegistry(listOf(fake)),MessageIds(mapper),cache)
        assertThat(service.inbox(ownerId,accountId,"INBOX",50).messages.single().accountId).isEqualTo(accountId)
        val configurationReads = mockingDetails(trackedMapper).invocations.count {
            it.method.name == "readValue" && it.arguments.getOrNull(1) is TypeReference<*>
        }
        assertThat(configurationReads).isEqualTo(1)

        fake.failAccount = accountId
        val failed = service.inbox(ownerId,accountId,"INBOX",50)
        assertThat(failed.messages).isEmpty()
        assertThat(failed.failures.single().accountId).isEqualTo(accountId)
        assertThatThrownBy { service.inbox("another-owner",accountId,"INBOX",50) }
            .isInstanceOf(ApiException::class.java).hasMessage("邮箱账户不存在")
    }

    @Test fun `unified inbox reads an independent provider while a slow mailbox is timing out`() {
        val slow = add("slow@example.test")
        val fast = add("fast@example.test")
        jdbc.update("UPDATE mail_account SET created_at=1 WHERE id=?",slow)
        jdbc.update("UPDATE mail_account SET created_at=2,imap_host='127.0.0.1' WHERE id=?",fast)
        val slowStarted = CountDownLatch(1)
        val fastStarted = CountDownLatch(1)
        val releaseSlow = CountDownLatch(1)
        fake.beforeSnapshotReturn = { account ->
            if (account.view.id == slow) {
                slowStarted.countDown()
                check(releaseSlow.await(5,TimeUnit.SECONDS))
                throw ApiException(502,"邮箱连接超时")
            }
            fastStarted.countDown()
        }
        val pending = CompletableFuture.supplyAsync {
            mvc.perform(get("/api/v1/messages").header("Authorization","Bearer $token")).andExpect(status().isOk).andReturn()
        }
        try {
            assertThat(slowStarted.await(2,TimeUnit.SECONDS)).isTrue()
            assertThat(fastStarted.await(2,TimeUnit.SECONDS)).isTrue()
        } finally {
            releaseSlow.countDown()
        }
        val response = pending.get(5,TimeUnit.SECONDS)
        val data = mapper.readTree(response.response.contentAsString)["data"]
        assertThat(data["messages"].map { it.path("accountId").asText() }).containsExactly(fast)
        assertThat(data["failures"].map { it.path("accountId").asText() }).containsExactly(slow)
    }
    @Test fun `unsupported JMAP is not advertised as implemented`() {
        val response=mvc.perform(get("/api/v1/system/capabilities").header("Authorization","Bearer $token")).andExpect(status().isOk).andReturn()
        assertThat(mapper.readTree(response.response.contentAsString)["data"]["jmap"].asBoolean()).isFalse()
    }
    @Test fun `deleting an account only removes application configuration`() {
        val id=add()
        mvc.perform(delete("/api/v1/accounts/$id").header("Authorization","Bearer $token")).andExpect(status().isOk)
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM mail_account",Int::class.java)).isZero()
        assertThat(fake.sendCount).isZero()
    }

    private fun startOAuth(): Pair<String,String> {
        val response=mvc.perform(post("/api/v1/oauth/flows").header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON)
            .content("""{"provider":"google","email":"alice@example.test"}""")).andExpect(status().isOk).andReturn()
        val data=mapper.readTree(response.response.contentAsString)["data"]
        val query=java.net.URI(data["authorizationUrl"].asText()).rawQuery.split('&').associate {
            val p=it.split('=',limit=2);p[0] to java.net.URLDecoder.decode(p[1],Charsets.UTF_8)
        }
        assertThat(query["code_challenge_method"]).isEqualTo("S256")
        assertThat(query["scope"]).isEqualTo("https://mail.google.com/")
        assertThat(query["prompt"]).isEqualTo("select_account consent")
        assertThat(query["access_type"]).isEqualTo("offline")
        return data["id"].asText() to query.getValue("state")
    }
    private fun callback(state: String) = mvc.perform(get("/api/v1/oauth/callback/google").param("state",state).param("code","test-code"))
    @Test fun `OAuth callbacks without state are bad requests and do not expose authorization codes`() {
        for (provider in listOf("google", "microsoft")) {
            val response = mvc.perform(get("/api/v1/oauth/callback/$provider").param("code", "private-authorization-code"))
                .andExpect(status().isBadRequest).andReturn().response.contentAsString
            assertThat(response).doesNotContain("private-authorization-code")
        }
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM oauth_grant", Int::class.java)).isZero()
    }
    @Test fun `OAuth callback is single use and refresh tokens stay encrypted`() {
        val (id,state)=startOAuth()
        callback(state).andExpect(status().isOk)
        callback(state).andExpect(status().isConflict)
        val response=mvc.perform(get("/api/v1/oauth/flows/$id").header("Authorization","Bearer $token")).andExpect(status().isOk).andReturn()
        assertThat(response.response.contentAsString).contains("SUCCEEDED").doesNotContain("test-access","test-refresh","test-client-secret")
        val row=jdbc.queryForMap("SELECT * FROM oauth_grant")
        assertThat(row["access_cipher"] as String).doesNotContain("test-access")
        assertThat(row["refresh_cipher"] as String).doesNotContain("test-refresh")
        assertThat(remote.lastFields["code_verifier"]).hasSizeBetween(43,128)
        assertThat(jdbc.queryForObject("SELECT verifier_cipher FROM oauth_flow WHERE id=?",String::class.java,id)).isEmpty()
        assertThatThrownBy { oauthService.status("other-owner",id) }.isInstanceOf(ApiException::class.java)
    }
    @Test fun `OAuth rejects forged expired and cancelled callbacks before token exchange`() {
        callback("unknown-state-that-is-long-enough-to-pass-length").andExpect(status().isBadRequest)
        val (id,state)=startOAuth()
        jdbc.update("UPDATE oauth_flow SET expires_at=0 WHERE id=?",id)
        callback(state).andExpect(status().isConflict)
        val (cancelId,cancelState)=startOAuth()
        mvc.perform(delete("/api/v1/oauth/flows/$cancelId").header("Authorization","Bearer $token")).andExpect(status().isOk)
        callback(cancelState).andExpect(status().isConflict)
        assertThat(remote.calls).isZero()
    }
    @Test fun `OAuth refresh is serialized and rotated token is retained`() {
        val (_,state)=startOAuth();callback(state).andExpect(status().isOk)
        val row=jdbc.queryForMap("SELECT owner_id,account_id FROM oauth_grant")
        val account=accountRepository.get(row["owner_id"] as String,row["account_id"] as String)
        jdbc.update("UPDATE oauth_grant SET expires_at=0")
        val calls=(1..6).map { java.util.concurrent.CompletableFuture.supplyAsync {tokenStore.credential(account)} }
        assertThat(calls.map {it.get()}).containsOnly("test-access-2")
        assertThat(remote.calls).isEqualTo(2)
        assertThat(remote.lastFields["refresh_token"]).isEqualTo("test-refresh-1")
        assertThat(jdbc.queryForObject("SELECT refresh_cipher FROM oauth_grant",String::class.java)).doesNotContain("test-refresh-2")
    }
    @Test fun `incoming and submitted messages share a conversation before IMAP sent copy appears`() {
        val id=add()
        mvc.perform(post("/api/v1/conversations/sync").header("Authorization","Bearer $token")).andExpect(status().isOk)
        val body=sendBody(id).toMutableMap().apply { put("to",listOf("sender@example.test")) }
        mvc.perform(post("/api/v1/send").header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON).content(mapper.writeValueAsString(body))).andExpect(status().isOk)
        val response=mvc.perform(get("/api/v1/conversations").header("Authorization","Bearer $token")).andExpect(status().isOk).andReturn()
        val chats=mapper.readTree(response.response.contentAsString)["data"]
        assertThat(chats.size()).isEqualTo(1);assertThat(chats[0]["messageCount"].asInt()).isEqualTo(2)
        val conversation=chats[0]["id"].asText()
        val messages=mvc.perform(get("/api/v1/conversations/$conversation").header("Authorization","Bearer $token")).andExpect(status().isOk).andReturn()
        assertThat(messages.response.contentAsString).contains("body","\"outgoing\":true","\"outgoing\":false")
        assertThat(fake.sendCount).isEqualTo(1)
    }
    @Test fun `legacy cache preserves copies while contact view merges accounts and recipient sets`() {
        val id=add();val ownerId=jdbc.queryForObject("SELECT id FROM app_owner",String::class.java)!!
        val account=accountRepository.get(ownerId,id)
        val base=fake.messages(account,"INBOX",10).first()
        cache.upsert(account,base)
        cache.upsert(account,base.copy(id="another-folder-id",folder="Sent"))
        assertThat(cache.list(ownerId)).hasSize(1)
        cache.upsert(account,base.copy(id="group",messageId="<group@test>",cc=listOf(MailAddress("Bob","bob@example.test"))))
        assertThat(cache.list(ownerId).map {it.conversationId}.distinct()).hasSize(2)
        val other=accountRepository.get(ownerId,add("second@example.test"))
        cache.upsert(other,base.copy(accountId=other.view.id,accountEmail=other.view.email,to=listOf(MailAddress("",other.view.email))))
        assertThat(cache.list(ownerId).map {it.conversationId}.distinct()).hasSize(3)
        val aliased=account.view.copy(identities=account.view.identities+Identity("alias@example.test"))
        assertThat(ConversationKeys.participants(aliased,base.copy(cc=listOf(MailAddress("", "alias@example.test"))))).containsExactly(base.from)
        val chats = mapper.readTree(mvc.perform(get("/api/v1/conversations").header("Authorization","Bearer $token"))
            .andExpect(status().isOk).andReturn().response.contentAsString)["data"]
        assertThat(chats.size()).isEqualTo(1)
        assertThat(chats[0]["participants"].size()).isEqualTo(1)
        assertThat(chats[0]["accountIds"].size()).isEqualTo(2)
        assertThat(chats[0]["messageCount"].asInt()).isEqualTo(3)
        assertThat(chats[0]["unreadByAccount"][id].asInt()).isEqualTo(1)
        assertThat(chats[0]["unreadByAccount"][other.view.id].asInt()).isEqualTo(1)
        assertThat(chats[0]["id"].asText()).isEqualTo(ConversationKeys.contact(base.from.email))
    }
    @Test fun `conversation reads reuse only unchanged summaries from the previous list`() {
        val (ownerId,entry) = cachedIncoming()
        val account = accountRepository.get(ownerId,entry.summary.accountId)
        val other = cache.upsert(account,entry.summary.copy(id="second-locator",messageId="<second@example.test>",
            receivedAt=entry.summary.receivedAt+1))
        val trackingMapper = spy(mapper.copy())
        val trackedCache = MailCache(jdbc,trackingMapper)
        val service = ConversationService(accountRepository,mock(GatewayRegistry::class.java),
            trackedCache,mock(MailService::class.java))
        fun decoded() = mockingDetails(trackingMapper).invocations.count {
            it.method.name == "readValue" && it.arguments.getOrNull(1) == MessageSummary::class.java
        }

        // The list counts from the index and decodes only the contact's newest summary.
        val initial = service.list(ownerId).single()
        assertThat(initial.unreadCount).isEqualTo(2)
        assertThat(decoded()).isEqualTo(1)
        assertThat(service.list(ownerId)).containsExactly(initial)
        assertThat(decoded()).isEqualTo(1)
        // Opening the contact reuses the newest summary and decodes only the older one.
        assertThat(service.messages(ownerId,initial.id).map { it.id }).containsExactly(entry.id,other.id)
        assertThat(decoded()).isEqualTo(2)
        trackedCache.upsert(account,other.summary)
        assertThat(decoded()).isEqualTo(2)

        cache.flags(ownerId,other.id,unread=false)
        assertThat(service.list(ownerId).single().unreadCount).isEqualTo(1)
        assertThat(decoded()).isEqualTo(3)
        assertThat(service.messages(ownerId,initial.id).single { it.id == other.id }.summary.unread).isFalse()
        assertThat(decoded()).isEqualTo(4)
    }

    @Test fun `opening a contact stops decoding once the latest hundred matching messages are found`() {
        val (ownerId,first) = cachedIncoming()
        val primary = accountRepository.get(ownerId,first.summary.accountId)
        val secondary = accountRepository.get(ownerId,add("second@example.test"))
        val latest = (1..102).map { offset ->
            val account = if (offset % 2 == 0) secondary else primary
            cache.upsert(account,first.summary.copy(
                accountId=account.view.id,accountEmail=account.view.email,
                messageId="<message-$offset@example.test>",receivedAt=first.summary.receivedAt+offset,
            ))
        }
        cache.upsert(primary,first.summary.copy(messageId="<other@example.test>",receivedAt=first.summary.receivedAt+103,
            from=MailAddress("Other","other@example.test")))
        cache.upsert(primary,first.summary.copy(messageId="<trash@example.test>",receivedAt=first.summary.receivedAt+104,inTrash=true))
        val newest = latest.last()
        cache.cacheDetail(ownerId,newest.id,MessageDetail(newest.summary,emptyList(),emptyList(),"cached body",null,
            emptyList(),messageId="<old-id@example.test>"))
        cache.flags(ownerId,newest.id,starred=true,unread=false)

        val trackingMapper = spy(mapper.copy())
        val service = ConversationService(accountRepository,mock(GatewayRegistry::class.java),
            MailCache(jdbc,trackingMapper),mock(MailService::class.java))
        val contact = ConversationKeys.contact(first.summary.from.email)
        val messages = service.messages(ownerId,contact)

        assertThat(messages.map { it.id }).isEqualTo(latest.takeLast(100).map { it.id })
        assertThat(messages.map { it.summary.accountId }.distinct()).containsExactlyInAnyOrder(primary.view.id,secondary.view.id)
        val cachedBody = requireNotNull(messages.last().detail)
        assertThat(cachedBody.bodyText).isEqualTo("cached body")
        assertThat(cachedBody.summary).isEqualTo(messages.last().summary)
        assertThat(cachedBody.summary.starred).isTrue()
        assertThat(cachedBody.summary.unread).isFalse()
        assertThat(cachedBody.messageId).isEqualTo(newest.summary.messageId)
        val decoded = mockingDetails(trackingMapper).invocations.count {
            it.method.name == "readValue" && it.arguments.getOrNull(1) == MessageSummary::class.java
        }
        // The bounded scan sees 100 matches and two skipped rows.
        assertThat(decoded).isLessThanOrEqualTo(102)
        assertThat(service.list(ownerId).single { it.id == contact }.messageCount).isEqualTo(103)
        assertThat(mockingDetails(trackingMapper).invocations.none {
            it.method.name == "readValue" && it.arguments.getOrNull(1) is TypeReference<*>
        }).isTrue()
    }

    @Test fun `outgoing recipients have individual contacts and contact routes reject unrelated messages`() {
        val id=add();val owner=jdbc.queryForObject("SELECT id FROM app_owner",String::class.java)!!
        val account=accountRepository.get(owner,id)
        val summary=MessageSummary("local",id,account.view.name,account.view.email,"Sent","one mail",
            MailAddress("",account.view.email),100,false,to=listOf(MailAddress("Alice","CAROL@example.test")),
            cc=listOf(MailAddress("Bob","bob@example.test")),bcc=listOf(MailAddress("Secret","secret@example.test")),
            messageId="<multi@test>",outgoing=true)
        val entry=cache.upsert(account,summary)
        val chats=mapper.readTree(mvc.perform(get("/api/v1/conversations").header("Authorization","Bearer $token"))
            .andExpect(status().isOk).andReturn().response.contentAsString)["data"]
        assertThat(chats.size()).isEqualTo(3)
        assertThat(chats.map { it["participants"].size() }).containsOnly(1)
        assertThat(chats.map { it["blindCopy"].asBoolean() }).containsOnly(false)
        assertThat(chats.map { it["participants"][0]["email"].asText() }).containsExactlyInAnyOrder(
            "carol@example.test","bob@example.test","secret@example.test")
        val secretContact = ConversationKeys.contact("secret@example.test")
        val timeline = mapper.readTree(mvc.perform(get("/api/v1/conversations/$secretContact").header("Authorization","Bearer $token"))
            .andExpect(status().isOk).andReturn().response.contentAsString)["data"]
        assertThat(timeline).hasSize(1)
        assertThat(timeline[0]["blindCopy"].asBoolean()).isTrue()
        assertThat(timeline[0]["participants"].map { it["email"].asText() }).containsExactly("secret@example.test")
        mvc.perform(get("/api/v1/conversations/${ConversationKeys.contact("other@example.test")}/messages/${entry.id}")
            .header("Authorization","Bearer $token")).andExpect(status().isNotFound)
    }
    @Test fun `missing Bcc on provider Sent copy cannot expose private recipients to reply all`() {
        val id=add();val owner=jdbc.queryForObject("SELECT id FROM app_owner",String::class.java)!!
        val account=accountRepository.get(owner,id)
        val message=MessageSummary("sent-local",id,account.view.name,account.view.email,"Sent","private",
            MailAddress("Alice",account.view.email),123456,false,to=listOf(MailAddress("Bob","bob@example.test")),
            messageId="<private@test>",bcc=listOf(MailAddress("Secret","secret@example.test")),outgoing=true)
        val first=cache.upsert(account,message)
        val provider=cache.upsert(account,message.copy(id="imap-sent",bcc=emptyList()))
        assertThat(provider.conversationId).isEqualTo(first.conversationId)
        assertThat(provider.blindCopy).isTrue()
        assertThat(provider.summary.bcc).hasSize(1)
    }
    @Test fun `provider rewritten Message-ID merges with the recorded send only for its own mailbox`() {
        val accountId=add();val body=sendBody(accountId)
        mvc.perform(post("/api/v1/send").header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON)
            .content(mapper.writeValueAsString(body))).andExpect(status().isOk)
        val owner=jdbc.queryForObject("SELECT id FROM app_owner",String::class.java)!!
        val account=accountRepository.get(owner,accountId)
        val original=cache.list(owner).single()
        val rewritten=original.summary.copy(id="imap-provider-copy",messageId="<provider-rewritten@test>")
        // An older application already indexed the provider copy before correlation was available.
        cache.upsert(account,rewritten.copy(clientRequestId=null))
        assertThat(cache.list(owner)).hasSize(2)
        cache.upsertSummaries(account,listOf(rewritten.copy(clientRequestId=body["requestId"] as String)))
        val merged=cache.list(owner).single()
        assertThat(merged.id).isEqualTo(original.id)
        assertThat(merged.summary.messageId).isEqualTo("<provider-rewritten@test>")
        assertThat(cache.get(owner,merged.id).detail?.bodyText).isEqualTo("body")
        assertThat(cache.get(owner,merged.id).detail?.messageId).isEqualTo("<provider-rewritten@test>")
        val trackedJdbc=spy(JdbcTemplate(requireNotNull(jdbc.dataSource)))
        val trackedCache=MailCache(trackedJdbc,mapper)
        trackedCache.upsertSummaries(account,listOf(rewritten))
        assertThat(mockingDetails(trackedJdbc).invocations.map { it.method.name }).doesNotContain("update")
        cache.upsert(account,rewritten.copy(clientRequestId=null))
        trackedCache.upsertSummaries(account,listOf(rewritten))
        val writes=mockingDetails(trackedJdbc).invocations.filter { it.method.name == "update" && it.method.isVarArgs }
        assertThat(writes).hasSize(1)
        assertThat(writes.single().arguments[0] as String).startsWith("DELETE FROM mail_cache")
        assertThat(cache.list(owner).map { it.id }).containsExactly(merged.id)
        val other=accountRepository.get(owner,add("second@example.test"))
        val otherMessage=cache.upsert(other,rewritten.copy(accountId=other.view.id,accountEmail=other.view.email))
        assertThat(otherMessage.id).isNotEqualTo(merged.id)
        assertThat(fake.sendCount).isEqualTo(1)
    }
}
