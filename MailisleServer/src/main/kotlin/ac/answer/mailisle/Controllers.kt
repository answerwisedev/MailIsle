package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.servlet.http.HttpServletRequest
import jakarta.validation.Valid
import org.springframework.http.CacheControl
import org.springframework.http.ContentDisposition
import org.springframework.http.HttpHeaders
import org.springframework.http.MediaType
import org.springframework.http.ResponseEntity
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.web.bind.annotation.*
import org.springframework.web.multipart.MultipartFile
import org.springframework.web.servlet.mvc.method.annotation.SseEmitter
import java.lang.management.ManagementFactory
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

private const val RESPONSE_CACHE_LIMIT = 2 * 1024 * 1024
private const val RESPONSE_CACHE_TOTAL_LIMIT = 8 * 1024 * 1024
// Switching between recent conversations or messages reuses their encoded bodies.
private const val RECENT_RESPONSES = 16
// Below proxy and graceful-shutdown limits, above typical idle-connection timeouts.
private const val CHANGE_WAIT_MS = 25_000L

internal fun revalidate(mapper: ObjectMapper, resource: String, data: Any): ResponseEntity<ByteArray> {
    val body = mapper.writeValueAsBytes(ApiResponse(data = data))
    return ResponseEntity.ok().contentType(MediaType.APPLICATION_JSON)
        .cacheControl(CacheControl.noStore())
        .eTag("W/\"mailisle-$resource-${sha256(body)}\"")
        .body(body)
}

/** Reuses encoded responses for recently viewed keys, bounded by entry count and total bytes. */
internal class ResponseCache<T : Any>(private val mapper: ObjectMapper, private val resource: String,
    private val maxEntries: Int = 1) {
    private data class Snapshot<T>(val data: T, val response: ResponseEntity<ByteArray>, val bytes: Int)

    private val snapshots = LinkedHashMap<Pair<String,String?>,Snapshot<T>>(maxEntries*2,0.75f,true)
    private var totalBytes = 0

    fun render(ownerId: String, data: T, key: String? = null): ResponseEntity<ByteArray> {
        val slot = ownerId to key
        synchronized(snapshots) { snapshots[slot] }?.takeIf { it.data == data }?.let { return it.response }
        val response = revalidate(mapper,resource,data)
        val bytes = response.body?.size ?: 0
        synchronized(snapshots) {
            snapshots.remove(slot)?.let { totalBytes -= it.bytes }
            if (bytes <= RESPONSE_CACHE_LIMIT) {
                snapshots[slot] = Snapshot(data,response,bytes)
                totalBytes += bytes
                val entries = snapshots.entries.iterator()
                while ((snapshots.size > maxEntries || totalBytes > RESPONSE_CACHE_TOTAL_LIMIT) && snapshots.size > 1) {
                    totalBytes -= entries.next().value.bytes
                    entries.remove()
                }
            }
        }
        return response
    }
}

