package ac.answer.mailisle

import com.fasterxml.jackson.databind.JsonNode
import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.servlet.http.HttpServletRequest
import jakarta.validation.Valid
import jakarta.validation.constraints.NotBlank
import org.jsoup.Jsoup
import org.jsoup.nodes.Element
import org.jsoup.nodes.Node
import org.jsoup.nodes.TextNode
import org.jsoup.select.NodeVisitor
import org.slf4j.LoggerFactory
import org.springframework.boot.context.properties.ConfigurationProperties
import org.springframework.stereotype.Service
import org.springframework.web.bind.annotation.PostMapping
import org.springframework.web.bind.annotation.RequestBody
import org.springframework.web.bind.annotation.RequestMapping
import org.springframework.web.bind.annotation.RestController
import java.net.URI
import java.net.URLEncoder
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.nio.charset.StandardCharsets
import java.time.Duration

@ConfigurationProperties("mailisle.translate")
data class TranslateProperties(
    val enabled: Boolean = true,
    val provider: String = "auto",
    val apiUrl: String = "",
    val apiKey: String = "",
    val taskCode: String = "",
    val model: String = "gpt-4o-mini",
    val maxChunkChars: Int = 2_000,
    val timeoutMs: Long = 20_000,
    val googleEndpoint: String = "https://translate.googleapis.com/translate_a/single",
    /** Provider calls each user may trigger; cached results are free and 0 means unlimited. */
    val requestsPerMinute: Int = 30,
    val requestsPerDay: Int = 500,
)

data class TranslateInput(
    val subject: String = "",
    val text: String = "",
    val html: String? = null,
    @field:NotBlank val targetLang: String,
    val sourceLang: String = "auto",
)

data class TranslateResult(
    val translatedSubject: String,
    val translatedText: String,
    val translatedHtml: String? = null,
    val detectedSourceLang: String,
    val targetLang: String,
    val provider: String,
    val cached: Boolean = false,
    val truncated: Boolean = false,
)

private val SUPPORTED_TARGET_LANGS = mapOf(
    "zh" to "zh-CN",
    "zh-cn" to "zh-CN",
    "zh-hans" to "zh-CN",
    "zh-tw" to "zh-TW",
    "zh-hant" to "zh-TW",
    "en" to "en",
    "en-us" to "en",
    "en-gb" to "en",
    "ja" to "ja",
    "ko" to "ko",
    "fr" to "fr",
    "de" to "de",
    "es" to "es",
    "ru" to "ru",
    "pt" to "pt",
    "it" to "it",
    "ar" to "ar",
)

private const val MAX_TRANSLATE_CHARS = 16_000
private const val GOOGLE_CHUNK_CHARS = 1_500
private const val TRANSLATE_CACHE_MAX = 256
private const val MAX_HTML_INPUT_CHARS = 400_000
private val SKIP_HTML_TAGS = setOf("script", "style", "noscript", "svg", "title", "head", "code", "pre", "kbd", "samp", "textarea")
private val LETTER_REGEX = Regex("\\p{L}")
private val PURE_URL_REGEX = Regex("^https?://\\S+$", RegexOption.IGNORE_CASE)
private val PURE_EMAIL_REGEX = Regex("^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$")

private data class HtmlTextSlot(
    val node: TextNode,
    val lead: String,
    val core: String,
    val trail: String,
)

private const val NO_PROVIDER = "none"

