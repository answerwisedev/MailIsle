package ac.answer.mailisle

import com.fasterxml.jackson.module.kotlin.jacksonObjectMapper
import com.zaxxer.hikari.HikariConfig
import com.zaxxer.hikari.HikariDataSource
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import org.springframework.core.io.ClassPathResource
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.datasource.init.ResourceDatabasePopulator
import java.nio.file.Path
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.system.measureTimeMillis
import kotlin.system.measureNanoTime

internal fun stressMysql(database: String): String? = System.getenv("MAILISLE_STRESS_PORT")?.let {
    require(database in listOf("legacy","devices"))
    "jdbc:mysql://127.0.0.1:${it.toInt()}/mailisle_$database?rewriteBatchedStatements=true&sslMode=REQUIRED"
}

class LegacyMailStressTest {
    private val mapper = jacksonObjectMapper()
    private val ids = MessageIds(mapper)
    private val rows = System.getProperty("mailRows").toInt().also { require(it in 1000..500000) }
    private fun locator(i: Int) = ids.encode(MessageLocator("account","INBOX",123,i.toLong()))
    private fun count(jdbc: JdbcTemplate, table: String) =
        jdbc.queryForObject("SELECT COUNT(*) FROM $table",Int::class.java)!!
    internal fun database(path: Path, name: String = "legacy") = HikariDataSource(HikariConfig().apply {
        val mysql = stressMysql(name)
        jdbcUrl = mysql ?: "jdbc:h2:file:${path.resolve("legacy")};MODE=MySQL;CACHE_SIZE=131072"
        if (mysql != null) {
            username = "workload"
            password = requireNotNull(System.getenv("MAILISLE_STRESS_PASSWORD"))
        }
        maximumPoolSize = 8
    })

    internal fun seed(jdbc: JdbcTemplate, folder: String = "INBOX") {
        jdbc.execute("""CREATE TABLE mail_cache (
            id VARCHAR(64) PRIMARY KEY, owner_id VARCHAR(36) NOT NULL, account_id VARCHAR(36) NOT NULL,
            conversation_id VARCHAR(64) NOT NULL, received_at BIGINT NOT NULL, summary_json TEXT NOT NULL,
            detail_json MEDIUMTEXT, outgoing BOOLEAN NOT NULL, participants_json TEXT NOT NULL,
            blind_copy BOOLEAN NOT NULL DEFAULT FALSE)""")
        jdbc.execute("""CREATE TABLE conversation_preference (owner_id VARCHAR(36) NOT NULL,
            conversation_id VARCHAR(64) NOT NULL, snoozed_until BIGINT, muted BOOLEAN NOT NULL DEFAULT FALSE,
            updated_at BIGINT NOT NULL, PRIMARY KEY (owner_id, conversation_id))""")
        jdbc.execute("INSERT INTO conversation_preference VALUES('owner','saved',12345,TRUE,1)")
        jdbc.execute("""CREATE TABLE mail_message_triage (owner_id VARCHAR(36) NOT NULL,
            message_key VARCHAR(255) NOT NULL, pinned BOOLEAN NOT NULL DEFAULT FALSE, snoozed_until BIGINT,
            updated_at BIGINT NOT NULL, PRIMARY KEY(owner_id,message_key))""")
        for (batch in (1..rows).chunked(250)) {
            jdbc.batchUpdate("INSERT INTO mail_cache VALUES(?,'owner','account',?,?,?,?,FALSE,'[]',FALSE)",
                batch.map { i ->
                    val sender = MailAddress("Sender","s${i%500}@example.test")
                    val location = ids.encode(MessageLocator("account",folder,123,i.toLong()))
                    val header = MessageSummary(location,"account","test","me@example.test",folder,
                        "账单 $i",sender,i.toLong(),i%2==0)
                    val body = if (i%10 == 1) mapper.writeValueAsString(MessageDetail(header,emptyList(),emptyList(),
                        if (i==1) "唯一旧信标记" else "正文".repeat(512),null,emptyList())) else null
                    arrayOf<Any?>(sha256("account|" + header.id),ConversationKeys.contact(sender.email),i,mapper.writeValueAsString(header),body)
                })
            jdbc.update("INSERT INTO mail_message_triage VALUES('owner',?,TRUE,NULL,1)",
                ids.encode(MessageLocator("account",folder,123,batch.first().toLong())))
        }
    }

