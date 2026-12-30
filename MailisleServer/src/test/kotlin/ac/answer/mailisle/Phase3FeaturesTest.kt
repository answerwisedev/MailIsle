package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.http.MediaType
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.test.context.DynamicPropertyRegistry
import org.springframework.test.context.DynamicPropertySource
import org.springframework.test.web.servlet.MockMvc
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get
import org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post
import org.springframework.test.web.servlet.result.MockMvcResultMatchers.request
import org.springframework.test.web.servlet.result.MockMvcResultMatchers.status
import java.nio.file.Files
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList

@SpringBootTest
@AutoConfigureMockMvc
class Phase3FeaturesTest {
    companion object {
        private val dataDir = Files.createTempDirectory("mailisle-phase3-test-")

        @JvmStatic
        @DynamicPropertySource
        fun props(registry: DynamicPropertyRegistry) {
            registry.add("mailisle.data-directory") { dataDir.toAbsolutePath().toString() }
            registry.add("mailisle.allow-registration") { "true" }
            registry.add("mailisle.background-sync-seconds") { "0" }
            registry.add("mailisle.body-prewarm-count") { "0" }
            registry.add("mailisle.metrics-token") { "secret-metrics-token-123" }
            registry.add("mailisle.max-cached-messages-per-owner") { "2" }
        }
    }

    @Autowired lateinit var mvc: MockMvc
    @Autowired lateinit var mapper: ObjectMapper
    @Autowired lateinit var changeFeed: ChangeFeed
    @Autowired lateinit var maintenance: MailMaintenance
    @Autowired lateinit var jdbc: JdbcTemplate

    private fun registerSession(username: String): String {
        val body = mvc.perform(
            post("/api/v1/auth/register")
                .contentType(MediaType.APPLICATION_JSON)
                .content(mapper.writeValueAsString(mapOf("username" to username, "password" to "StrongPass123!"))),
        ).andExpect(status().isOk).andReturn().response.contentAsString
        return mapper.readTree(body).path("data").path("token").asText()
    }

    @Test
    fun `system metrics endpoint enforces metrics token and returns non-PII operational telemetry`() {
        mvc.perform(get("/api/v1/system/metrics"))
            .andExpect(status().isForbidden)

        mvc.perform(get("/api/v1/system/metrics").header("Authorization", "Bearer wrong-token"))
            .andExpect(status().isForbidden)

        val body = mvc.perform(get("/api/v1/system/metrics").header("Authorization", "Bearer secret-metrics-token-123"))
            .andExpect(status().isOk)
            .andReturn().response.contentAsString
        val data = mapper.readTree(body).path("data")
        assertThat(data.has("uptimeSeconds")).isTrue()
        assertThat(data.has("heapUsedMb")).isTrue()
        assertThat(data.has("cachedMessages")).isTrue()
        assertThat(data.has("mcpToolCalls")).isTrue()
        assertThat(data.has("activeSseSubscribers")).isTrue()
    }

    @Test
    fun `ChangeFeed delivers non-blocking notifications to SSE subscribers and cleans up on unsubscribe`() {
        val received = CopyOnWriteArrayList<Long>()
        val unsub = changeFeed.subscribe("sse-owner-1") { rev -> received.add(rev) }
        try {
            assertThat(changeFeed.subscriberCount()).isGreaterThanOrEqualTo(1)
            changeFeed.bump("sse-owner-1")
            changeFeed.bump("sse-owner-1")
            assertThat(received).hasSize(2)
            assertThat(received[1]).isGreaterThan(received[0])
        } finally {
            unsub()
        }
        val before = received.size
        changeFeed.bump("sse-owner-1")
        assertThat(received).hasSize(before)
    }

    @Test
    fun `SSE conversations events endpoint streams connected event and advertises sseEvents capability`() {
        val token = registerSession("sse_web_user")
        val caps = mvc.perform(get("/api/v1/system/capabilities").header("Authorization", "Bearer $token"))
            .andExpect(status().isOk).andReturn().response.contentAsString
        val capsData = mapper.readTree(caps).path("data")
        assertThat(capsData.path("sseEvents").asBoolean()).isTrue()
        assertThat(capsData.path("mcpOAuth").asBoolean()).isTrue()

        val result = mvc.perform(
            get("/api/v1/conversations/events")
                .header("Authorization", "Bearer $token")
                .accept(MediaType.TEXT_EVENT_STREAM),
        ).andExpect(request().asyncStarted()).andReturn()
        val raw = result.response.contentAsString
        assertThat(raw).contains("event:connected").contains("\"revision\"")
    }

    @Test
    fun `MailMaintenance enforces maxCachedMessagesPerOwner LRU body trim without deleting rows`() {
        val token = registerSession("quota_trim_user")
        val meBody = mvc.perform(get("/api/v1/auth/me").header("Authorization", "Bearer $token"))
            .andExpect(status().isOk).andReturn().response.contentAsString
        val ownerId = mapper.readTree(meBody).path("data").path("id").asText()

        val now = System.currentTimeMillis()
        repeat(4) { i ->
            jdbc.update(
                """INSERT INTO mail_cache(id,owner_id,account_id,conversation_id,received_at,summary_json,detail_json,outgoing,participants_json,blind_copy,search_ready,body_cached_at,detached)
                   VALUES(?,?,?,?,?,?,?,FALSE,'[]',FALSE,TRUE,?,FALSE)""",
                UUID.randomUUID().toString(),
                ownerId,
                "acc-1",
                "conv-1",
                now + i * 1000L,
                "{}",
                """{"body":"msg-$i"}""",
                now + i * 1000L,
            )
        }

        val report = maintenance.run(now + 10_000L)
        assertThat(report.trimmedBodies).isEqualTo(2)

        val totalRows = jdbc.queryForObject("SELECT COUNT(*) FROM mail_cache WHERE owner_id=?", Int::class.java, ownerId)
        val remainingBodies = jdbc.queryForObject(
            "SELECT COUNT(*) FROM mail_cache WHERE owner_id=? AND detail_json IS NOT NULL",
            Int::class.java,
            ownerId,
        )
        assertThat(totalRows).isEqualTo(4)
        assertThat(remainingBodies).isEqualTo(2)
    }
}
