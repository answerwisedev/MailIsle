package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import com.sun.net.httpserver.HttpServer
import org.assertj.core.api.Assertions.assertThat
import org.assertj.core.api.Assertions.assertThatThrownBy
import org.junit.jupiter.api.Test
import java.net.InetSocketAddress
import java.nio.charset.StandardCharsets
import java.util.concurrent.atomic.AtomicInteger

class TranslateTest {
    private val mapper = ObjectMapper()

    @Test
    fun `google provider translates subject and body, caches result, and splits long paragraphs`() {
        val hits = AtomicInteger(0)
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/translate") { exchange ->
            hits.incrementAndGet()
            val query = exchange.requestURI.rawQuery ?: ""
            val isSubject = query.contains("Hello")
            val body = if (isSubject) {
                """[[["你好世界","Hello world",null,null,10]],null,"en"]"""
            } else {
                """[[["这是正文第一段。","First paragraph.",null,null,10]],null,"en"]"""
            }
            val bytes = body.toByteArray(StandardCharsets.UTF_8)
            exchange.responseHeaders.add("Content-Type", "application/json; charset=utf-8")
            exchange.sendResponseHeaders(200, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
        }
        server.start()
        try {
            val service = MailTranslateService(
                TranslateProperties(
                    enabled = true,
                    provider = "google",
                    googleEndpoint = "http://127.0.0.1:${server.address.port}/translate",
                ),
                mapper,
            )

            val first = service.translate(TranslateInput(subject = "Hello world", text = "First paragraph.", targetLang = "zh-CN"))
            assertThat(first.translatedSubject).isEqualTo("你好世界")
            assertThat(first.translatedText).isEqualTo("这是正文第一段。")
            assertThat(first.detectedSourceLang).isEqualTo("en")
            assertThat(first.provider).isEqualTo("google")
            assertThat(first.cached).isFalse()
            assertThat(hits.get()).isEqualTo(2)

            // Second identical request hits LRU cache (0 upstream calls)
            val second = service.translate(TranslateInput(subject = "Hello world", text = "First paragraph.", targetLang = "zh-CN"))
            assertThat(second.cached).isTrue()
            assertThat(second.translatedText).isEqualTo("这是正文第一段。")
            assertThat(hits.get()).isEqualTo(2)

            // Chunk splitting keeps paragraphs under limit
            val longText = (1..10).joinToString("\n\n") { "Paragraph $it " + "a".repeat(300) }
            val chunks = service.splitChunks(longText, maxLen = 800)
            assertThat(chunks.size).isGreaterThan(3)
            assertThat(chunks.all { it.length <= 800 }).isTrue()
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun `openai provider parses structured JSON translation cleanly`() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/v1/chat/completions") { exchange ->
            val resp = mapper.writeValueAsString(
                mapOf(
                    "choices" to listOf(
                        mapOf(
                            "message" to mapOf(
                                "content" to """{"detectedSourceLang":"ja","translatedSubject":"会议纪要","translatedText":"明天下午三点开会。"}"""
                            )
                        )
                    )
                )
            ).toByteArray(StandardCharsets.UTF_8)
            exchange.responseHeaders.add("Content-Type", "application/json")
            exchange.sendResponseHeaders(200, resp.size.toLong())
            exchange.responseBody.use { it.write(resp) }
        }
        server.start()
        try {
            val service = MailTranslateService(
                TranslateProperties(
                    enabled = true,
                    provider = "auto",
                    apiUrl = "http://127.0.0.1:${server.address.port}/v1/chat/completions",
                    apiKey = "test-key",
                    model = "gpt-4o-mini",
                ),
                mapper,
            )
            assertThat(service.resolveProvider()).isEqualTo("openai")
            val result = service.translate(TranslateInput(subject = "議事録", text = "明日の午後3時に会議します。", targetLang = "zh"))
            assertThat(result.detectedSourceLang).isEqualTo("ja")
            assertThat(result.translatedSubject).isEqualTo("会议纪要")
            assertThat(result.translatedText).isEqualTo("明天下午三点开会。")
            assertThat(result.provider).isEqualTo("openai")
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun `validates target language and empty input`() {
        val service = MailTranslateService(TranslateProperties(enabled = true), mapper)
        assertThatThrownBy {
            service.translate(TranslateInput(text = "Hello", targetLang = "klingon"))
        }.isInstanceOf(ApiException::class.java)
        assertThatThrownBy {
            service.translate(TranslateInput(subject = "   ", text = "   ", targetLang = "en"))
        }.isInstanceOf(ApiException::class.java)
    }
}