@RestController
@RequestMapping("/api/v1")
class SystemController(private val auth: AuthService, private val oauth: OAuthProviders, private val discovery: MailboxDiscovery,
    private val gateways: GatewayRegistry, private val mobilePush: MobilePush? = null, private val translator: MailTranslateService? = null,
    private val aiAssistant: MailAiService? = null, private val socialAuth: SocialAuthService? = null,
    private val properties: MailProperties = MailProperties(),
    private val jdbc: JdbcTemplate? = null,
    private val changes: ChangeFeed? = null,
    private val mcp: McpController? = null,
    private val vault: SecretVault? = null) {
    @GetMapping("/health") fun health() = ApiResponse(data = mapOf("status" to "ok","application" to "MailIsle","version" to "1.0.7"))
    @GetMapping("/system/status") fun status() = ApiResponse(data = mapOf(
        "initialized" to auth.initialized(),
        "allowRegistration" to auth.allowRegistration(),
        "demoEnabled" to auth.demoEnabled(),
        "passwordRecovery" to true,
        "socialProviders" to (socialAuth?.configuredProviders() ?: emptyList<String>()),
    ))
    private fun isOperatorAuthorized(request: HttpServletRequest): Boolean {
        val expected = properties.metricsToken.trim()
        return if (expected.isNotEmpty()) {
            val provided = bearer(request)?.trim().orEmpty()
            provided.isNotEmpty() && MessageDigest.isEqual(
                expected.toByteArray(StandardCharsets.UTF_8),
                provided.toByteArray(StandardCharsets.UTF_8),
            )
        } else {
            val addr = request.remoteAddr.orEmpty()
            addr == "127.0.0.1" || addr == "::1" || addr == "0:0:0:0:0:0:0:1"
        }
    }

    /**
     * Non-PII operational metrics for operator monitoring (Coolify / Uptime Kuma / Prometheus scraper).
     * Requires Authorization: Bearer <mailisle.metrics-token> when configured, or loopback client IP otherwise.
     */
    @GetMapping("/system/metrics")
    fun metrics(request: HttpServletRequest): ResponseEntity<ApiResponse<Map<String, Any>>> {
        if (!isOperatorAuthorized(request)) {
            return ResponseEntity.status(403).body(ApiResponse(403, msg = "Metrics endpoint requires loopback access or configured metrics token"))
        }
        val runtime = Runtime.getRuntime()
        val usedHeapMb = (runtime.totalMemory() - runtime.freeMemory()) / (1024 * 1024)
        val maxHeapMb = runtime.maxMemory() / (1024 * 1024)
        val uptimeSec = ManagementFactory.getRuntimeMXBean().uptime / 1000L
        fun countTable(sql: String): Long = runCatching { jdbc?.queryForObject(sql, Long::class.java) ?: 0L }.getOrDefault(0L)
        return ResponseEntity.ok(
            ApiResponse(
                data = mapOf(
                    "uptimeSeconds" to uptimeSec,
                    "heapUsedMb" to usedHeapMb,
                    "heapMaxMb" to maxHeapMb,
                    "owners" to countTable("SELECT COUNT(*) FROM app_owner"),
                    "accounts" to countTable("SELECT COUNT(*) FROM mail_account"),
                    "cachedMessages" to countTable("SELECT COUNT(*) FROM mail_cache"),
                    "cachedBodies" to countTable("SELECT COUNT(*) FROM mail_cache WHERE detail_json IS NOT NULL"),
                    "activeSseSubscribers" to (changes?.subscriberCount() ?: 0),
                    "mcpToolCalls" to (mcp?.totalToolCalls?.get() ?: 0L),
                    "mcpRateLimited" to (mcp?.rateLimitedRequests?.get() ?: 0L),
                ),
            ),
        )
    }

    /** Non-secret key management status for operators (active provider, active kid, ciphertext format counts). */
    @GetMapping("/system/keys/status")
    fun keyStatus(request: HttpServletRequest): ResponseEntity<ApiResponse<Map<String, Any>>> {
        if (!isOperatorAuthorized(request)) {
            return ResponseEntity.status(403).body(ApiResponse(403, msg = "Key status endpoint requires loopback access or configured metrics token"))
        }
        val activeVault = vault ?: return ResponseEntity.status(501).body(ApiResponse(501, msg = "SecretVault unavailable"))
        return ResponseEntity.ok(ApiResponse(data = activeVault.statusSummary()))
    }

    /** Online idempotent key rotation across all persisted encrypted secret columns. Never exposes keys or plaintext. */
    @PostMapping("/system/keys/rotate")
    fun rotateKeys(request: HttpServletRequest): ResponseEntity<ApiResponse<KeyRotationSummary>> {
        if (!isOperatorAuthorized(request)) {
            return ResponseEntity.status(403).body(ApiResponse(403, msg = "Key rotation endpoint requires loopback access or configured metrics token"))
        }
        val activeVault = vault ?: return ResponseEntity.status(501).body(ApiResponse(501, msg = "SecretVault unavailable"))
        return ResponseEntity.ok(ApiResponse(data = activeVault.rotateAllSecrets()))
    }
    @GetMapping("/system/capabilities") fun capabilities() = ApiResponse(data = mapOf(
        "mailProtocols" to gateways.protocols(),
        "mailServerMode" to "EXTERNAL",
        "selfHostedImapSmtp" to true,
        "jmap" to ("JMAP" in gateways.protocols()),
        "accountSync" to true,
        "draftSync" to true,
        "mailServerProvisioning" to false,
        "interactiveOAuth" to oauth.views().any { it["configured"] == true },
        "oauthProviders" to oauth.views(),
        "conversationView" to true,
        "conversationReadConfirmation" to true,
        "archive" to true,
        "conversationArchive" to true,
        "spam" to true,
        "moveFolder" to true,
        "signatures" to true,
        "contacts" to true,
        "smartTriage" to true,
        "batchActions" to true,
        "undoSend" to true,
        "htmlCompose" to true,
        "scheduledSend" to true,
        "snooze" to true,
        "mute" to true,
        "unsubscribe" to true,
        "calendarInvite" to true,
        "calendarRsvp" to true,
        "rawExport" to true,
        "labels" to true,
        "rules" to true,
        "templates" to true,
        "folderManagement" to true,
        "localSearch" to true,
        "pushNotifications" to true,
        "translation" to (translator?.isEnabled() ?: false),
        "aiAssistant" to (aiAssistant?.isConfigured() ?: false),
        "mcp" to true,
        "mcpOAuth" to true,
        "sseEvents" to true,
        "pin" to true,
        "messageSnooze" to true,
        "nativePushPlatforms" to (mobilePush?.platforms?.sorted() ?: emptyList<String>()),
        "maxAttachmentBytes" to 10 * 1024 * 1024,
        "maxSendAttachmentBytes" to MAX_SEND_ATTACHMENT_BYTES,
        "maxSendAttachments" to MAX_SEND_ATTACHMENTS,
    ))
    @GetMapping("/providers") fun providers() = ApiResponse(data = providerPresets())
    @PostMapping("/providers/discover") fun discover(@Valid @RequestBody input: DiscoveryInput, request: HttpServletRequest): ApiResponse<MailboxConfiguration> {
        owner(request)
        return ApiResponse(data = discovery.discover(input.email))
    }
    @PostMapping("/auth/setup") fun setup(@Valid @RequestBody input: SetupInput) = ApiResponse(data = auth.setup(input))
    @PostMapping("/auth/register") fun register(@Valid @RequestBody input: RegisterInput, request: HttpServletRequest) =
        ApiResponse(data = auth.register(input, request.remoteAddr))
    @PostMapping("/auth/login") fun login(@Valid @RequestBody input: LoginInput, request: HttpServletRequest) = ApiResponse(data = auth.login(input,request.remoteAddr))
    @PostMapping("/auth/demo") fun demo(request: HttpServletRequest) = ApiResponse(data = auth.loginDemo(request.remoteAddr))
    @GetMapping("/auth/me") fun me(request: HttpServletRequest): ApiResponse<Map<String, Any>> {
        val current = owner(request)
        val expiresAt = auth.sessionExpiry(bearer(request))
        return ApiResponse(data = buildMap {
            put("id", current.id)
            put("username", current.username)
            if (expiresAt != null) put("expiresAt", expiresAt)
            put("demo", request.getAttribute("mailisleDemo") == true)
            val security = auth.security(current.id)
            put("hasPassword", security.hasPassword)
            put("hasRecoveryCode", security.hasRecoveryCode)
            put("identityProviders", security.identityProviders)
        })
    }
    @PostMapping("/auth/password") fun changePassword(@Valid @RequestBody input: ChangePasswordInput, request: HttpServletRequest): ApiResponse<Boolean> {
        auth.changePassword(owner(request).id, input, bearer(request))
        return ApiResponse(data = true)
    }
    @PostMapping("/auth/recovery-code") fun recoveryCode(@Valid @RequestBody input: RecoveryCodeInput, request: HttpServletRequest) =
        ApiResponse(data = auth.createRecoveryCode(owner(request).id, input.password, bearer(request)))
    @PostMapping("/auth/recover") fun recover(@Valid @RequestBody input: RecoverAccountInput, request: HttpServletRequest) =
        ApiResponse(data = auth.recover(input, request.remoteAddr))
    @PostMapping("/auth/reauth/social") fun reauthenticate(@RequestBody input: SocialAuthStartInput, request: HttpServletRequest): ApiResponse<SocialAuthStartView> {
        val social = socialAuth ?: throw ApiException(501, "此服务未启用该第三方登录方式")
        return ApiResponse(data = social.startReauthentication(input.provider, request.remoteAddr, owner(request).id, bearer(request)))
    }
    @PostMapping("/auth/logout") fun logout(request: HttpServletRequest): ApiResponse<Boolean> { auth.logout(bearer(request)); return ApiResponse(data = true) }
    @DeleteMapping("/auth/account") fun deleteAccount(@Valid @RequestBody input: DeleteAccountInput, request: HttpServletRequest): ApiResponse<Boolean> {
        auth.deleteAccount(owner(request).id, input.password, bearer(request))
        return ApiResponse(data = true)
    }
    @PostMapping("/auth/account/delete") fun deleteAccountPost(@Valid @RequestBody input: DeleteAccountInput, request: HttpServletRequest): ApiResponse<Boolean> {
        auth.deleteAccount(owner(request).id, input.password, bearer(request))
        return ApiResponse(data = true)
    }
}

