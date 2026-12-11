package ac.answer.mailisle

import com.fasterxml.jackson.databind.JsonNode
import com.fasterxml.jackson.databind.ObjectMapper
import com.icegreen.greenmail.util.GreenMail
import com.icegreen.greenmail.util.ServerSetup
import jakarta.mail.Folder
import jakarta.mail.Message
import jakarta.mail.Session
import jakarta.mail.Transport
import jakarta.mail.internet.InternetAddress
import jakarta.mail.internet.MimeMessage
import jakarta.mail.internet.MimeBodyPart
import jakarta.mail.internet.MimeMultipart
import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.AfterAll
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.boot.test.web.server.LocalServerPort
import org.springframework.http.MediaType
import org.springframework.mock.web.MockMultipartFile
import org.springframework.test.context.DynamicPropertyRegistry
import org.springframework.test.context.DynamicPropertySource
import org.springframework.test.web.servlet.MockMvc
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post as httpPost
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get as httpGet
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.multipart as httpMultipart
import org.springframework.test.web.servlet.result.MockMvcResultMatchers.status
import java.nio.file.Files
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.time.Duration
import java.util.Properties
import java.util.UUID
import java.util.zip.GZIPInputStream

/** Exercises the complete public API against real local IMAP and SMTP, with no transport mocks. */
@SpringBootTest(webEnvironment=SpringBootTest.WebEnvironment.RANDOM_PORT)
@AutoConfigureMockMvc
class MailRoundTripTest {
    companion object {
        private val directory=Files.createTempDirectory("mailisle-round-trip-")
        private val server=GreenMail(arrayOf(ServerSetup(0,"127.0.0.1",ServerSetup.PROTOCOL_SMTP),ServerSetup(0,"127.0.0.1",ServerSetup.PROTOCOL_IMAP))).apply {
            start();setUser("alice@example.test","alice","alice-test-secret");setUser("bob@example.test","bob","bob-test-secret")
        }
        @JvmStatic @DynamicPropertySource fun properties(registry: DynamicPropertyRegistry) {
            registry.add("mailisle.data-directory") { directory.toString() }
            registry.add("spring.datasource.url") { "jdbc:h2:mem:roundtrip;MODE=MySQL;DB_CLOSE_DELAY=-1" }
            registry.add("mailisle.allowed-mail-hosts") { "127.0.0.1" }
            registry.add("mailisle.allow-private-mail-hosts") { "true" }
            registry.add("mailisle.allow-insecure-mail") { "true" }
        }
        @JvmStatic @AfterAll fun stop() { server.stop() }
    }
    @Autowired lateinit var mvc: MockMvc
    @Autowired lateinit var mapper: ObjectMapper
    @LocalServerPort private var apiPort = 0
    private lateinit var token: String
    private fun post(path: String, body: Any = emptyMap<String,String>()): JsonNode {
        val result=mvc.perform(httpPost("/api/v1$path").header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON)
            .content(mapper.writeValueAsString(body))).andReturn().response
        assertThat(result.status).isIn(200,201,202)
        return mapper.readTree(result.contentAsString)["data"]
    }
    private fun get(path: String): JsonNode {
        val result=mvc.perform(httpGet("/api/v1$path").header("Authorization","Bearer $token")).andExpect(status().isOk).andReturn()
        return mapper.readTree(result.response.contentAsString)["data"]
    }
    @Test fun `API connects mailbox receives sends replies groups and deduplicates the Sent copy`() {
        val setup=mvc.perform(httpPost("/api/v1/auth/setup").contentType(MediaType.APPLICATION_JSON).content(mapper.writeValueAsString(
            mapOf("username" to "roundtrip","password" to "local-test-password","setupToken" to Files.readString(directory.resolve("setup-token"))))))
            .andExpect(status().isOk).andReturn()
        token=mapper.readTree(setup.response.contentAsString)["data"]["token"].asText()
        val account=post("/accounts",mapOf("name" to "协议测试账户","email" to "alice@example.test","username" to "alice","secret" to "alice-test-secret",
            "imap" to mapOf("host" to "127.0.0.1","port" to server.imap.port,"security" to "NONE"),
            "smtp" to mapOf("host" to "127.0.0.1","port" to server.smtp.port,"security" to "NONE")))
        val accountId=account["id"].asText()
        val session=Session.getInstance(Properties().apply {setProperty("mail.smtp.auth","true")})
        val greeting=MimeMessage(session).apply {
            setFrom(InternetAddress("bob@example.test","Bob"));setRecipients(Message.RecipientType.TO,"alice@example.test")
            setSubject("一起确认下一步","UTF-8");setText("你好，先用邮件聊起来。","UTF-8");saveChanges()
        }
        session.getTransport("smtp").use { transport ->
            transport.connect("127.0.0.1",server.smtp.port,"bob","bob-test-secret");transport.sendMessage(greeting,greeting.allRecipients)
        }
        assertThat(server.waitForIncomingEmail(3000,1)).isTrue()
        post("/conversations/sync")
        val chats=get("/conversations");assertThat(chats.size()).isEqualTo(1)
        val conversation=chats[0]["id"].asText()
        val incoming=get("/conversations/$conversation")[0]
        val detail=get("/conversations/$conversation/messages/${incoming["id"].asText()}")
        assertThat(detail["bodyText"].asText()).isEqualTo("你好，先用邮件聊起来。")
        val classicPath = "/api/v1/messages/${detail.path("summary").path("id").asText()}"
        fun classicRequest() = httpGet(classicPath).header("Authorization","Bearer $token")
        val classic = mvc.perform(classicRequest()).andExpect(status().isOk).andReturn().response
        assertThat(mapper.readTree(classic.contentAsByteArray).path("data").path("bodyText").asText())
            .isEqualTo(detail["bodyText"].asText())
        val messageTag = requireNotNull(classic.getHeader("ETag"))
        assertThat(messageTag).startsWith("W/\"mailisle-message-")
        val confirmed = mvc.perform(classicRequest().header("If-None-Match",messageTag))
            .andExpect(status().isNotModified).andReturn().response
        assertThat(confirmed.contentAsByteArray).isEmpty()
        mvc.perform(classicRequest().header("If-None-Match","\"older-tag\"")).andExpect(status().isOk)
        mvc.perform(httpGet(classicPath).header("If-None-Match",messageTag)).andExpect(status().isUnauthorized)
        val responseBody = (1..100).joinToString(" ") { "收到，我从聊天输入框回复。这是第 $it 段。" }
        val input=mapOf("requestId" to UUID.randomUUID().toString(),"accountId" to accountId,"from" to "alice@example.test",
            "to" to listOf("bob@example.test"),"subject" to "Re: 一起确认下一步","bodyText" to responseBody,
            "inReplyTo" to greeting.messageID,"references" to listOf(greeting.messageID))
        assertThat(post("/send",input)["status"].asText()).isEqualTo("SENT")
        assertThat(post("/send",input)["status"].asText()).isEqualTo("SENT")
        assertThat(server.waitForIncomingEmail(3000,2)).isTrue()
        assertThat(server.receivedMessages).hasSize(2)
        val reply=server.receivedMessages.first { it.subject.startsWith("Re:") }
        assertThat(reply.getHeader("In-Reply-To",null)).isEqualTo(greeting.messageID)
        assertThat(reply.getHeader("References",null)).contains(greeting.messageID)
        val messages=get("/conversations/$conversation")
        assertThat(messages.size()).isEqualTo(2)
        assertThat(messages[1]["detail"]["bodyText"].asText()).isEqualTo(responseBody)
        val client = HttpClient.newHttpClient()
        fun timeline(encoding: String): HttpResponse<ByteArray> = client.send(
            HttpRequest.newBuilder(URI("http://127.0.0.1:$apiPort/api/v1/conversations/$conversation"))
                .timeout(Duration.ofSeconds(10)).header("Authorization","Bearer $token")
                .header("Accept-Encoding",encoding).GET().build(),
            HttpResponse.BodyHandlers.ofByteArray(),
        )
        val plain = timeline("identity")
        val compressed = timeline("gzip")
        assertThat(plain.statusCode()).isEqualTo(200)
        assertThat(compressed.statusCode()).isEqualTo(200)
        assertThat(compressed.headers().firstValue("Content-Encoding").orElse("")).isEqualTo("gzip")
        assertThat(compressed.body().size).isLessThan(plain.body().size / 2)
        assertThat(GZIPInputStream(compressed.body().inputStream()).use { it.readAllBytes() }).isEqualTo(plain.body())
        // Simulate the provider exposing its Sent copy after SMTP accepted the message.
        session.getStore("imap").use { store ->
            store.connect("127.0.0.1",server.imap.port,"alice","alice-test-secret")
            val sent=store.getFolder("Sent");sent.create(Folder.HOLDS_MESSAGES);sent.appendMessages(arrayOf(reply))
        }
        post("/conversations/sync")
        assertThat(get("/conversations/$conversation").size()).isEqualTo(2)
        assertThat(get("/conversations")[0]["messageCount"].asInt()).isEqualTo(2)
        val bad=mapOf("name" to "错误凭据","email" to "wrong@example.test","username" to "alice","secret" to "wrong-password",
            "imap" to mapOf("host" to "127.0.0.1","port" to server.imap.port,"security" to "NONE"),
            "smtp" to mapOf("host" to "127.0.0.1","port" to server.smtp.port,"security" to "NONE"))
        mvc.perform(httpPost("/api/v1/accounts").header("Authorization","Bearer $token").contentType(MediaType.APPLICATION_JSON).content(mapper.writeValueAsString(bad)))
            .andExpect(status().isUnprocessableEntity)
        assertThat(get("/accounts").size()).isEqualTo(1)

        val sentHistory=post("/conversations/history",HistoryQuery(accountId,keyword="一起确认下一步"))
        assertThat(sentHistory.path("messages").map { it.path("outgoing").asBoolean() }).containsExactlyInAnyOrder(true,false)
        val other=post("/accounts",mapOf("name" to "第二邮箱","email" to "bob@example.test","username" to "bob","secret" to "bob-test-secret",
            "imap" to mapOf("host" to "127.0.0.1","port" to server.imap.port,"security" to "NONE"),
            "smtp" to mapOf("host" to "127.0.0.1","port" to server.smtp.port,"security" to "NONE"))).path("id").asText()
        session.getStore("imap").use { store ->
            store.connect("127.0.0.1",server.imap.port,"bob","bob-test-secret")
            val inbox=store.getFolder("INBOX")
            val older=MimeMessage(session).apply {
                setFrom(InternetAddress("alice@example.test","Alice"));setRecipients(Message.RecipientType.TO,"bob@example.test")
                setSubject("Archive report","UTF-8")
                setContent(MimeMultipart().apply {
                    addBodyPart(MimeBodyPart().apply { setText("Old report body","UTF-8") })
                    addBodyPart(MimeBodyPart().apply { setText("file bytes","UTF-8");fileName="账单.txt" })
                });saveChanges()
            }
            val fillers=Array(25) { index -> MimeMessage(session).apply {
                setFrom(InternetAddress("alice@example.test"));setRecipients(Message.RecipientType.TO,"bob@example.test")
                setSubject("Archive report $index");setText("Recent entry");saveChanges()
            } }
            inbox.appendMessages(arrayOf(older,*fillers))
        }
        val query=HistoryQuery(other,keyword="账单",attachmentName=true)
        val first=post("/conversations/history",query)
        assertThat(first.path("messages").size()).isZero()
        assertThat(first.path("more").asBoolean()).isTrue()
        val next=post("/conversations/history",query.copy(cursor=mapOf("inbox" to first.path("cursor").path("inbox").asText(),"sent" to "")))
        val hit=next.path("messages").single()
        assertThat(hit.path("summary").path("attachmentNames")[0].asText()).isEqualTo("账单.txt")
        assertThat(hit.path("summary").path("unread").asBoolean()).isTrue()
        assertThat(get("/conversations/${hit.path("conversationId").asText()}/messages/${hit.path("id").asText()}")
            .path("bodyText").asText()).contains("Old report body")

        val withFile=SendInput(UUID.randomUUID().toString(),accountId,"alice@example.test",listOf("bob@example.test"),
            subject="Report attachment",bodyText="文件见附件。")
        val bytes=byteArrayOf(0,1,2,127,-1)
        val textBytes="first line\nsecond line\nlast line".toByteArray()
        fun submit(payload: ByteArray) = mvc.perform(httpMultipart("/api/v1/send")
            .file(MockMultipartFile("message","",MediaType.APPLICATION_JSON_VALUE,mapper.writeValueAsBytes(withFile)))
            .file(MockMultipartFile("attachments","发票.bin",MediaType.APPLICATION_OCTET_STREAM_VALUE,payload))
            .file(MockMultipartFile("attachments","换行.txt",MediaType.TEXT_PLAIN_VALUE,textBytes))
            .header("Authorization","Bearer $token"))
        val boundary="test-boundary-${UUID.randomUUID()}"
        val body=("--$boundary\r\nContent-Disposition: form-data; name=\"message\"\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n"
            + mapper.writeValueAsString(withFile) + "\r\n--$boundary\r\nContent-Disposition: form-data; name=\"attachments\"; filename=\"发票.bin\"\r\n"
            + "Content-Type: application/octet-stream\r\n\r\n").toByteArray() + bytes +
            ("\r\n--$boundary\r\nContent-Disposition: form-data; name=\"attachments\"; filename=\"换行.txt\"\r\n"
                + "Content-Type: text/plain\r\n\r\n").toByteArray() + textBytes + "\r\n--$boundary--\r\n".toByteArray()
        val wire=HttpClient.newHttpClient().send(HttpRequest.newBuilder(URI("http://127.0.0.1:$apiPort/api/v1/send"))
            .timeout(Duration.ofSeconds(10)).header("Authorization","Bearer $token")
            .header("Content-Type","multipart/form-data; boundary=$boundary").POST(HttpRequest.BodyPublishers.ofByteArray(body)).build(),
            HttpResponse.BodyHandlers.discarding())
        assertThat(wire.statusCode()).isEqualTo(200)
        submit(bytes).andExpect(status().isOk)
        submit(bytes.reversedArray()).andExpect(status().isConflict)
        assertThat(server.receivedMessages.filter { it.subject == withFile.subject }).hasSize(1)
        val sentMessage=server.receivedMessages.single { it.subject == withFile.subject }
        val mime=sentMessage.content as MimeMultipart
        val part=mime.getBodyPart(1)
        assertThat(part.fileName).isEqualTo("发票.bin")
        assertThat(part.inputStream.use { it.readAllBytes() }).isEqualTo(bytes)
        val textPart=mime.getBodyPart(2)
        assertThat(textPart.fileName).isEqualTo("换行.txt")
        assertThat(textPart.inputStream.use { it.readAllBytes() }).isEqualTo(textBytes)
        fun verifySentFile() {
            val entry=get("/conversations/$conversation").single { it.path("summary").path("subject").asText() == withFile.subject }
            val files=entry.path("detail").path("attachments").toList()
            assertThat(files).hasSize(2)
            files.zip(listOf(bytes,textBytes)).forEach { (file,expected) ->
                val path="/api/v1/messages/${file.path("downloadMessageId").asText()}/attachments/${file.path("part").asText()}"
                mvc.perform(httpGet(path)).andExpect(status().isUnauthorized)
                val download=mvc.perform(httpGet(path).header("Authorization","Bearer $token")).andExpect(status().isOk).andReturn()
                assertThat(download.response.contentAsByteArray).isEqualTo(expected)
            }
        }
        verifySentFile()
        session.getStore("imap").use { store ->
            store.connect("127.0.0.1",server.imap.port,"alice","alice-test-secret")
            store.getFolder("Sent").appendMessages(arrayOf(sentMessage))
        }
        post("/conversations/sync")
        verifySentFile()
    }
}
