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

            val first = service.translate(TranslateInput(subject = "Hello world", text = "First paragraph.", targetLang = "zh-CN"), "owner")
            assertThat(first.translatedSubject).isEqualTo("你好世界")
            assertThat(first.translatedText).isEqualTo("这是正文第一段。")
            assertThat(first.detectedSourceLang).isEqualTo("en")
            assertThat(first.provider).isEqualTo("google")
            assertThat(first.cached).isFalse()
            assertThat(hits.get()).isEqualTo(2)

            // Second identical request hits LRU cache (0 upstream calls)
            val second = service.translate(TranslateInput(subject = "Hello world", text = "First paragraph.", targetLang = "zh-CN"), "owner")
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
            val result = service.translate(TranslateInput(subject = "議事録", text = "明日の午後3時に会議します。", targetLang = "zh"), "owner")
            assertThat(result.detectedSourceLang).isEqualTo("ja")
            assertThat(result.translatedSubject).isEqualTo("会议纪要")
            assertThat(result.translatedText).isEqualTo("明天下午三点开会。")
            assertThat(result.provider).isEqualTo("openai")
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun `gateway provider authenticates with X-App-Key, polls running 202, and returns translated text`() {
        val requests = mutableListOf<Map<*, *>>()
        val authHeaders = mutableListOf<String?>()
        val bodyHits = AtomicInteger(0)
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/api/translation/gateway/text") { exchange ->
            authHeaders.add(exchange.requestHeaders.getFirst("X-App-Key"))
            val reqBody = mapper.readValue(exchange.requestBody.readAllBytes(), Map::class.java)
            requests.add(reqBody)
            val sourceText = reqBody["sourceText"]?.toString().orEmpty()
            val requestId = reqBody["requestId"]?.toString().orEmpty()
            val (statusCode, payload) = if (sourceText == "Release Notes") {
                200 to mapOf(
                    "requestId" to requestId,
                    "status" to "succeeded",
                    "sourceLanguage" to "en",
                    "targetLanguage" to "zh-CN",
                    "characters" to sourceText.length,
                    "targetText" to "版本发布说明",
                )
            } else if (bodyHits.incrementAndGet() == 1) {
                202 to mapOf(
                    "requestId" to requestId,
                    "status" to "running",
                    "sourceLanguage" to "auto",
                    "targetLanguage" to "zh-CN",
                    "characters" to sourceText.length,
                )
            } else {
                200 to mapOf(
                    "requestId" to requestId,
                    "status" to "succeeded",
                    "sourceLanguage" to "en",
                    "targetLanguage" to "zh-CN",
                    "characters" to sourceText.length,
                    "targetText" to "我们已正式上线中台翻译服务。",
                )
            }
            val bytes = mapper.writeValueAsBytes(payload)
            exchange.responseHeaders.add("Content-Type", "application/json")
            exchange.sendResponseHeaders(statusCode, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
        }
        server.start()
        try {
            val service = MailTranslateService(
                TranslateProperties(
                    enabled = true,
                    provider = "auto",
                    apiUrl = "http://127.0.0.1:${server.address.port}",
                    apiKey = "ak_test_app_key",
                    taskCode = "MAILISLE_EMAIL_TRANSLATE",
                ),
                mapper,
            )
            assertThat(service.resolveProvider()).isEqualTo("gateway")
            assertThat(service.resolveGatewayEndpoint())
                .isEqualTo("http://127.0.0.1:${server.address.port}/api/translation/gateway/text")

            val result = service.translate(
                TranslateInput(
                    subject = "Release Notes",
                    text = "We have launched the unified translation gateway.",
                    targetLang = "zh-CN",
                ),
                "owner",
            )
            assertThat(result.provider).isEqualTo("gateway")
            assertThat(result.translatedSubject).isEqualTo("版本发布说明")
            assertThat(result.translatedText).isEqualTo("我们已正式上线中台翻译服务。")
            assertThat(result.detectedSourceLang).isEqualTo("en")
            assertThat(authHeaders).containsOnly("ak_test_app_key")
            // Body hit once with 202 and polled once with the exact same requestId
            assertThat(requests).hasSize(3)
            assertThat(requests[1]["requestId"]).isEqualTo(requests[2]["requestId"])
            assertThat(requests[0]["taskCode"]).isEqualTo("MAILISLE_EMAIL_TRANSLATE")
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun `retrying a failed gateway translation reuses the request id so it is billed once`() {
        val ids = mutableListOf<Pair<String, String>>()
        val fail = AtomicInteger(1)
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/api/translation/gateway/text") { exchange ->
            val body = mapper.readValue(exchange.requestBody.readAllBytes(), Map::class.java)
            ids.add("${body["sourceText"]}|${body["targetLanguage"]}|${body["taskCode"]}" to body["requestId"].toString())
            val failed = fail.getAndDecrement() > 0
            val bytes = mapper.writeValueAsBytes(
                if (failed) mapOf("status" to "unknown")
                else mapOf("status" to "succeeded", "sourceLanguage" to "en", "targetText" to "译文"),
            )
            exchange.sendResponseHeaders(if (failed) 504 else 200, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
        }
        server.start()
        try {
            // A new service each time has no cache, like a second server or a restart.
            fun translate(text: String, target: String = "zh-CN", task: String = "TASK_A") = MailTranslateService(
                TranslateProperties(provider = "gateway", apiUrl = "http://127.0.0.1:${server.address.port}",
                    apiKey = "ak_test", taskCode = task),
                mapper,
            ).translate(TranslateInput(text = text, targetLang = target), "owner")

            assertThatThrownBy { translate("Hello") }.isInstanceOf(ApiException::class.java)
            assertThat(translate("Hello").translatedText).isEqualTo("译文")
            translate("Goodbye")
            translate("Hello", target = "ja")
            translate("Hello", task = "TASK_B")

            assertThat(ids).hasSize(5)
            assertThat(ids[0].second).isEqualTo(ids[1].second).matches("mi-[0-9a-f]{64}")
            // Different text, language or task is a different request.
            assertThat(ids.drop(1).map { it.second }).doesNotHaveDuplicates()
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun `html translation preserves tags, inline styles, cid images, links, and code blocks`() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/api/translation/gateway/text") { exchange ->
            val reqBody = mapper.readValue(exchange.requestBody.readAllBytes(), Map::class.java)
            val sourceText = reqBody["sourceText"]?.toString().orEmpty()
            val requestId = reqBody["requestId"]?.toString().orEmpty()
            val translated = sourceText
                .split("\n")
                .joinToString("\n") { line ->
                    when (line.trim()) {
                        "Welcome to MailIsle" -> "欢迎使用信屿"
                        "Hello" -> "你好"
                        "team" -> "团队"
                        "Please review your invoice." -> "请查收您的账单。"
                        "Open Dashboard" -> "打开控制台"
                        else -> line
                    }
                }
            val bytes = mapper.writeValueAsBytes(
                mapOf(
                    "requestId" to requestId,
                    "status" to "succeeded",
                    "sourceLanguage" to "en",
                    "targetLanguage" to "zh-CN",
                    "characters" to sourceText.length,
                    "targetText" to translated,
                )
            )
            exchange.responseHeaders.add("Content-Type", "application/json")
            exchange.sendResponseHeaders(200, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
        }
        server.start()
        try {
            val service = MailTranslateService(
                TranslateProperties(
                    enabled = true,
                    provider = "gateway",
                    apiUrl = "http://127.0.0.1:${server.address.port}",
                    apiKey = "ak_test",
                    taskCode = "MAILISLE_EMAIL_TRANSLATE",
                ),
                mapper,
            )
            val rawHtml = """
                <html><head><style>.btn{color:#fff}</style></head>
                <body>
                  <img src="cid:logo" alt="Logo"/>
                  <p>Hello <b>team</b>!</p>
                  <p>Please review your invoice.</p>
                  <a class="btn" href="https://mailisle.com/billing">Open Dashboard</a>
                  <code>KEEP_UNTRANSLATED_CODE</code>
                </body></html>
            """.trimIndent()

            val result = service.translate(
                TranslateInput(
                    subject = "Welcome to MailIsle",
                    text = "Hello team! Please review your invoice.",
                    html = rawHtml,
                    targetLang = "zh-CN",
                ),
                "owner",
            )
            assertThat(result.translatedSubject).isEqualTo("欢迎使用信屿")
            assertThat(result.translatedHtml).isNotNull()
            assertThat(result.translatedHtml).contains("<style>.btn{color:#fff}</style>")
            assertThat(result.translatedHtml).contains("""src="cid:logo"""")
            assertThat(result.translatedHtml).contains("""href="https://mailisle.com/billing"""")
            assertThat(result.translatedHtml).contains("你好 <b>团队</b>!")
            assertThat(result.translatedHtml).contains("请查收您的账单。")
            assertThat(result.translatedHtml).contains(">打开控制台</a>")
            assertThat(result.translatedHtml).contains("<code>KEEP_UNTRANSLATED_CODE</code>")
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun `an unconfigured server sends no mail to Google and reports translation unavailable`() {
        val service = MailTranslateService(TranslateProperties(enabled = true), mapper)
        assertThat(service.resolveProvider()).isEqualTo("none")
        assertThat(service.isEnabled()).isFalse()
        assertThatThrownBy { service.translate(TranslateInput(text = "Hello", targetLang = "zh-CN"), "owner") }
            .isInstanceOfSatisfying(ApiException::class.java) { assertThat(it.status).isEqualTo(501) }
        // Google's keyless endpoint stays available as an explicit operator choice.
        val google = MailTranslateService(TranslateProperties(enabled = true, provider = "google"), mapper)
        assertThat(google.resolveProvider()).isEqualTo("google")
        assertThat(google.isEnabled()).isTrue()
    }

    @Test
    fun `validates target language and empty input`() {
        val service = MailTranslateService(TranslateProperties(enabled = true), mapper)
        assertThatThrownBy {
            service.translate(TranslateInput(text = "Hello", targetLang = "klingon"), "owner")
        }.isInstanceOf(ApiException::class.java)
        assertThatThrownBy {
            service.translate(TranslateInput(subject = "   ", text = "   ", targetLang = "en"), "owner")
        }.isInstanceOf(ApiException::class.java)
    }
}