@RestController
@RequestMapping("/api/v1/conversations")
class ConversationController(private val service: ConversationService, mapper: ObjectMapper,
    private val changes: ChangeFeed? = null, private val push: MailPushWatcher? = null) {
    private val listResponses = ResponseCache<List<ConversationView>>(mapper,"conversations")
    private val timelineResponses = ResponseCache<List<CachedMail>>(mapper,"conversations",RECENT_RESPONSES)
    private val pagedTimelineResponses = ResponseCache<ConversationTimeline>(mapper,"conversation-timeline",RECENT_RESPONSES)
    private val detailResponses = ResponseCache<MessageDetail>(mapper,"conversation-body",RECENT_RESPONSES)

    @GetMapping(produces = [MediaType.APPLICATION_JSON_VALUE])
    fun list(request: HttpServletRequest): ResponseEntity<ByteArray> {
        val ownerId = owner(request).id
        return listResponses.render(ownerId,service.list(ownerId))
    }

    /**
     * Long poll: returns once the owner's cached mail or accounts change after [after], or after about 25 s.
     * Clients can sync less often when all mailboxes use IDLE (`live`) or a mix of IDLE and fast polling (`fastPolling`).
     */
    @GetMapping("/changes") fun changes(@RequestParam(required=false) after: Long?, @RequestParam(defaultValue="false") delta: Boolean, request: HttpServletRequest): ApiResponse<Map<String,Any>> {
        val ownerId = owner(request).id
        val feed = changes ?: throw ApiException(501,"此服务未启用变更通知")
        push?.touch(ownerId)
        val revision = feed.await(ownerId,after,CHANGE_WAIT_MS)
        val monitoring = push?.monitoring(ownerId)
        val payload = mutableMapOf<String,Any>("revision" to revision,
            "live" to (monitoring == MailPushWatcher.Monitoring.IDLE),
            "fastPolling" to (monitoring == MailPushWatcher.Monitoring.FAST_POLL))
        if (delta && after != null && after != revision) {
            val contacts = feed.contacts(ownerId,after,revision)
            if (contacts != null) {
                val rows = service.list(ownerId,contacts)
                payload["updated"] = rows
                payload["removed"] = contacts - rows.map { it.id }.toSet()
            } else payload["reset"] = true
        }
        return ApiResponse(data=payload)
    }
    private val sseHeartbeats = Executors.newSingleThreadScheduledExecutor { task ->
        Thread(task, "sse-keepalive").apply { isDaemon = true }
    }

    /**
     * Real-time Server-Sent Events stream with Last-Event-ID resume, backed by ChangeFeed without blocking servlet threads.
     */
    @GetMapping("/events", produces = [MediaType.TEXT_EVENT_STREAM_VALUE])
    fun events(
        @RequestParam(required = false) after: Long?,
        @RequestHeader("Last-Event-ID", required = false) lastEventId: String?,
        request: HttpServletRequest,
    ): SseEmitter {
        val ownerId = owner(request).id
        val feed = changes ?: throw ApiException(501, "此服务未启用变更通知")
        push?.touch(ownerId)

        val emitter = SseEmitter(120_000L)
        val resumeAfter = lastEventId?.trim()?.toLongOrNull() ?: after
        val lastSent = AtomicLong(feed.current(ownerId))

        fun buildPayload(prevRev: Long?, nextRev: Long): Map<String, Any> {
            val monitoring = push?.monitoring(ownerId)
            val payload = mutableMapOf<String, Any>(
                "revision" to nextRev,
                "live" to (monitoring == MailPushWatcher.Monitoring.IDLE),
                "fastPolling" to (monitoring == MailPushWatcher.Monitoring.FAST_POLL),
            )
            if (prevRev != null && prevRev != nextRev) {
                val contacts = feed.contacts(ownerId, prevRev, nextRev)
                if (contacts != null) {
                    val rows = service.list(ownerId, contacts)
                    payload["updated"] = rows
                    payload["removed"] = contacts - rows.map { it.id }.toSet()
                } else {
                    payload["reset"] = true
                }
            }
            return payload
        }

        val initial = buildPayload(resumeAfter, lastSent.get())
        runCatching {
            emitter.send(SseEmitter.event().id(lastSent.get().toString()).name("connected").data(initial))
        }.onFailure {
            emitter.complete()
            return emitter
        }

        val unsubscribe = feed.subscribe(ownerId) { rev ->
            val prev = lastSent.getAndSet(rev)
            if (rev > prev) {
                runCatching {
                    emitter.send(SseEmitter.event().id(rev.toString()).name("change").data(buildPayload(prev, rev)))
                }.onFailure { emitter.complete() }
            }
        }
        val pingTask = sseHeartbeats.scheduleAtFixedRate({
            runCatching {
                push?.touch(ownerId)
                emitter.send(SseEmitter.event().comment("keepalive"))
            }.onFailure { emitter.complete() }
        }, 25, 25, TimeUnit.SECONDS)

        val cleanup = {
            pingTask.cancel(false)
            unsubscribe()
        }
        emitter.onCompletion(cleanup)
        emitter.onTimeout { cleanup(); emitter.complete() }
        emitter.onError { cleanup() }
        return emitter
    }

    @PostMapping("/sync") fun sync(@RequestParam(defaultValue="false") background: Boolean, request: HttpServletRequest) =
        ApiResponse(data=if (background) service.startSync(owner(request).id) else service.sync(owner(request).id))
    @GetMapping("/sync") fun syncStatus(request: HttpServletRequest) = ApiResponse(data=service.syncStatus(owner(request).id))
    @PostMapping("/seen") fun markAllRead(@RequestBody input: MarkReadInput, request: HttpServletRequest) =
        ApiResponse(data=service.markAllRead(owner(request).id,input.accountId))
    @PostMapping("/{id}/seen") fun markConversationRead(@PathVariable id: String, request: HttpServletRequest) =
        ApiResponse(data=service.markAllRead(owner(request).id,null,id))
    @PostMapping("/history") fun history(@RequestBody query: HistoryQuery, request: HttpServletRequest) =
        ApiResponse(data=service.history(owner(request).id,query))
    @GetMapping("/{id}", produces = [MediaType.APPLICATION_JSON_VALUE])
    fun messages(@PathVariable id: String, request: HttpServletRequest,
        @RequestParam(required=false) view: String?, @RequestParam(required=false) beforeAt: Long?,
        @RequestParam(required=false) beforeId: String?, @RequestParam(required=false) sentAccount: String?,
        @RequestParam(required=false) sentMessageId: String?, @RequestParam(required=false) replyAccount: String?): ResponseEntity<ByteArray> {
        val ownerId = owner(request).id
        if (view == null) return timelineResponses.render(ownerId,service.messages(ownerId,id),id)
        if (view !in setOf("unread","earlier") || (beforeAt == null) != (beforeId == null) ||
            beforeId?.length?.let { it !in 1..64 } == true || (beforeAt != null && view != "earlier") ||
            (sentAccount == null) != (sentMessageId == null) || sentAccount?.length?.let { it !in 1..36 } == true ||
            sentMessageId?.length?.let { it !in 1..998 } == true || (sentAccount != null && view != "unread") ||
            replyAccount?.let { it.length !in 1..36 || view != "unread" } == true)
            throw ApiException(400,"邮件分页条件无效")
        val before = beforeAt?.let { TimelineCursor(it,checkNotNull(beforeId)) }
        val page = service.timeline(ownerId,id,if (view == "unread") 100 else 30,view == "unread",before,sentAccount,sentMessageId,replyAccount)
        return pagedTimelineResponses.render(ownerId,page,"$id/$view/$beforeAt/$beforeId/$replyAccount")
    }
    @GetMapping("/{id}/messages/{messageId}", produces=[MediaType.APPLICATION_JSON_VALUE])
    fun detail(@PathVariable id: String, @PathVariable messageId: String,
        @RequestParam(defaultValue="true") markSeen: Boolean, request: HttpServletRequest): ResponseEntity<*> {
        val ownerId = owner(request).id
        val detail = service.detail(ownerId,id,messageId,markSeen)
        return if (markSeen) ResponseEntity.ok(ApiResponse(data=detail))
            else detailResponses.render(ownerId,detail,"$id/$messageId")
    }
    @PatchMapping("/{id}/messages/{messageId}/seen") fun seen(@PathVariable id: String, @PathVariable messageId: String,
        request: HttpServletRequest): ApiResponse<Boolean> {
        service.markRead(owner(request).id,id,messageId)
        return ApiResponse(data=true)
    }
    @PatchMapping("/{id}/messages/{messageId}/starred") fun starred(@PathVariable id: String, @PathVariable messageId: String,
        @Valid @RequestBody input: StarredInput, request: HttpServletRequest) = ApiResponse(data=service.starred(owner(request).id,id,messageId,input.starred!!))
    @PostMapping("/{id}/messages/{messageId}/trash") fun trash(@PathVariable id: String, @PathVariable messageId: String,
        @RequestParam(defaultValue="false") receipt: Boolean, request: HttpServletRequest): ApiResponse<Any> {
        val result = service.trash(owner(request).id,id,messageId)
        return ApiResponse(data=if (receipt) result else true)
    }
    @PostMapping("/{id}/messages/{messageId}/archive") fun archive(@PathVariable id: String, @PathVariable messageId: String,
        @RequestParam(defaultValue="false") includeSummary: Boolean,
        @RequestParam(defaultValue="false") receipt: Boolean, request: HttpServletRequest): ApiResponse<Any> {
        val result = service.archive(owner(request).id,id,messageId)
        return ApiResponse(data=if (receipt) result else if (includeSummary) result.summary ?: true else true)
    }
    @PostMapping("/{id}/messages/{messageId}/spam") fun spam(@PathVariable id: String, @PathVariable messageId: String, @RequestParam(defaultValue="false") receipt: Boolean, request: HttpServletRequest): ApiResponse<Any> {
        val result = service.markSpam(owner(request).id,id,messageId)
        return ApiResponse(data=if (receipt) result else true)
    }
    @PostMapping("/{id}/messages/{messageId}/move") fun move(@PathVariable id: String, @PathVariable messageId: String,
        @Valid @RequestBody input: MoveInput, @RequestParam(defaultValue="false") receipt: Boolean, request: HttpServletRequest): ApiResponse<Any> {
        val result = service.move(owner(request).id,id,messageId,input.folder)
        return ApiResponse(data=if (receipt) result else true)
    }
    @PatchMapping("/{id}/snooze") fun snooze(@PathVariable id: String, @RequestBody input: SnoozeInput, request: HttpServletRequest): ApiResponse<Boolean> {
        service.setSnooze(owner(request).id, id, input.until); return ApiResponse(data=true)
    }
    @PatchMapping("/{id}/archive") fun archiveConversation(@PathVariable id: String, @RequestBody input: ArchiveConversationInput,
        request: HttpServletRequest): ApiResponse<Boolean> {
        service.setArchived(owner(request).id,id,input.archived)
        return ApiResponse(data=true)
    }
    @PatchMapping("/{id}/mute") fun mute(@PathVariable id: String, @RequestBody input: MuteInput, request: HttpServletRequest): ApiResponse<Boolean> {
        service.setMuted(owner(request).id, id, input.muted); return ApiResponse(data=true)
    }
}

