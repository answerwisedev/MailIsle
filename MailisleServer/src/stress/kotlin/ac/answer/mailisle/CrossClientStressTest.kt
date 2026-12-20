package ac.answer.mailisle

import com.icegreen.greenmail.util.GreenMail
import com.icegreen.greenmail.util.ServerSetup
import jakarta.mail.Folder
import jakarta.mail.FetchProfile
import jakarta.mail.UIDFolder
import jakarta.mail.Message
import jakarta.mail.Session
import jakarta.mail.internet.MimeMessage
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import org.springframework.boot.builder.SpringApplicationBuilder
import org.springframework.boot.web.context.WebServerApplicationContext
import org.springframework.jdbc.core.JdbcTemplate
import java.nio.file.Files
import java.nio.file.Path
import java.util.Properties
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlin.system.measureTimeMillis

class CrossClientStressTest {
    @Test fun twoDevices(@TempDir dir: Path) {
        val host = "127.0.0.1"
        val green = GreenMail(ServerSetup(0,host,ServerSetup.PROTOCOL_IMAP))
        val mysql = stressMysql("devices")
        val history = if (mysql == null) 0 else System.getProperty("mailRows").toInt()
        val appPassword = UUID.randomUUID().toString()
        val builder = SpringApplicationBuilder(MailApplication::class.java)
        if (mysql != null) {
            val legacy = LegacyMailStressTest()
            legacy.database(dir,"devices").use { legacy.seed(JdbcTemplate(it),"Historical") }
            builder.properties(mapOf("spring.datasource.username" to "workload",
                "spring.datasource.password" to requireNotNull(System.getenv("MAILISLE_STRESS_PASSWORD"))))
        }
        green.start()
        val link = ImapLink(green.imap.port)
        try {
            builder.run(
                "--spring.config.location=optional:classpath:/stress.properties",
                "--server.address=$host","--server.port=0","--spring.sql.init.mode=always",
                "--spring.datasource.url=" + (mysql ?: "jdbc:h2:mem:${UUID.randomUUID()};MODE=MySQL"),
                "--mailisle.data-directory=$dir","--mailisle.allowed-mail-hosts=$host",
                "--mailisle.allow-private-mail-hosts=true","--mailisle.allow-insecure-mail=true",
                "--mailisle.background-sync-seconds=0"
            ).use { ctx ->
                val jdbc = ctx.getBean(JdbcTemplate::class.java)
                val owner = if (mysql == null) ctx.getBean(AuthService::class.java).setup(SetupInput("tester",appPassword,
                    Files.readString(dir.resolve("setup-token")).trim())).owner.id else {
                    // The old cache fixture belongs to this owner, including its historical folder.
                    val hash = org.springframework.security.crypto.bcrypt.BCryptPasswordEncoder().encode(appPassword)
                    jdbc.update("INSERT INTO app_owner(id,username,password_hash,created_at) VALUES('owner','tester',?,1)",hash)
                    check(jdbc.queryForObject("SELECT COUNT(*) FROM mail_membership WHERE folder_path='Historical'",
                        Int::class.java)==history)
                    "owner"
                }
                val port = (ctx as WebServerApplicationContext).webServer.port
                val secret = UUID.randomUUID().toString()
                val address = "alice@example.test"
                val user = green.setUser(address,"alice",secret)
                val session = Session.getInstance(Properties())
                fun deliver(range: IntRange) {
                    for (i in range) user.deliver(MimeMessage(session).apply {
                        setFrom("user${i%80}@example.test")
                        setRecipients(Message.RecipientType.TO,address)
                        subject = "arrival $i"
                        setText("fixture $i")
                        saveChanges()
                    })
                }
                val surviving = mutableSetOf<String>()
                fun folders(create: Boolean) {
                    session.getStore("imap").use { store ->
                        store.connect(host,green.imap.port,"alice",secret)
                        for ((name,n) in mapOf("INBOX" to 1617,"Archive" to 52,"Trash" to 0,"Sent" to 0)) {
                            val folder = store.getFolder(name)
                            if (create && !folder.exists()) check(folder.create(Folder.HOLDS_MESSAGES))
                            if (create) continue
                            check(folder.messageCount==n) { "$name expected $n actual ${folder.messageCount}" }
                            if (n == 0) continue
                            folder.open(Folder.READ_ONLY)
                            val remote = folder as UIDFolder
                            val cached = jdbc.query("""SELECT remote_uid,summary_json FROM mail_membership m
                                JOIN mail_cache c ON m.cache_id=c.id WHERE m.folder_path=? AND m.uid_validity=?""",
                                { rs,_ -> rs.getLong(1) to ctx.getBean(com.fasterxml.jackson.databind.ObjectMapper::class.java)
                                    .readTree(rs.getString(2)).path("subject").asText() },name,remote.uidValidity).toMap()
                            check(cached.size == n)
                            val profile = FetchProfile().apply {
                                add(UIDFolder.FetchProfileItem.UID)
                                add(FetchProfile.Item.ENVELOPE)
                            }
                            for (batch in folder.messages.asList().chunked(250)) {
                                folder.fetch(batch.toTypedArray(),profile)
                                for (message in batch) {
                                    check(cached[remote.getUID(message)] == message.subject)
                                    check(surviving.add(message.subject))
                                }
                            }
                            folder.close(false)
                        }
                    }
                }
                folders(true)
                val account = StoredAccount(owner,AccountView("account","Local",address,"custom",MailProtocol.IMAP_SMTP,
                    Endpoint(host,link.listenPort,TransportSecurity.NONE),Endpoint(host,1,TransportSecurity.NONE),
                    "alice",MailAuthType.PASSWORD,listOf(Identity(address)),true,1),ctx.getBean(SecretVault::class.java).encrypt(secret))
                ctx.getBean(AccountRepository::class.java).save(account,false)
                val sync = ctx.getBean(ConversationService::class.java)
                fun count(role: String) = jdbc.queryForObject(
                    "SELECT COUNT(DISTINCT locator_id) FROM mail_membership WHERE folder_role=?",Int::class.java,role)
                deliver(1..100)
                check(sync.sync(owner).failures.isEmpty() && count("inbox")==100)
                val cache = ctx.getBean(MailCache::class.java)
                val before = cache.locations.position(account)
                check(before != null)
                link.disconnect()
                deliver(101..1100)
                check(sync.sync(owner).failures.isNotEmpty())
                check(cache.locations.position(account)==before && count("inbox")==100)
                link.reconnect()
                val elapsed = measureTimeMillis { check(sync.sync(owner).failures.isEmpty()) }
                println("STRESS IMAP 100 + 1000 arrivals $elapsed ms, cached ${count("inbox")}")
                check(count("inbox")==1100)
                check(sync.sync(owner).failures.isEmpty() && count("inbox")==1100)
                val workspace = Path.of("..").toAbsolutePath().normalize()
                val network = StressNetwork(port,dir)
                val devices = mutableListOf<Process>()
                fun launch(project: String, vararg command: String) {
                    val process = ProcessBuilder(*command).directory(workspace.resolve(project).toFile())
                        .redirectErrorStream(true).redirectOutput(dir.resolve("$project.log").toFile())
                    process.environment().remove("MAILISLE_STRESS_PASSWORD")
                    process.environment().putAll(mapOf("STRESS_AUTH" to appPassword, "STRESS_PORT" to network.listenPort.toString(),
                        "STRESS_DIR" to dir.toString()))
                    devices.add(process.start())
                }
                try {
                    launch("MailisleWeb","node","tests/stress.mjs")
                    launch("MailisleClient","bash","../scripts/flutter.sh","test","--no-pub","--reporter","expanded","test/stress/device.dart")
                    val deadline = System.nanoTime() + TimeUnit.MINUTES.toNanos(5)
                    fun signalled(name: String) = Files.exists(dir.resolve(name))
                    while (devices.all { it.isAlive } && System.nanoTime()<deadline) {
                        if (signalled("flutter-paused") && signalled("web-paused")) {
                            Files.createFile(dir.resolve("offline"))
                            while (!signalled("flutter-offline") || !signalled("web-offline")) {
                                check(devices.all { it.isAlive } && System.nanoTime()<deadline)
                                Thread.sleep(50)
                            }
                            val duration = measureTimeMillis {
                                deliver(1101..1720)
                                check(sync.sync(owner).failures.isEmpty() && count("inbox")==1618)
                            }
                            println("STRESS offline delivery + sync 620 arrivals $duration ms")
                            Files.delete(dir.resolve("offline"))
                            Files.createFile(dir.resolve("weak"))
                            Files.createFile(dir.resolve("reconnect"))
                            break
                        }
                        Thread.sleep(50)
                    }
                    while (devices.any { it.isAlive } && devices.none { !it.isAlive && it.exitValue()!=0 }
                        && System.nanoTime()<deadline) Thread.sleep(100)
                    check(devices.all { !it.isAlive && it.exitValue()==0 }) { "Device failed or timed out" }
                } finally {
                    network.close()
                    devices.filter { it.isAlive }.forEach { it.destroyForcibly().waitFor(10,TimeUnit.SECONDS) }
                    for (name in listOf("MailisleWeb","MailisleClient")) {
                        val log = dir.resolve("$name.log")
                        if (Files.exists(log)) println(Files.readString(log).replace(appPassword,"***").replace(secret,"***").takeLast(2400))
                    }
                }
                check(network.offline.get()>=2 && network.weak.get()>0 && network.dropped.get()==1 &&
                    network.failedReads.get()==3)
                check(sync.sync(owner).failures.isEmpty())
                folders(false)
                val deleted = Files.readAllLines(dir.resolve("trash-subjects")).toSet()
                check(deleted.size == 51 && surviving == (1..1720).map { "arrival $it" }.toSet() - deleted)
                check(count("inbox")==1617 && count("archive")==52 && count("trash")==0)
                check(jdbc.queryForObject("SELECT COUNT(*) FROM mail_cache WHERE detached=FALSE",Int::class.java)==history+1669)
                println("STRESS historical=$history, final inbox=1617 archive=52 trash=0")
            }
        } finally { link.close(); green.stop() }
    }
}
