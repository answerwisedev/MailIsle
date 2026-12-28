package ac.answer.mailisle

import com.fasterxml.jackson.module.kotlin.jacksonObjectMapper
import com.sun.net.httpserver.HttpServer
import org.assertj.core.api.Assertions.assertThat
import org.assertj.core.api.Assertions.assertThatThrownBy
import org.junit.jupiter.api.Test
import java.net.InetSocketAddress
import java.util.concurrent.atomic.AtomicInteger

class OwnerRateLimiterTest {
    @Test
    fun `limits each owner per minute and per day`() {
        var time = 1_000L
        val limiter = OwnerRateLimiter(perMinute = 2, perDay = 3) { time }
        assertThat(List(3) { limiter.allow("a") }).containsExactly(true, true, false)
        assertThat(limiter.allow("b")).isTrue()
        time += 60_000
        assertThat(List(2) { limiter.allow("a") }).containsExactly(true, false)
        time += 24 * 3_600_000L
        assertThat(limiter.allow("a")).isTrue()
    }

    @Test
    fun `zero disables a limit`() {
        val limiter = OwnerRateLimiter(perMinute = 0, perDay = 0)
        assertThat(List(1_000) { limiter.allow("a") }).containsOnly(true)
    }

    @Test
    fun `AI and translation stop calling the provider at the limit but still serve cached results`() {
        val mapper = jacksonObjectMapper()
        val hits = AtomicInteger()
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/") { exchange ->
            hits.incrementAndGet()
            val content = """{"summary":"ok","keyPoints":[],"actionItems":[],"subject":"","text":"ok","detectedLang":"en"}"""
            val body = mapper.writeValueAsBytes(mapOf("choices" to listOf(mapOf("message" to mapOf("content" to content)))))
            exchange.sendResponseHeaders(200, body.size.toLong())
            exchange.responseBody.use { it.write(body) }
        }
        server.start()
        try {
            val url = "http://127.0.0.1:${server.address.port}/v1/chat/completions"
            val ai = MailAiService(AiProperties(apiUrl = url, apiKey = "test", requestsPerMinute = 1), mapper)
            val translator = MailTranslateService(
                TranslateProperties(provider = "openai", apiUrl = url, apiKey = "test", requestsPerMinute = 1), mapper)

            ai.summarize(AiSummarizeInput(text = "one"), "a")
            translator.translate(TranslateInput(text = "one", targetLang = "en"), "a")
            val used = hits.get()
            assertThat(ai.summarize(AiSummarizeInput(text = "one"), "a").cached).isTrue()
            assertThat(translator.translate(TranslateInput(text = "one", targetLang = "en"), "a").cached).isTrue()
            for (call in listOf<() -> Any>(
                { ai.summarize(AiSummarizeInput(text = "two"), "a") },
                { ai.draftReply(AiReplyDraftInput(text = "two"), "a") },
                { translator.translate(TranslateInput(text = "two", targetLang = "en"), "a") },
            )) assertThatThrownBy { call() }.isInstanceOfSatisfying(ApiException::class.java) { assertThat(it.status).isEqualTo(429) }
            assertThat(hits.get()).isEqualTo(used)
            ai.summarize(AiSummarizeInput(text = "two"), "b")
            assertThat(hits.get()).isEqualTo(used + 1)
        } finally { server.stop(0) }
    }
}