@RestController
@RequestMapping("/api/v1/contacts")
class ContactController(private val service: ConversationService) {
    @GetMapping fun list(@RequestParam(required = false) q: String?, @RequestParam(defaultValue = "20") limit: Int,
        request: HttpServletRequest): ApiResponse<List<ContactSuggestion>> {
        if (limit !in 1..50) throw ApiException(400,"每次最多返回 50 条联系人建议")
        return ApiResponse(data = service.contacts(owner(request).id,q,limit))
    }
    @GetMapping("/history") fun history(@RequestParam email: String, @RequestParam(required = false) subject: String?,
        @RequestParam(defaultValue = "50") limit: Int, request: HttpServletRequest): ApiResponse<ContactHistoryResponse> {
        if (limit !in 1..100) throw ApiException(400,"每次最多返回 100 条往来历史")
        return ApiResponse(data = service.contactHistory(owner(request).id,email,subject,limit))
    }
}

@RestController
@RequestMapping("/api/v1/oauth")
class OAuthController(private val providers: OAuthProviders, private val service: OAuthService) {
    @GetMapping("/providers") fun providers() = ApiResponse(data=providers.views())
    @PostMapping("/flows") fun begin(@RequestBody input: OAuthStartInput, request: HttpServletRequest) = ApiResponse(data=service.begin(owner(request).id,input))
    @GetMapping("/flows/{id}") fun status(@PathVariable id: String, request: HttpServletRequest) = ApiResponse(data=service.status(owner(request).id,id))
    @DeleteMapping("/flows/{id}") fun cancel(@PathVariable id: String, request: HttpServletRequest): ApiResponse<Boolean> {
        service.cancel(owner(request).id,id); return ApiResponse(data=true)
    }
    @GetMapping("/callback/{provider}", produces=[MediaType.TEXT_HTML_VALUE])
    fun callback(@PathVariable provider: String, @RequestParam state: String, @RequestParam(required=false) code: String?,
        @RequestParam(required=false) error: String?): ResponseEntity<String> {
        service.callback(provider,state,code,error)
        return ResponseEntity.ok().header("Cache-Control","no-store").header("Referrer-Policy","no-referrer")
            .header("Content-Security-Policy","default-src 'none'; frame-ancestors 'none'")
            .body("<!doctype html><html lang=\"zh-CN\"><meta charset=\"utf-8\"><title>信屿邮箱授权</title><h1>授权步骤已结束</h1><p>请返回信屿查看邮箱连接结果。可以关闭此页面。</p></html>")
    }
}