@Service
class MailTranslateService(
    private val properties: TranslateProperties,
    private val mapper: ObjectMapper,
) {
    private val log = LoggerFactory.getLogger(javaClass)
    private val http: HttpClient = HttpClient.newBuilder()
        .connectTimeout(Duration.ofMillis(properties.timeoutMs.coerceIn(3_000, 30_000)))
        .followRedirects(HttpClient.Redirect.NORMAL)
        .build()

    private val cache = object : LinkedHashMap<String, TranslateResult>(64, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, TranslateResult>?): Boolean =
            size > TRANSLATE_CACHE_MAX
    }

    /** True only when a translation service is configured, so clients can rely on the capability. */
    fun isEnabled(): Boolean = properties.enabled && resolveProvider() != NO_PROVIDER

    private val limiter = OwnerRateLimiter(properties.requestsPerMinute, properties.requestsPerDay)

    fun translate(input: TranslateInput, ownerId: String): TranslateResult {
        if (!properties.enabled) throw ApiException(501, "此服务未启用邮件翻译功能")
        val targetLang = SUPPORTED_TARGET_LANGS[input.targetLang.trim().lowercase()]
            ?: throw ApiException(400, "暂不支持的目标语言：${input.targetLang}")
        val rawSubject = input.subject.trim().take(500)
        val rawText = input.text.replace("\r\n", "\n").trim()
        val rawHtml = input.html?.trim()?.takeIf { it.isNotEmpty() && it.length <= MAX_HTML_INPUT_CHARS && it.contains('<') && it.contains('>') }
        if (rawSubject.isEmpty() && rawText.isEmpty() && rawHtml == null) {
            throw ApiException(400, "没有可供翻译的邮件内容")
        }
        val truncated = rawText.length > MAX_TRANSLATE_CHARS
        val bodyText = if (truncated) rawText.substring(0, MAX_TRANSLATE_CHARS) else rawText
        val sourceLang = input.sourceLang.trim().ifEmpty { "auto" }
        val activeProvider = resolveProvider()
        if (activeProvider == NO_PROVIDER) throw ApiException(501,
            "此服务尚未配置翻译服务。管理员可在 mailisle.translate 中配置 DeepL、LibreTranslate 或 OpenAI 兼容接口")
        val cacheKey = sha256("$activeProvider|$targetLang|$sourceLang|$rawSubject|$bodyText|${rawHtml ?: ""}")

        synchronized(cache) {
            cache[cacheKey]?.let { return it.copy(cached = true) }
        }
        if (!limiter.allow(ownerId)) throw ApiException(429, "翻译请求过于频繁，请稍后再试")

        val result = if (rawHtml != null) {
            translateHtmlEmail(activeProvider, rawSubject, rawHtml, bodyText, targetLang, sourceLang)
        } else {
            when (activeProvider) {
                "gateway" -> translateWithGateway(rawSubject, bodyText, targetLang, sourceLang, truncated)
                "openai" -> translateWithOpenAi(rawSubject, bodyText, targetLang, sourceLang, truncated)
                "deepl" -> translateWithDeepL(rawSubject, bodyText, targetLang, truncated)
                "libretranslate" -> translateWithLibreTranslate(rawSubject, bodyText, targetLang, sourceLang, truncated)
                else -> translateWithGoogle(rawSubject, bodyText, targetLang, sourceLang, truncated)
            }
        }

        synchronized(cache) { cache[cacheKey] = result }
        return result
    }

    private fun isTranslatableText(core: String): Boolean {
        if (core.isEmpty()) return false
        if (!LETTER_REGEX.containsMatchIn(core)) return false
        if (PURE_URL_REGEX.matches(core) || PURE_EMAIL_REGEX.matches(core)) return false
        return true
    }

    private fun translateHtmlEmail(
        activeProvider: String,
        subject: String,
        rawHtml: String,
        fallbackPlainText: String,
        targetLang: String,
        sourceLang: String,
    ): TranslateResult {
        val doc = Jsoup.parse(rawHtml)
        doc.outputSettings().prettyPrint(false)
        val slots = mutableListOf<HtmlTextSlot>()
        var totalChars = 0
        var htmlTruncated = false

        doc.body().traverse(object : NodeVisitor {
            override fun head(node: Node, depth: Int) {
                if (node !is TextNode) return
                var parent = node.parent()
                while (parent is Element) {
                    if (parent.normalName() in SKIP_HTML_TAGS) return
                    parent = parent.parent()
                }
                val whole = node.wholeText
                val collapsed = whole.replace(Regex("[\\r\\n]+"), " ")
                val core = collapsed.trim()
                if (!isTranslatableText(core)) return
                if (totalChars + core.length > MAX_TRANSLATE_CHARS) {
                    htmlTruncated = true
                    return
                }
                val lead = if (collapsed.firstOrNull()?.isWhitespace() == true) " " else ""
                val trail = if (collapsed.lastOrNull()?.isWhitespace() == true) " " else ""
                totalChars += core.length
                slots.add(HtmlTextSlot(node, lead, core, trail))
            }

            override fun tail(node: Node, depth: Int) {}
        })

        // If HTML had no translatable text nodes, fall back to plain-text path.
        if (slots.isEmpty() && fallbackPlainText.isNotBlank()) {
            val plainTruncated = fallbackPlainText.length > MAX_TRANSLATE_CHARS
            return when (activeProvider) {
                "gateway" -> translateWithGateway(subject, fallbackPlainText, targetLang, sourceLang, plainTruncated)
                "openai" -> translateWithOpenAi(subject, fallbackPlainText, targetLang, sourceLang, plainTruncated)
                "deepl" -> translateWithDeepL(subject, fallbackPlainText, targetLang, plainTruncated)
                "libretranslate" -> translateWithLibreTranslate(subject, fallbackPlainText, targetLang, sourceLang, plainTruncated)
                else -> translateWithGoogle(subject, fallbackPlainText, targetLang, sourceLang, plainTruncated)
            }
        }

        val chunkLimit = when (activeProvider) {
            "gateway" -> properties.maxChunkChars.coerceIn(500, 3_500)
            "google" -> GOOGLE_CHUNK_CHARS
            else -> 3_000
        }
        val translateChunk: (String) -> Pair<String, String> = createSingleChunkTranslator(activeProvider, targetLang, sourceLang)

        var detected = sourceLang
        val translatedSubject = if (subject.isBlank()) "" else {
            val (t, lang) = translateChunk(subject)
            if (lang.isNotBlank() && lang != "auto") detected = lang
            t
        }

        val batches = mutableListOf<List<HtmlTextSlot>>()
        var currentBatch = mutableListOf<HtmlTextSlot>()
        var currentLen = 0
        for (slot in slots) {
            val addLen = if (currentBatch.isEmpty()) slot.core.length else slot.core.length + 1
            if (currentBatch.isNotEmpty() && (currentLen + addLen > chunkLimit || currentBatch.size >= 40)) {
                batches.add(currentBatch)
                currentBatch = mutableListOf()
                currentLen = 0
            }
            currentBatch.add(slot)
            currentLen += if (currentBatch.size == 1) slot.core.length else slot.core.length + 1
        }
        if (currentBatch.isNotEmpty()) batches.add(currentBatch)

        fun applyBatch(batch: List<HtmlTextSlot>) {
            if (batch.isEmpty()) return
            if (batch.size == 1) {
                val item = batch[0]
                val (t, lang) = translateChunk(item.core)
                if ((detected == "auto" || detected.isBlank()) && lang.isNotBlank() && lang != "auto") detected = lang
                item.node.text(item.lead + t.trim() + item.trail)
                return
            }
            val joined = batch.joinToString("\n") { it.core }
            val (translated, lang) = translateChunk(joined)
            if ((detected == "auto" || detected.isBlank()) && lang.isNotBlank() && lang != "auto") detected = lang
            val lines = translated.replace("\r\n", "\n").split("\n").let { list ->
                if (list.size == batch.size + 1 && list.last().isBlank()) list.dropLast(1) else list
            }
            if (lines.size == batch.size) {
                for (i in batch.indices) {
                    val item = batch[i]
                    item.node.text(item.lead + lines[i].trim() + item.trail)
                }
            } else {
                val mid = batch.size / 2
                applyBatch(batch.subList(0, mid))
                applyBatch(batch.subList(mid, batch.size))
            }
        }

        for (batch in batches) {
            applyBatch(batch)
        }

        val translatedHtml = doc.outerHtml()
        val translatedPlain = doc.body().text().trim()
        return TranslateResult(
            translatedSubject = translatedSubject,
            translatedText = translatedPlain,
            translatedHtml = translatedHtml,
            detectedSourceLang = detected.ifBlank { "auto" },
            targetLang = targetLang,
            provider = activeProvider,
            cached = false,
            truncated = htmlTruncated,
        )
    }

    private fun createSingleChunkTranslator(
        activeProvider: String,
        targetLang: String,
        sourceLang: String,
    ): (String) -> Pair<String, String> = when (activeProvider) {
        "gateway" -> {
            val endpoint = resolveGatewayEndpoint()
            val apiKey = properties.apiKey.trim()
            val taskCode = properties.taskCode.trim()
            if (apiKey.isEmpty()) throw ApiException(501, "未配置翻译网关凭据（mailisle.translate.api-key）")
            if (taskCode.isEmpty()) throw ApiException(501, "未配置翻译任务编码（mailisle.translate.task-code）")
            val translator: (String) -> Pair<String, String> = { chunk ->
                callGatewayChunk(endpoint, apiKey, taskCode, chunk, targetLang, sourceLang)
            }
            translator
        }
        "openai" -> { chunk ->
            val res = translateWithOpenAi("", chunk, targetLang, sourceLang, false)
            res.translatedText to res.detectedSourceLang
        }
        "deepl" -> { chunk ->
            val res = translateWithDeepL("", chunk, targetLang, false)
            res.translatedText to res.detectedSourceLang
        }
        "libretranslate" -> { chunk ->
            val res = translateWithLibreTranslate("", chunk, targetLang, sourceLang, false)
            res.translatedText to res.detectedSourceLang
        }
        else -> { chunk -> callGoogleChunk(chunk, targetLang, sourceLang) }
    }

    internal fun resolveProvider(): String {
        val explicit = properties.provider.trim().lowercase()
        if (explicit == "console" || explicit == "answer-console") return "gateway"
        if (explicit != "auto" && explicit.isNotEmpty()) return explicit
        if (properties.apiKey.isNotBlank()) {
            if (properties.taskCode.isNotBlank() || properties.apiUrl.contains("/translation/gateway", ignoreCase = true)) {
                return "gateway"
            }
            if (properties.apiUrl.contains("deepl", ignoreCase = true)) return "deepl"
            return "openai"
        }
        if (properties.apiUrl.isNotBlank()) return "libretranslate"
        // Mail bodies never go to a third party unless the operator chose one. The keyless Google
        // endpoint is undocumented and has no service terms, so it needs provider=google explicitly.
        return NO_PROVIDER
    }

    internal fun resolveGatewayEndpoint(): String {
        val base = properties.apiUrl.trim().trimEnd('/')
        if (base.isEmpty()) throw ApiException(501, "未配置翻译网关地址（mailisle.translate.api-url）")
        return when {
            base.endsWith("/api/translation/gateway/text") -> base
            base.endsWith("/api/translation/gateway") -> "$base/text"
            base.endsWith("/api/translation") -> "$base/gateway/text"
            else -> "$base/api/translation/gateway/text"
        }
    }

    internal fun splitChunks(text: String, maxLen: Int = GOOGLE_CHUNK_CHARS): List<String> {
        if (text.length <= maxLen) return listOf(text)
        val chunks = mutableListOf<String>()
        val paragraphs = text.split("\n\n")
        val current = StringBuilder()
        fun flush() {
            if (current.isNotEmpty()) {
                chunks.add(current.toString())
                current.clear()
            }
        }
        for (para in paragraphs) {
            if (para.length > maxLen) {
                flush()
                var offset = 0
                while (offset < para.length) {
                    val end = (offset + maxLen).coerceAtMost(para.length)
                    var splitAt = end
                    if (end < para.length) {
                        val nl = para.lastIndexOf('\n', end)
                        val sp = para.lastIndexOf(' ', end)
                        if (nl > offset + maxLen / 2) splitAt = nl + 1
                        else if (sp > offset + maxLen / 2) splitAt = sp + 1
                    }
                    chunks.add(para.substring(offset, splitAt))
                    offset = splitAt
                }
            } else {
                val needed = if (current.isEmpty()) para.length else current.length + 2 + para.length
                if (needed > maxLen) flush()
                if (current.isNotEmpty()) current.append("\n\n")
                current.append(para)
            }
        }
        flush()
        return chunks
    }

    private fun translateWithGateway(
        subject: String,
        body: String,
        targetLang: String,
        sourceLang: String,
        truncated: Boolean,
    ): TranslateResult {
        val endpoint = resolveGatewayEndpoint()
        val apiKey = properties.apiKey.trim()
        val taskCode = properties.taskCode.trim()
        if (apiKey.isEmpty()) throw ApiException(501, "未配置翻译网关凭据（mailisle.translate.api-key）")
        if (taskCode.isEmpty()) throw ApiException(501, "未配置翻译任务编码（mailisle.translate.task-code）")

        var detected = sourceLang
        val translatedSubject = if (subject.isBlank()) "" else {
            val (t, lang) = callGatewayChunk(endpoint, apiKey, taskCode, subject, targetLang, sourceLang)
            if (lang.isNotBlank() && lang != "auto") detected = lang
            t
        }
        val chunkLimit = properties.maxChunkChars.coerceIn(500, 3_500)
        val translatedBody = if (body.isBlank()) "" else {
            val parts = splitChunks(body, chunkLimit)
            val joined = StringBuilder()
            for ((index, chunk) in parts.withIndex()) {
                val (t, lang) = callGatewayChunk(endpoint, apiKey, taskCode, chunk, targetLang, sourceLang)
                if ((detected == "auto" || detected.isBlank()) && lang.isNotBlank() && lang != "auto") detected = lang
                if (index > 0) joined.append("\n\n")
                joined.append(t)
            }
            joined.toString()
        }
        return TranslateResult(
            translatedSubject = translatedSubject,
            translatedText = translatedBody,
            detectedSourceLang = detected.ifBlank { "auto" },
            targetLang = targetLang,
            provider = "gateway",
            cached = false,
            truncated = truncated,
        )
    }

    private fun callGatewayChunk(
        endpoint: String,
        apiKey: String,
        taskCode: String,
        chunk: String,
        targetLang: String,
        sourceLang: String,
    ): Pair<String, String> {
        val source = sourceLang.ifBlank { "auto" }
        // The gateway bills once per request id. Deriving it from the content means a retry after a
        // timeout reuses the same request instead of paying for the same text again.
        val requestId = "mi-${sha256(mapper.writeValueAsBytes(listOf(taskCode, source, targetLang, chunk)))}"
        val payload = mapper.writeValueAsString(
            mapOf(
                "requestId" to requestId,
                "taskCode" to taskCode,
                "sourceText" to chunk,
                "sourceLanguage" to source,
                "targetLanguage" to targetLang,
            ),
        )
        val timeout = Duration.ofMillis(properties.timeoutMs.coerceIn(5_000, 45_000))
        val uri = URI.create(endpoint)
        for (attempt in 0..3) {
            val req = HttpRequest.newBuilder(uri)
                .timeout(timeout)
                .header("Content-Type", "application/json")
                .header("X-App-Key", apiKey)
                .POST(HttpRequest.BodyPublishers.ofString(payload))
                .build()
            val res = try {
                http.send(req, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
            } catch (e: Exception) {
                log.warn("Translate gateway error: {}", e.javaClass.simpleName)
                throw ApiException(502, "翻译网关暂时不可达，请稍后重试")
            }
            val parsed = runCatching { mapper.readTree(res.body()) }.getOrNull()
            if (res.statusCode() == 202 || parsed?.path("status")?.asText() == "running") {
                if (attempt < 3) {
                    Thread.sleep(600)
                    continue
                }
                throw ApiException(504, "翻译处理超时，请稍后重试")
            }
            if (res.statusCode() == 429) {
                val msg = parsed?.path("message")?.asText("").orEmpty().ifBlank { "翻译额度已用尽或请求过于频繁，请稍后再试" }
                throw ApiException(429, msg)
            }
            if (res.statusCode() !in 200..299) {
                log.warn("Translate gateway status={} errorCode={}", res.statusCode(), parsed?.path("errorCode")?.asText(""))
                val msg = parsed?.path("message")?.asText("").orEmpty().ifBlank { "翻译网关返回错误（HTTP ${res.statusCode()}）" }
                throw ApiException(if (res.statusCode() == 503) 503 else 502, msg)
            }
            val status = parsed?.path("status")?.asText("") ?: ""
            if (status != "succeeded") {
                val errCode = parsed?.path("errorCode")?.asText("").orEmpty()
                log.warn("Translate gateway non-succeeded status={} errorCode={}", status, errCode)
                throw ApiException(502, "翻译服务暂不可用，请稍后重试")
            }
            val targetText = parsed?.path("targetText")?.asText("") ?: ""
            val detected = parsed?.path("sourceLanguage")?.asText("auto") ?: "auto"
            return targetText to detected
        }
        throw ApiException(504, "翻译处理超时，请稍后重试")
    }

    private fun translateWithGoogle(
        subject: String,
        body: String,
        targetLang: String,
        sourceLang: String,
        truncated: Boolean,
    ): TranslateResult {
        var detected = sourceLang
        val translatedSubject = if (subject.isBlank()) "" else {
            val (t, lang) = callGoogleChunk(subject, targetLang, sourceLang)
            if (lang.isNotBlank()) detected = lang
            t
        }
        val translatedBody = if (body.isBlank()) "" else {
            val parts = splitChunks(body, GOOGLE_CHUNK_CHARS)
            val joined = StringBuilder()
            for ((index, chunk) in parts.withIndex()) {
                val (t, lang) = callGoogleChunk(chunk, targetLang, sourceLang)
                if (detected == "auto" && lang.isNotBlank()) detected = lang
                if (index > 0) joined.append("\n\n")
                joined.append(t)
            }
            joined.toString()
        }
        return TranslateResult(
            translatedSubject = translatedSubject,
            translatedText = translatedBody,
            detectedSourceLang = detected.ifBlank { "auto" },
            targetLang = targetLang,
            provider = "google",
            cached = false,
            truncated = truncated,
        )
    }

    private fun callGoogleChunk(chunk: String, targetLang: String, sourceLang: String): Pair<String, String> {
        val sl = URLEncoder.encode(sourceLang.ifBlank { "auto" }, StandardCharsets.UTF_8)
        val tl = URLEncoder.encode(targetLang, StandardCharsets.UTF_8)
        val q = URLEncoder.encode(chunk, StandardCharsets.UTF_8)
        val sep = if (properties.googleEndpoint.contains('?')) "&" else "?"
        val uri = URI.create("${properties.googleEndpoint}${sep}client=gtx&sl=$sl&tl=$tl&dt=t&q=$q")
        val req = HttpRequest.newBuilder(uri)
            .timeout(Duration.ofMillis(properties.timeoutMs.coerceIn(3_000, 30_000)))
            .header("User-Agent", "MailIsle/1.0")
            .GET()
            .build()
        val res = sendHttp(req)
        val root = mapper.readTree(res.body())
        val sentences = root.path(0)
        if (!sentences.isArray) throw ApiException(502, "翻译服务返回格式异常，请稍后重试")
        val out = StringBuilder()
        for (segment in sentences) {
            val piece = segment.path(0)
            if (piece.isTextual) out.append(piece.asText())
        }
        val detected = root.path(2).asText("")
        return out.toString() to detected
    }

    private fun translateWithOpenAi(
        subject: String,
        body: String,
        targetLang: String,
        sourceLang: String,
        truncated: Boolean,
    ): TranslateResult {
        val endpoint = properties.apiUrl.trim().ifEmpty { "https://api.openai.com/v1/chat/completions" }
        val payload = mapOf(
            "model" to properties.model.ifBlank { "gpt-4o-mini" },
            "temperature" to 0.1,
            "response_format" to mapOf("type" to "json_object"),
            "messages" to listOf(
                mapOf(
                    "role" to "system",
                    "content" to "You are a precise email translator. Translate the email subject and body into $targetLang, preserving line breaks, tone, numbers, URLs, and email addresses. Respond ONLY with valid JSON: {\"detectedSourceLang\":\"<iso-code>\",\"translatedSubject\":\"...\",\"translatedText\":\"...\"}.",
                ),
                mapOf(
                    "role" to "user",
                    "content" to mapper.writeValueAsString(
                        mapOf("sourceLang" to sourceLang, "subject" to subject, "body" to body),
                    ),
                ),
            ),
        )
        val req = HttpRequest.newBuilder(URI.create(endpoint))
            .timeout(Duration.ofMillis(properties.timeoutMs.coerceIn(5_000, 60_000)))
            .header("Content-Type", "application/json")
            .header("Authorization", "Bearer ${properties.apiKey}")
            .POST(HttpRequest.BodyPublishers.ofString(mapper.writeValueAsString(payload)))
            .build()
        val res = sendHttp(req)
        val content = mapper.readTree(res.body())
            .path("choices").path(0).path("message").path("content").asText("")
        if (content.isBlank()) throw ApiException(502, "翻译模型未返回内容，请稍后重试")
        val cleaned = content.trim()
            .removePrefix("```json").removePrefix("```").removeSuffix("```").trim()
        val parsed: JsonNode = runCatching { mapper.readTree(cleaned) }
            .getOrElse { throw ApiException(502, "翻译模型返回格式无法解析") }
        return TranslateResult(
            translatedSubject = parsed.path("translatedSubject").asText(subject),
            translatedText = parsed.path("translatedText").asText(""),
            detectedSourceLang = parsed.path("detectedSourceLang").asText(sourceLang),
            targetLang = targetLang,
            provider = "openai",
            cached = false,
            truncated = truncated,
        )
    }

    private fun translateWithDeepL(
        subject: String,
        body: String,
        targetLang: String,
        truncated: Boolean,
    ): TranslateResult {
        val endpoint = properties.apiUrl.trim().ifEmpty { "https://api-free.deepl.com/v2/translate" }
        val deeplTarget = when (targetLang) {
            "zh-CN" -> "ZH-HANS"
            "zh-TW" -> "ZH-HANT"
            else -> targetLang.uppercase()
        }
        val texts = mutableListOf<String>()
        if (subject.isNotBlank()) texts.add(subject)
        if (body.isNotBlank()) texts.add(body)
        val req = HttpRequest.newBuilder(URI.create(endpoint))
            .timeout(Duration.ofMillis(properties.timeoutMs.coerceIn(5_000, 45_000)))
            .header("Content-Type", "application/json")
            .header("Authorization", "DeepL-Auth-Key ${properties.apiKey}")
            .POST(HttpRequest.BodyPublishers.ofString(mapper.writeValueAsString(mapOf("text" to texts, "target_lang" to deeplTarget))))
            .build()
        val res = sendHttp(req)
        val items = mapper.readTree(res.body()).path("translations")
        if (!items.isArray || items.isEmpty) throw ApiException(502, "DeepL 翻译返回异常")
        var idx = 0
        val detected = items[0].path("detected_source_language").asText("auto").lowercase()
        val tSubj = if (subject.isNotBlank()) items[idx++].path("text").asText("") else ""
        val tBody = if (body.isNotBlank() && idx < items.size()) items[idx].path("text").asText("") else ""
        return TranslateResult(
            translatedSubject = tSubj,
            translatedText = tBody,
            detectedSourceLang = detected,
            targetLang = targetLang,
            provider = "deepl",
            cached = false,
            truncated = truncated,
        )
    }

    private fun translateWithLibreTranslate(
        subject: String,
        body: String,
        targetLang: String,
        sourceLang: String,
        truncated: Boolean,
    ): TranslateResult {
        val endpoint = properties.apiUrl.trim().ifEmpty { throw ApiException(501, "未配置 LibreTranslate 服务地址") }
        val libreTarget = if (targetLang.startsWith("zh")) "zh" else targetLang
        fun call(q: String): Pair<String, String> {
            val payload = buildMap<String, Any> {
                put("q", q)
                put("source", sourceLang.ifBlank { "auto" })
                put("target", libreTarget)
                put("format", "text")
                if (properties.apiKey.isNotBlank()) put("api_key", properties.apiKey)
            }
            val req = HttpRequest.newBuilder(URI.create(endpoint))
                .timeout(Duration.ofMillis(properties.timeoutMs.coerceIn(5_000, 45_000)))
                .header("Content-Type", "application/json")
                .POST(HttpRequest.BodyPublishers.ofString(mapper.writeValueAsString(payload)))
                .build()
            val root = mapper.readTree(sendHttp(req).body())
            return root.path("translatedText").asText("") to root.path("detectedLanguage").path("language").asText("auto")
        }
        var detected = sourceLang
        val tSubj = if (subject.isBlank()) "" else call(subject).also { if (it.second.isNotBlank()) detected = it.second }.first
        val tBody = if (body.isBlank()) "" else call(body).also { if (detected == "auto" && it.second.isNotBlank()) detected = it.second }.first
        return TranslateResult(
            translatedSubject = tSubj,
            translatedText = tBody,
            detectedSourceLang = detected.ifBlank { "auto" },
            targetLang = targetLang,
            provider = "libretranslate",
            cached = false,
            truncated = truncated,
        )
    }

    private fun sendHttp(req: HttpRequest): HttpResponse<String> {
        val res = try {
            http.send(req, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
        } catch (e: Exception) {
            log.warn("Translate upstream error: {}", e.javaClass.simpleName)
            throw ApiException(502, "翻译服务暂时不可达，请稍后重试")
        }
        if (res.statusCode() == 429) throw ApiException(429, "翻译请求过于频繁，请稍后再试")
        if (res.statusCode() !in 200..299) {
            log.warn("Translate upstream status: {}", res.statusCode())
            throw ApiException(502, "翻译服务返回错误（HTTP ${res.statusCode()}）")
        }
        return res
    }
}

@RestController
@RequestMapping("/api/v1/translate")
class TranslateController(private val translateService: MailTranslateService) {
    @PostMapping
    fun translate(@Valid @RequestBody input: TranslateInput, request: HttpServletRequest): ApiResponse<TranslateResult> {
        return ApiResponse(data = translateService.translate(input, owner(request).id))
    }
}