    @Test fun upgradeAndRead(@TempDir dir: Path) {
        fun timed(name: String, action: () -> Unit) {
            val elapsed = measureTimeMillis(action)
            println("STRESS rows=$rows $name $elapsed ms")
        }
        val address = "me@example.test"
        val account = StoredAccount("owner",AccountView("account","test",address,"custom",MailProtocol.IMAP_SMTP,
            Endpoint("127.0.0.1",1,TransportSecurity.NONE),Endpoint("127.0.0.1",2,TransportSecurity.NONE),
            "test",MailAuthType.PASSWORD,listOf(Identity(address)),true,1),"unused")
        timed("seed") { database(dir).use { seed(JdbcTemplate(it)) } }
        repeat(2) { pass ->
            database(dir).use { ds ->
                val jdbc = JdbcTemplate(ds)
                lateinit var cache: MailCache
                timed(if (pass==0) "upgrade" else "restart") {
                    ResourceDatabasePopulator(ClassPathResource("schema.sql")).execute(ds)
                    cache = MailCache(jdbc,mapper)
                    MailStorage(jdbc,cache,ChangeFeed()).close()
                    check(cache.indexMissingContacts() == if (pass==0) rows else 0)
                }
                for (table in listOf("mail_cache","mail_contact","mail_membership")) check(count(jdbc,table)==rows)
                check(count(jdbc,"mail_message_triage t JOIN mail_cache c ON t.message_key=c.id WHERE t.pinned")==(rows+249)/250)
                check(count(jdbc,"conversation_preference WHERE muted AND snoozed_until=12345 AND archived_at IS NULL")==1)
                check(count(jdbc,"mail_cache WHERE body_cached_at IS NOT NULL")==(rows+9)/10)
                timed(if (pass==0) "pending-search" else "indexed-search") {
                    check(cache.search("owner","唯一旧信标记").single().id==locator(1))
                }
                if (pass==0) timed("index") {
                    var indexed = 0
                    while (indexed<rows) {
                        val n = cache.searchIndex.rebuildBatch(250)
                        check(n>0)
                        indexed += n
                    }
                }
                check(count(jdbc,"mail_search_document")==rows)
                check(count(jdbc,"mail_cache WHERE search_ready")==rows)
                val cursor = InboxPosition(123,rows+1L)
                if (pass==0) {
                    AccountRepository(jdbc,mapper).save(account,false)
                    cache.locations.save(account,FolderCheckpoint("INBOX",cursor,firstUid=1))
                    // Simulate a partially populated location table across a real disk reopen.
                    check(jdbc.update("DELETE FROM mail_membership WHERE remote_uid BETWEEN 251 AND 501")==251)
                    jdbc.execute(if (stressMysql("legacy") == null) "DROP INDEX membership_hash" else "DROP INDEX membership_hash ON mail_membership")
                } else {
                    check(cache.locations.position(account)==cursor)
                    timed("common-search") { check(cache.search("owner","账单").size==50) }
                    concurrentReads(cache)
                    val arrivals = (rows+1..rows+1000).map { i ->
                        MessageSummary(locator(i),"account","test",address,"INBOX","arrival $i",
                            MailAddress("Sender","s${i%500}@example.test"),i.toLong(),true)
                    }
                    for (op in listOf("incremental","replay")) {
                        timed(op) { arrivals.chunked(25).forEach { cache.upsertSummaries(account,it) } }
                        for (table in listOf("mail_cache","mail_contact","mail_membership")) check(count(jdbc,table)==rows+1000)
                    }
                    timed("relocate") {
                        for ((index,header) in arrivals.take(100).withIndex()) {
                            val path = if (index < 50) "Archive" else "Trash"
                            cache.relocated(account,header.id,MailMove(ids.decode(header.id).copy(folder=path),
                                path,mapOf(path to path.lowercase())))
                        }
                    }
                    check(count(jdbc,"mail_membership WHERE folder_role='inbox'")==rows+900)
                    timed("folder-search") {
                        for (role in listOf("archive","trash")) {
                            check(cache.search("owner","in:$role arrival",limit=100).size==50)
                        }
                    }
                }
            }
        }
    }

    private fun concurrentReads(cache: MailCache) {
        val pool = Executors.newFixedThreadPool(6)
        try {
            val work = (0 until 120).map { i -> pool.submit<Long> {
                measureNanoTime {
                    if (i%4==0) check(cache.search("owner","唯一旧信标记").single().id==locator(1))
                    else {
                        val page = cache.cachedInbox("owner",setOf("account"),null,"INBOX",50)
                        check(page.map { it.receivedAt } == (rows downTo rows-49).map { it.toLong() })
                    }
                }
            } }
            val times = work.map { it.get(120,TimeUnit.SECONDS)/1000 }.sorted()
            println("STRESS 6 readers 120 queries p50=${times[59]} p95=${times[113]} max=${times.last()} µs")
        } finally { pool.shutdownNow() }
    }
}