@RestController
@RequestMapping("/api/v1/accounts")
class AccountController(private val accounts: AccountRepository, private val service: AccountService, private val gateways: GatewayRegistry,
    private val mapper: ObjectMapper) {
    @GetMapping(produces=[MediaType.APPLICATION_JSON_VALUE])
    fun list(request: HttpServletRequest) = revalidate(mapper,"accounts",accounts.list(owner(request).id))
    @PostMapping fun add(@Valid @RequestBody input: AccountInput, request: HttpServletRequest) =
        ResponseEntity.status(201).body(ApiResponse(data = service.save(owner(request).id,input)))
    @PutMapping("/{id}") fun update(@PathVariable id: String, @Valid @RequestBody input: AccountInput, request: HttpServletRequest) = ApiResponse(data = service.save(owner(request).id,input,id))
    @DeleteMapping("/{id}") fun delete(@PathVariable id: String, request: HttpServletRequest): ApiResponse<Boolean> {
        service.delete(owner(request).id,id); return ApiResponse(data = true)
    }
    @PostMapping("/{id}/check") fun check(@PathVariable id: String, request: HttpServletRequest): ApiResponse<Boolean> {
        val account = accounts.get(owner(request).id,id)
        gateways.forAccount(account).check(account)
        return ApiResponse(data = true)
    }
    @GetMapping("/{id}/folders") fun folders(@PathVariable id: String, request: HttpServletRequest): ApiResponse<List<FolderView>> {
        val account = accounts.get(owner(request).id,id)
        return ApiResponse(data = gateways.forAccount(account).folders(account))
    }
    @PostMapping("/{id}/folders") fun createFolder(@PathVariable id: String, @Valid @RequestBody input: FolderCreateInput,
        request: HttpServletRequest): ResponseEntity<ApiResponse<FolderView>> {
        val account = accounts.get(owner(request).id,id)
        return ResponseEntity.status(201).body(ApiResponse(data = gateways.forAccount(account).createFolder(account,input.name)))
    }
    @DeleteMapping("/{id}/folders") fun deleteFolder(@PathVariable id: String, @RequestParam path: String,
        request: HttpServletRequest): ApiResponse<Boolean> {
        val account = accounts.get(owner(request).id,id)
        gateways.forAccount(account).deleteFolder(account,path)
        return ApiResponse(data = true)
    }
}

