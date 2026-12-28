package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import com.sun.net.httpserver.HttpServer
import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.test.context.SpringBootTest
import java.net.InetSocketAddress
import java.nio.charset.StandardCharsets
import java.util.concurrent.atomic.AtomicInteger

@SpringBootTest
class AiAndTriageTest {
    @Autowired lateinit var triageService: MessageTriageService
    private val mapper = ObjectMapper()

    @Test
    fun `ai service summarizes with cache and drafts replies via console gateway headers`() {
        val hits = AtomicInteger(0)
        val seenHeaders = mutableListOf<Map<String, String?>>()
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/api/ai/gateway/chat/completions") { exchange ->
            hits.incrementAndGet()
            seenHeaders.add(
                mapOf(
                    "appKey" to exchange.requestHeaders.getFirst("X-App-Key"),
                    "task" to exchange.requestHeaders.getFirst("X-AI-Task"),
                    "reqId" to exchange.requestHeaders.getFirst("X-Request-Id"),
                ),
            )
            val body = String(exchange.requestBody.readAllBytes(), StandardCharsets.UTF_8)
            val content = if (body.contains("draftText")) {
                """{"draftText":"您好，方案已收到并确认无误，明天上午 10 点准时参会。"}"""
            } else {
                """{"summary":"发件人确认了周五上线排期，并请求在周四前完成回归测试。","keyPoints":["周五 14:00 发布 2.0 版本","需同步更新隐私政策链接"],"actionItems":["周四 18:00 前反馈测试结论"]}"""
            }
            val resp = mapper.writeValueAsBytes(
                mapOf("choices" to listOf(mapOf("message" to mapOf("content" to content)))),
            )
            exchange.responseHeaders.add("Content-Type", "application/json")
            exchange.sendResponseHeaders(200, resp.size.toLong())
            exchange.responseBody.use { it.write(resp) }
        }
        server.start()
        try {
            val service = MailAiService(
                properties = AiProperties(
                    enabled = true,
                    taskCode = "MAILISLE_AI_ASSISTANT",
                ),
                mapper = mapper,
                translateProperties = TranslateProperties(
                    apiUrl = "http://127.0.0.1:${server.address.port}",
                    apiKey = "cai_shared_app_key",
                ),
            )
            assertThat(service.isConfigured()).isTrue()
            assertThat(service.resolveEndpointOrNull())
                .isEqualTo("http://127.0.0.1:${server.address.port}/api/ai/gateway/chat/completions")

            val first = service.summarize(
                AiSummarizeInput(
                    subject = "2.0 Release Schedule",
                    from = "pm@example.test",
                    text = "We are launching v2.0 on Friday 14:00. Please finish QA by Thursday 18:00.",
                    language = "zh-CN",
                ),
                "owner",
            )
            assertThat(first.summary).contains("周五上线排期")
            assertThat(first.keyPoints).hasSize(2)
            assertThat(first.actionItems).containsExactly("周四 18:00 前反馈测试结论")
            assertThat(first.provider).isEqualTo("ai-gateway")
            assertThat(first.cached).isFalse()

            // Identical summary hits LRU cache
            val second = service.summarize(
                AiSummarizeInput(
                    subject = "2.0 Release Schedule",
                    from = "pm@example.test",
                    text = "We are launching v2.0 on Friday 14:00. Please finish QA by Thursday 18:00.",
                    language = "zh-CN",
                ),
                "owner",
            )
            assertThat(second.cached).isTrue()
            assertThat(hits.get()).isEqualTo(1)

            // Reply draft
            val draft = service.draftReply(
                AiReplyDraftInput(
                    subject = "2.0 Release Schedule",
                    from = "pm@example.test",
                    text = "Can you join the 10am sync tomorrow?",
                    tone = "POLITE_CONFIRM",
                    language = "zh-CN",
                ),
                "owner",
            )
            assertThat(draft.draftText).contains("准时参会")
            assertThat(hits.get()).isEqualTo(2)
            assertThat(seenHeaders).allSatisfy {
                assertThat(it["appKey"]).isEqualTo("cai_shared_app_key")
                assertThat(it["task"]).isEqualTo("MAILISLE_AI_ASSISTANT")
                assertThat(it["reqId"]).startsWith("mi-ai-")
            }
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun `triage service persists pin and snooze and filters expired snoozes`() {
        val ownerId = "owner-triage-test"
        val future = System.currentTimeMillis() + 3_600_000
        val past = System.currentTimeMillis() - 60_000

        triageService.setPinned(ownerId, "msg-1", true)
        triageService.setSnoozed(ownerId, "msg-2", future)
        triageService.setSnoozed(ownerId, "msg-expired", past)

        val state = triageService.state(ownerId)
        assertThat(state.pinnedIds).containsExactly("msg-1")
        assertThat(state.snoozed).containsOnlyKeys("msg-2")
        assertThat(state.snoozed["msg-2"]).isEqualTo(future)

        // Unpin and unsnooze cleans up state cleanly
        triageService.setPinned(ownerId, "msg-1", false)
        triageService.setSnoozed(ownerId, "msg-2", null)
        val cleared = triageService.state(ownerId)
        assertThat(cleared.pinnedIds).isEmpty()
        assertThat(cleared.snoozed).isEmpty()
    }
}