@RestController
@RequestMapping("/api/v1")
class MailController(private val service: MailService, private val send: SendService, mapper: ObjectMapper,
    private val unsubscribeService: UnsubscribeService? = null, private val scheduledSends: ScheduledSendService? = null,
    private val rsvpService: CalendarRsvpService? = null, private val labelService: LabelService? = null) {
    private val inboxResponses = ResponseCache<InboxView>(mapper,"inbox")
    private val messageResponses = ResponseCache<MessageDetail>(mapper,"message",RECENT_RESPONSES)

    @GetMapping("/messages", produces=[MediaType.APPLICATION_JSON_VALUE])
    fun inbox(@RequestParam(required=false) accountId: String?, @RequestParam(defaultValue="INBOX") folder: String,
        @RequestParam(defaultValue="50") limit: Int, @RequestParam(defaultValue="false") cached: Boolean,
        request: HttpServletRequest): ResponseEntity<ByteArray> {
        if (limit !in 1..100) throw ApiException(400,"每次最多读取 100 封邮件")
        val ownerId = owner(request).id
        val view = if (cached) service.cachedInbox(ownerId,accountId,folder,limit)
            else service.inbox(ownerId,accountId,folder,limit)
        return inboxResponses.render(ownerId,view)
    }
    @GetMapping("/messages/search")
    fun search(@RequestParam(defaultValue="") q: String, @RequestParam(required=false) accountId: String?,
        @RequestParam(defaultValue="false") hasAttachment: Boolean, @RequestParam(defaultValue="false") unreadOnly: Boolean,
        @RequestParam(defaultValue="50") limit: Int, request: HttpServletRequest): ApiResponse<List<MessageSummary>> {
        if (limit !in 1..100) throw ApiException(400,"每次最多返回 100 条搜索结果")
        return ApiResponse(data = service.search(owner(request).id,q,accountId,hasAttachment,unreadOnly,limit))
    }
    @GetMapping("/messages/{id}", produces=[MediaType.APPLICATION_JSON_VALUE])
    fun detail(@PathVariable id: String, @RequestParam(defaultValue="false") cached: Boolean,
        request: HttpServletRequest): ResponseEntity<ByteArray> {
        val ownerId = owner(request).id
        val view = if (cached) service.cachedDetail(ownerId,id) else service.detail(ownerId,id)
        return messageResponses.render(ownerId,view,id)
    }
    @PatchMapping("/messages/{id}/seen") fun seen(@PathVariable id: String, @RequestBody input: SeenInput, request: HttpServletRequest): ApiResponse<Boolean> {
        service.seen(owner(request).id,id,input.seen); return ApiResponse(data = true)
    }
    @PatchMapping("/messages/{id}/starred") fun starred(@PathVariable id: String, @Valid @RequestBody input: StarredInput, request: HttpServletRequest): ApiResponse<Boolean> {
        service.starred(owner(request).id,id,input.starred!!); return ApiResponse(data = true)
    }
    @PostMapping("/messages/{id}/trash") fun trash(@PathVariable id: String, @RequestParam(defaultValue="false") receipt: Boolean, request: HttpServletRequest): ApiResponse<Any> {
        val result = service.trash(owner(request).id,id)
        return ApiResponse(data=if (receipt) result else true)
    }
    @PostMapping("/messages/{id}/archive") fun archive(@PathVariable id: String, @RequestParam(defaultValue="false") receipt: Boolean, request: HttpServletRequest): ApiResponse<Any> {
        val result = service.archive(owner(request).id,id)
        return ApiResponse(data=if (receipt) result else true)
    }
    @PostMapping("/messages/{id}/spam") fun spam(@PathVariable id: String, @RequestParam(defaultValue="false") receipt: Boolean, request: HttpServletRequest): ApiResponse<Any> {
        val result = service.markSpam(owner(request).id,id)
        return ApiResponse(data=if (receipt) result else true)
    }
    @PostMapping("/messages/{id}/move") fun move(@PathVariable id: String, @Valid @RequestBody input: MoveInput, @RequestParam(defaultValue="false") receipt: Boolean, request: HttpServletRequest): ApiResponse<Any> {
        val result = service.move(owner(request).id,id,input.folder)
        return ApiResponse(data=if (receipt) result else true)
    }
    @PostMapping("/messages/undo/{token}") fun undo(@PathVariable token: String, request: HttpServletRequest) =
        ApiResponse(data=service.undo(owner(request).id,token))
    @GetMapping("/accounts/{id}/trash/preview") fun previewTrash(@PathVariable id: String, request: HttpServletRequest) =
        ApiResponse(data=service.trashPreview(owner(request).id,id))
    @PostMapping("/accounts/{id}/trash/empty") fun emptyTrash(@PathVariable id: String,
        @Valid @RequestBody input: EmptyTrashInput, request: HttpServletRequest) =
        ApiResponse(data=service.emptyTrash(owner(request).id,id,input))
    @PostMapping("/messages/batch") fun batch(@Valid @RequestBody input: BatchMailInput, request: HttpServletRequest): ApiResponse<BatchMailResult> =
        ApiResponse(data = service.batch(owner(request).id,input))
    @PostMapping("/messages/{id}/unsubscribe") fun unsubscribe(@PathVariable id: String, request: HttpServletRequest): ApiResponse<UnsubscribeResult> =
        ApiResponse(data = (unsubscribeService ?: throw ApiException(501,"退订服务尚未启用")).unsubscribe(owner(request).id,id))
    @PostMapping("/messages/{id}/rsvp") fun rsvp(@PathVariable id: String, @Valid @RequestBody input: RsvpInput, request: HttpServletRequest): ResponseEntity<ApiResponse<SendResult>> =
        sendResponse((rsvpService ?: throw ApiException(501,"会议回执服务尚未启用")).rsvp(owner(request).id,id,input))
    @PutMapping("/messages/{id}/labels") fun setLabels(@PathVariable id: String, @RequestBody input: MessageLabelsInput, request: HttpServletRequest): ApiResponse<Boolean> {
        (labelService ?: throw ApiException(501,"标签服务尚未启用")).setMessageLabels(owner(request).id,id,input.labelIds)
        return ApiResponse(data = true)
    }
    @GetMapping("/messages/{id}/raw") fun raw(@PathVariable id: String, @RequestParam(defaultValue="false") inline: Boolean,
        request: HttpServletRequest): ResponseEntity<ByteArray> {
        val download = service.rawMessage(owner(request).id,id)
        val disp = if (inline) ContentDisposition.inline().filename(download.name,StandardCharsets.UTF_8).build()
            else ContentDisposition.attachment().filename(download.name,StandardCharsets.UTF_8).build()
        return ResponseEntity.ok()
            .contentType(if (inline) MediaType("text","plain",StandardCharsets.UTF_8) else MediaType("message","rfc822"))
            .header(HttpHeaders.CONTENT_DISPOSITION,disp.toString())
            .header("X-Content-Type-Options","nosniff")
            .body(download.bytes)
    }
    @DeleteMapping("/messages/{id}") fun permanentlyDelete(@PathVariable id: String, request: HttpServletRequest): ApiResponse<Boolean> {
        service.permanentlyDelete(owner(request).id,id)
        return ApiResponse(data = true)
    }
    @GetMapping("/messages/{id}/attachments/zip")
    fun attachmentsZip(@PathVariable id: String, request: HttpServletRequest): ResponseEntity<ByteArray> {
        val download = service.attachmentsZip(owner(request).id, id)
        return ResponseEntity.ok()
            .contentType(MediaType("application", "zip"))
            .header(HttpHeaders.CONTENT_DISPOSITION, ContentDisposition.attachment().filename(download.name, StandardCharsets.UTF_8).build().toString())
            .header("X-Content-Type-Options", "nosniff")
            .body(download.bytes)
    }
    @GetMapping("/messages/{id}/attachments/{part}") fun attachment(@PathVariable id: String, @PathVariable part: String, request: HttpServletRequest): ResponseEntity<ByteArray> {
        val download = service.attachment(owner(request).id,id,part)
        return ResponseEntity.ok().contentType(MediaType.APPLICATION_OCTET_STREAM)
            .header(HttpHeaders.CONTENT_DISPOSITION,ContentDisposition.attachment().filename(download.name,StandardCharsets.UTF_8).build().toString())
            .header("X-Content-Type-Options","nosniff").body(download.bytes)
    }
    @GetMapping("/messages/{id}/attachments/{part}/preview")
    fun attachmentPreview(
        @PathVariable id: String,
        @PathVariable part: String,
        request: HttpServletRequest,
    ): ApiResponse<Map<String, Any?>> {
        val download = service.attachment(owner(request).id, id, part)
        val extracted = AttachmentTextExtractor.extract(download)
        val ext = download.name.substringAfterLast('.', "").lowercase(java.util.Locale.ROOT)
        val format = when {
            ext == "xlsx" || extracted.contentType == "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" -> "xlsx"
            ext == "docx" || extracted.contentType == "application/vnd.openxmlformats-officedocument.wordprocessingml.document" -> "docx"
            ext == "csv" || extracted.contentType == "text/csv" -> "csv"
            ext == "tsv" || extracted.contentType == "text/tab-separated-values" -> "tsv"
            ext == "md" || ext == "markdown" -> "markdown"
            ext == "json" || extracted.contentType == "application/json" -> "json"
            ext == "ics" || ext == "ical" || extracted.contentType == "text/calendar" -> "ics"
            ext == "pdf" || extracted.contentType == "application/pdf" -> "pdf"
            else -> "text"
        }
        return ApiResponse(
            data = mapOf(
                "name" to download.name,
                "contentType" to extracted.contentType,
                "format" to format,
                "text" to extracted.text,
                "truncated" to extracted.truncated,
                "charCount" to extracted.text.length,
                "size" to download.bytes.size,
                "note" to extracted.note,
            ),
        )
    }
    @PostMapping("/send", consumes=[MediaType.APPLICATION_JSON_VALUE,"application/*+json"])
    fun send(@Valid @RequestBody input: SendInput, request: HttpServletRequest) = sendResponse(send.send(owner(request).id,input))
    @PostMapping("/send", consumes=[MediaType.MULTIPART_FORM_DATA_VALUE])
    fun sendMultipart(@Valid @RequestPart("message") input: SendInput,
        @RequestPart("attachments") files: List<MultipartFile>, request: HttpServletRequest): ResponseEntity<ApiResponse<SendResult>> {
        val ownerId = owner(request).id
        if (files.size > MAX_SEND_ATTACHMENTS || files.sumOf { it.size } > MAX_SEND_ATTACHMENT_BYTES)
            throw ApiException(413,"每封邮件最多 8 个附件，合计不超过 10 MB")
        return sendResponse(send.send(ownerId,input,files.map { OutboundAttachment(it.originalFilename.orEmpty(),it.bytes) }))
    }
    private fun sendResponse(result: SendResult) = ResponseEntity.status(if (result.status == "SENT") 200 else 202).body(ApiResponse(data=result))
    @GetMapping("/send/{id}") fun sendStatus(@PathVariable id: String, request: HttpServletRequest) = ApiResponse(data = send.status(owner(request).id,id))

    @GetMapping("/scheduled-sends")
    fun listScheduled(request: HttpServletRequest): ApiResponse<List<ScheduledSendView>> =
        ApiResponse(data = (scheduledSends ?: throw ApiException(501,"定时发送服务尚未启用")).list(owner(request).id))

    @PostMapping("/scheduled-sends", consumes=[MediaType.APPLICATION_JSON_VALUE,"application/*+json"])
    fun scheduleJson(@Valid @RequestBody input: ScheduleSendRequest, request: HttpServletRequest): ResponseEntity<ApiResponse<ScheduledSendView>> =
        ResponseEntity.status(201).body(ApiResponse(data = (scheduledSends ?: throw ApiException(501,"定时发送服务尚未启用")).schedule(owner(request).id,input.message,input.sendAt)))

    @PostMapping("/scheduled-sends", consumes=[MediaType.MULTIPART_FORM_DATA_VALUE])
    fun scheduleMultipart(@Valid @RequestPart("message") input: ScheduleSendRequest,
        @RequestPart("attachments") files: List<MultipartFile>, request: HttpServletRequest): ResponseEntity<ApiResponse<ScheduledSendView>> {
        if (files.size > MAX_SEND_ATTACHMENTS || files.sumOf { it.size } > MAX_SEND_ATTACHMENT_BYTES)
            throw ApiException(413,"每封邮件最多 8 个附件，合计不超过 10 MB")
        return ResponseEntity.status(201).body(ApiResponse(data = (scheduledSends ?: throw ApiException(501,"定时发送服务尚未启用")).schedule(
            owner(request).id,input.message,input.sendAt,files.map { OutboundAttachment(it.originalFilename.orEmpty(),it.bytes) })))
    }

    @DeleteMapping("/scheduled-sends/{id}")
    fun cancelScheduled(@PathVariable id: String, request: HttpServletRequest): ApiResponse<Boolean> {
        (scheduledSends ?: throw ApiException(501,"定时发送服务尚未启用")).cancel(owner(request).id,id); return ApiResponse(data = true)
    }
}
