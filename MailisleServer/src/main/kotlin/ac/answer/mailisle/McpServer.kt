package ac.answer.mailisle

import com.fasterxml.jackson.databind.JsonNode
import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.servlet.http.HttpServletRequest
import org.jsoup.Jsoup
import org.springframework.http.HttpHeaders
import org.springframework.http.HttpStatus
import org.springframework.http.MediaType
import org.springframework.http.ResponseEntity
import org.springframework.web.bind.annotation.*
import java.util.UUID
import java.util.concurrent.atomic.AtomicLong

private const val MCP_PROTOCOL_VERSION = "2025-03-26"
private const val MCP_MAX_BODY_CHARS = 60_000
private const val MCP_THREAD_MSG_MAX_CHARS = 6_000
private val MCP_THREAD_PREFIX_RE = Regex("""^(?:(?:re|fwd?|fw|回复|转发)\s*[:：]\s*)+""", RegexOption.IGNORE_CASE)

/**
 * Built-in remote MCP (Model Context Protocol) Streamable HTTP server at `/api/v1/mcp`.
 *
 * Allows unauthenticated MCP introspection (`initialize`, `notifications/initialized`, `ping`, `tools/list`)
 * so MCP clients and directories (such as Glama) can perform health checks and tool discovery
 * without credentials. Tool execution (`tools/call`) and scoped tool filtering authenticate
 * exclusively via scoped Personal Access Tokens (`Authorization: Bearer mi_pat_...`), enforce
 * per-tool scopes (`read`, `triage`, `draft`, `send`), never expose underlying mailbox
 * credentials, and never expose permanent deletion.
 */
@RestController
@RequestMapping("/api/v1/mcp")
class McpController(
    private val tokens: ApiTokenService,
    private val accounts: AccountRepository,
    private val gateways: GatewayRegistry,
    private val mail: MailService,
    private val conversations: ConversationService,
    private val drafts: DraftService,
    private val send: SendService,
    private val labels: LabelService,
    private val audit: McpAuditService,
    private val mapper: ObjectMapper,
    private val properties: MailProperties = MailProperties(),
    private val savedSearches: SavedSearchService? = null,
) {
    private val rateLimiter = OwnerRateLimiter(perMinute = 60, perDay = 5_000)
    private val anonRateLimiter = OwnerRateLimiter(perMinute = 60, perDay = 2_000)
    internal val totalToolCalls = AtomicLong(0)
    internal val rateLimitedRequests = AtomicLong(0)

    private data class ToolAnnotations(
        val title: String,
        val readOnlyHint: Boolean,
        val destructiveHint: Boolean,
        val idempotentHint: Boolean,
        val openWorldHint: Boolean,
    ) {
        fun toMap(): Map<String, Any> = mapOf(
            "title" to title,
            "readOnlyHint" to readOnlyHint,
            "destructiveHint" to destructiveHint,
            "idempotentHint" to idempotentHint,
            "openWorldHint" to openWorldHint,
        )
    }

    private data class ToolDef(
        val name: String,
        val scope: String,
        val title: String,
        val description: String,
        val annotations: ToolAnnotations,
        val inputSchema: Map<String, Any>,
    )

    private val allTools = listOf(
        ToolDef(
            name = "list_accounts",
            scope = ApiTokenScopes.READ,
            title = "List Email Accounts",
            description = "List all connected email accounts in MailIsle (id, name, email, protocol). Never returns credentials.",
            annotations = ToolAnnotations(
                title = "List Email Accounts",
                readOnlyHint = true,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = false,
            ),
            inputSchema = mapOf("type" to "object", "properties" to emptyMap<String, Any>()),
        ),
        ToolDef(
            name = "list_inbox",
            scope = ApiTokenScopes.READ,
            title = "List Inbox Messages",
            description = "List recent INBOX messages across all accounts or a specific accountId.",
            annotations = ToolAnnotations(
                title = "List Inbox Messages",
                readOnlyHint = true,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = false,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "properties" to mapOf(
                    "accountId" to mapOf("type" to "string", "description" to "Optional mailbox account ID to filter by."),
                    "limit" to mapOf("type" to "integer", "description" to "Max messages to return (1-50, default 20)."),
                ),
            ),
        ),
        ToolDef(
            name = "list_folders",
            scope = ApiTokenScopes.READ,
            title = "List Mailbox Folders",
            description = "List all folders available on a connected email account (e.g. INBOX, Archive, Sent, Trash, custom folders) before calling sync_folder.",
            annotations = ToolAnnotations(
                title = "List Mailbox Folders",
                readOnlyHint = true,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = true,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("accountId"),
                "properties" to mapOf(
                    "accountId" to mapOf("type" to "string", "description" to "Mailbox account ID from list_accounts."),
                ),
            ),
        ),
        ToolDef(
            name = "sync_folder",
            scope = ApiTokenScopes.READ,
            title = "Sync Mailbox Folder",
            description = "Force a live sync of a mailbox folder from the remote IMAP/JMAP server into MailIsle's cache and return refreshed messages with up-to-date IDs. Call this when an operation fails with a stale UIDValidity / changed identifier error (409) or to refresh non-INBOX folders such as Archive or Sent.",
            annotations = ToolAnnotations(
                title = "Sync Mailbox Folder",
                readOnlyHint = true,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = true,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("accountId"),
                "properties" to mapOf(
                    "accountId" to mapOf("type" to "string", "description" to "Mailbox account ID from list_accounts."),
                    "folder" to mapOf("type" to "string", "description" to "Folder path to sync (default 'INBOX'; e.g. 'Archive', 'Sent', '[Gmail]/All Mail')."),
                    "limit" to mapOf("type" to "integer", "description" to "Max recent messages to sync and return (1-100, default 50)."),
                ),
            ),
        ),
        ToolDef(
            name = "search_emails",
            scope = ApiTokenScopes.READ,
            title = "Search Emails",
            description = "Search cached emails using full-text query, quoted phrases, -negation, and operators: from:, to:, subject:, filename:, label:, is:unread, is:read, is:starred, has:attachment, in:inbox|sent|archive|trash|junk|anywhere, after:YYYY-MM-DD, before:YYYY-MM-DD, newer_than:7d|2w|3m|1y, older_than:30d.",
            annotations = ToolAnnotations(
                title = "Search Emails",
                readOnlyHint = true,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = false,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("query"),
                "properties" to mapOf(
                    "query" to mapOf("type" to "string", "description" to "Search query text and/or operators."),
                    "accountId" to mapOf("type" to "string", "description" to "Optional mailbox account ID."),
                    "unreadOnly" to mapOf("type" to "boolean", "description" to "Only return unread messages."),
                    "hasAttachment" to mapOf("type" to "boolean", "description" to "Only return messages with attachments."),
                    "limit" to mapOf("type" to "integer", "description" to "Max results (1-50, default 20)."),
                ),
            ),
        ),
        ToolDef(
            name = "read_email",
            scope = ApiTokenScopes.READ,
            title = "Read Email",
            description = "Read the full content (headers, plain text body, attachment metadata) of an email by its message id.",
            annotations = ToolAnnotations(
                title = "Read Email",
                readOnlyHint = true,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = true,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("id"),
                "properties" to mapOf(
                    "id" to mapOf("type" to "string", "description" to "Encoded message ID from list_inbox or search_emails."),
                ),
            ),
        ),
        ToolDef(
            name = "read_attachment_text",
            scope = ApiTokenScopes.READ,
            title = "Read Attachment Text",
            description = "Extract plain text from an email attachment (plain text, CSV, Markdown, JSON, XML, ICS, HTML, DOCX, XLSX, or text-layer PDF up to 5 MB) using the part identifier returned by read_email.",
            annotations = ToolAnnotations(
                title = "Read Attachment Text",
                readOnlyHint = true,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = true,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("id", "part"),
                "properties" to mapOf(
                    "id" to mapOf("type" to "string", "description" to "Encoded message ID from read_email."),
                    "part" to mapOf("type" to "string", "description" to "Attachment part identifier from read_email.attachments."),
                ),
            ),
        ),
        ToolDef(
            name = "read_thread",
            scope = ApiTokenScopes.READ,
            title = "Read Email Thread",
            description = "Read an entire same-subject email thread in chronological order (oldest to newest) starting from any message id in that thread, returning compact plain-text bodies and attachment metadata in a single call.",
            annotations = ToolAnnotations(
                title = "Read Email Thread",
                readOnlyHint = true,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = true,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("id"),
                "properties" to mapOf(
                    "id" to mapOf("type" to "string", "description" to "Any encoded message ID belonging to the thread."),
                    "maxMessages" to mapOf("type" to "integer", "description" to "Max messages to include in chronological order (1-15, default 8)."),
                ),
            ),
        ),
        ToolDef(
            name = "list_saved_searches",
            scope = ApiTokenScopes.READ,
            title = "List Smart Views (Saved Searches)",
            description = "List the user's synced Smart Views (named saved search queries) so you can pass their query directly into search_emails.",
            annotations = ToolAnnotations(
                title = "List Smart Views (Saved Searches)",
                readOnlyHint = true,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = false,
            ),
            inputSchema = mapOf("type" to "object", "properties" to emptyMap<String, Any>()),
        ),
        ToolDef(
            name = "list_conversations",
            scope = ApiTokenScopes.READ,
            title = "List Conversations",
            description = "List recent contact conversations with unread counts and latest subjects.",
            annotations = ToolAnnotations(
                title = "List Conversations",
                readOnlyHint = true,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = false,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "properties" to mapOf(
                    "limit" to mapOf("type" to "integer", "description" to "Max conversations to return (1-50, default 20)."),
                ),
            ),
        ),
        ToolDef(
            name = "get_contact_history",
            scope = ApiTokenScopes.READ,
            title = "Get Contact History",
            description = "Get email history exchanged with a specific contact email address.",
            annotations = ToolAnnotations(
                title = "Get Contact History",
                readOnlyHint = true,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = false,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("email"),
                "properties" to mapOf(
                    "email" to mapOf("type" to "string", "description" to "Contact email address."),
                    "limit" to mapOf("type" to "integer", "description" to "Max items (1-30, default 15)."),
                ),
            ),
        ),
        ToolDef(
            name = "mark_read",
            scope = ApiTokenScopes.TRIAGE,
            title = "Mark Email Read or Unread",
            description = "Mark an email as read (seen=true) or unread (seen=false).",
            annotations = ToolAnnotations(
                title = "Mark Email Read or Unread",
                readOnlyHint = false,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = true,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("id", "seen"),
                "properties" to mapOf(
                    "id" to mapOf("type" to "string", "description" to "Message ID."),
                    "seen" to mapOf("type" to "boolean", "description" to "True to mark read, false to mark unread."),
                ),
            ),
        ),
        ToolDef(
            name = "star_email",
            scope = ApiTokenScopes.TRIAGE,
            title = "Star or Unstar Email",
            description = "Star or unstar an email.",
            annotations = ToolAnnotations(
                title = "Star or Unstar Email",
                readOnlyHint = false,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = true,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("id", "starred"),
                "properties" to mapOf(
                    "id" to mapOf("type" to "string", "description" to "Message ID."),
                    "starred" to mapOf("type" to "boolean", "description" to "True to star, false to unstar."),
                ),
            ),
        ),
        ToolDef(
            name = "archive_email",
            scope = ApiTokenScopes.TRIAGE,
            title = "Archive Email",
            description = "Archive an email (moves it out of INBOX to Archive; reversible).",
            annotations = ToolAnnotations(
                title = "Archive Email",
                readOnlyHint = false,
                destructiveHint = false,
                idempotentHint = false,
                openWorldHint = true,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("id"),
                "properties" to mapOf(
                    "id" to mapOf("type" to "string", "description" to "Message ID."),
                ),
            ),
        ),
        ToolDef(
            name = "trash_email",
            scope = ApiTokenScopes.TRIAGE,
            title = "Move Email to Trash",
            description = "Move an email to Trash (reversible; never permanently deletes).",
            annotations = ToolAnnotations(
                title = "Move Email to Trash",
                readOnlyHint = false,
                destructiveHint = true,
                idempotentHint = false,
                openWorldHint = true,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("id"),
                "properties" to mapOf(
                    "id" to mapOf("type" to "string", "description" to "Message ID."),
                ),
            ),
        ),
        ToolDef(
            name = "list_labels",
            scope = ApiTokenScopes.READ,
            title = "List Labels",
            description = "List custom mail labels configured by the user.",
            annotations = ToolAnnotations(
                title = "List Labels",
                readOnlyHint = true,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = false,
            ),
            inputSchema = mapOf("type" to "object", "properties" to emptyMap<String, Any>()),
        ),
        ToolDef(
            name = "set_email_labels",
            scope = ApiTokenScopes.TRIAGE,
            title = "Set Email Labels",
            description = "Assign custom label IDs to an email.",
            annotations = ToolAnnotations(
                title = "Set Email Labels",
                readOnlyHint = false,
                destructiveHint = false,
                idempotentHint = true,
                openWorldHint = false,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("id", "labelIds"),
                "properties" to mapOf(
                    "id" to mapOf("type" to "string", "description" to "Message ID."),
                    "labelIds" to mapOf(
                        "type" to "array",
                        "items" to mapOf("type" to "string"),
                        "description" to "List of label IDs from list_labels.",
                    ),
                ),
            ),
        ),
        ToolDef(
            name = "create_draft",
            scope = ApiTokenScopes.DRAFT,
            title = "Create Email Draft",
            description = "Save a reply or new email as a draft in MailIsle so the user can review and send it manually.",
            annotations = ToolAnnotations(
                title = "Create Email Draft",
                readOnlyHint = false,
                destructiveHint = false,
                idempotentHint = false,
                openWorldHint = false,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("accountId", "to", "subject", "bodyText"),
                "properties" to mapOf(
                    "accountId" to mapOf("type" to "string", "description" to "Mailbox account ID to send from."),
                    "to" to mapOf("type" to "string", "description" to "Comma-separated recipient email addresses."),
                    "cc" to mapOf("type" to "string", "description" to "Optional comma-separated CC addresses."),
                    "subject" to mapOf("type" to "string", "description" to "Email subject."),
                    "bodyText" to mapOf("type" to "string", "description" to "Plain-text email body."),
                    "inReplyTo" to mapOf("type" to "string", "description" to "Optional Message-ID header when drafting a reply."),
                ),
            ),
        ),
        ToolDef(
            name = "create_reply_draft",
            scope = ApiTokenScopes.DRAFT,
            title = "Create Reply Draft",
            description = "Create a thread-aware reply draft for an existing email, automatically populating recipients, Re: subject, In-Reply-To header, account signature, and optional quoted original text for the user to review and send manually.",
            annotations = ToolAnnotations(
                title = "Create Reply Draft",
                readOnlyHint = false,
                destructiveHint = false,
                idempotentHint = false,
                openWorldHint = false,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("messageId", "bodyText"),
                "properties" to mapOf(
                    "messageId" to mapOf("type" to "string", "description" to "Encoded message ID to reply to."),
                    "bodyText" to mapOf("type" to "string", "description" to "Plain-text reply body written above the signature and quote."),
                    "replyAll" to mapOf("type" to "boolean", "description" to "Include original CC/other recipients (default false)."),
                    "includeQuote" to mapOf("type" to "boolean", "description" to "Include quoted original email below reply (default true)."),
                ),
            ),
        ),
        ToolDef(
            name = "send_email",
            scope = ApiTokenScopes.SEND,
            title = "Send Email",
            description = "Send an email immediately via SMTP/JMAP. Non-idempotent: pass a stable requestId UUID to prevent duplicate sends.",
            annotations = ToolAnnotations(
                title = "Send Email",
                readOnlyHint = false,
                destructiveHint = true,
                idempotentHint = false,
                openWorldHint = true,
            ),
            inputSchema = mapOf(
                "type" to "object",
                "required" to listOf("accountId", "to", "subject", "bodyText"),
                "properties" to mapOf(
                    "accountId" to mapOf("type" to "string", "description" to "Mailbox account ID."),
                    "to" to mapOf("type" to "array", "items" to mapOf("type" to "string"), "description" to "Recipient email addresses."),
                    "cc" to mapOf("type" to "array", "items" to mapOf("type" to "string"), "description" to "Optional CC addresses."),
                    "subject" to mapOf("type" to "string", "description" to "Email subject."),
                    "bodyText" to mapOf("type" to "string", "description" to "Plain-text body."),
                    "inReplyTo" to mapOf("type" to "string", "description" to "Optional Message-ID header."),
                    "requestId" to mapOf("type" to "string", "description" to "Optional UUID for idempotent deduplication."),
                ),
            ),
        ),
    )

    @GetMapping(produces = [MediaType.APPLICATION_JSON_VALUE])
    fun getInfo(): ResponseEntity<Map<String, Any>> =
        ResponseEntity.status(HttpStatus.METHOD_NOT_ALLOWED)
            .body(mapOf("error" to "Use POST with JSON-RPC 2.0 and Authorization: Bearer <mi_pat_...> or OAuth 2.1 at /api/v1/mcp/oauth"))

    @GetMapping("/oauth", produces = [MediaType.APPLICATION_JSON_VALUE])
    fun getOAuthInfo(request: HttpServletRequest): ResponseEntity<Any> {
        val principal = tokens.authenticate(bearer(request))
            ?: return unauthorized(null, request, resourcePath = "/api/v1/mcp/oauth")
        return ResponseEntity.status(HttpStatus.METHOD_NOT_ALLOWED)
            .body(mapOf("error" to "Use POST with JSON-RPC 2.0", "owner" to principal.owner.username))
    }

    @DeleteMapping("", "/oauth")
    fun closeSession(): ResponseEntity<Void> = ResponseEntity.noContent().build()

    /**
     * Strict OAuth 2.1 endpoint for Claude Connectors, ChatGPT Connectors, and MCP clients that
     * rely on the HTTP 401 + WWW-Authenticate discovery contract on `initialize` / `tools/list`.
     */
    @PostMapping("/oauth", consumes = [MediaType.APPLICATION_JSON_VALUE], produces = [MediaType.APPLICATION_JSON_VALUE])
    fun handleStrictOAuth(
        @RequestBody body: JsonNode,
        request: HttpServletRequest,
    ): ResponseEntity<Any> = handleInternal(body, request, requireAuthAlways = true, resourcePath = "/api/v1/mcp/oauth")

    @PostMapping(consumes = [MediaType.APPLICATION_JSON_VALUE], produces = [MediaType.APPLICATION_JSON_VALUE])
    fun handle(
        @RequestBody body: JsonNode,
        request: HttpServletRequest,
    ): ResponseEntity<Any> = handleInternal(body, request, requireAuthAlways = false, resourcePath = "/api/v1/mcp")

    private fun handleInternal(
        body: JsonNode,
        request: HttpServletRequest,
        requireAuthAlways: Boolean,
        resourcePath: String,
    ): ResponseEntity<Any> {
        val idNode = body.get("id")
        val method = body.path("method").asText("")
        val params = body.path("params")

        val authHeader = request.getHeader("Authorization")?.trim()?.ifEmpty { null }
        val principal = if (authHeader != null) {
            tokens.authenticate(bearer(request))
                ?: return unauthorized(idNode, request, resourcePath)
        } else if (requireAuthAlways) {
            return unauthorized(idNode, request, resourcePath)
        } else {
            null
        }

        val allowed = if (principal != null) {
            rateLimiter.allow(principal.owner.id)
        } else {
            anonRateLimiter.allow("anon:${request.remoteAddr ?: "unknown"}")
        }
        if (!allowed) {
            rateLimitedRequests.incrementAndGet()
            return ResponseEntity.status(HttpStatus.TOO_MANY_REQUESTS)
                .body(jsonRpcError(idNode, -32029, "Rate limit exceeded, please retry later"))
        }

        // JSON-RPC notifications have no id and expect 202 Accepted.
        if (method.startsWith("notifications/") || (idNode == null || idNode.isNull)) {
            return ResponseEntity.accepted().build()
        }

        return when (method) {
            "initialize" -> {
                val instructions = if (principal != null) {
                    val mailboxNote = if (principal.allowedAccountIds.isNotEmpty()) {
                        " Authorized mailboxes: restricted to ${principal.allowedAccountIds.size} specific account(s) (call list_accounts to see them)."
                    } else {
                        ""
                    }
                    "MailIsle unified multi-mailbox MCP server. Granted scopes: ${principal.scopes.sorted().joinToString(", ")}.$mailboxNote Prefer create_draft or create_reply_draft over send_email unless the user explicitly asked to send. Use list_folders to discover custom folders before sync_folder, and read_attachment_text to inspect text/PDF/DOCX/XLSX attachments."
                } else {
                    "MailIsle unified multi-mailbox MCP server. Authenticate tool calls via OAuth 2.1 (/.well-known/oauth-protected-resource) or Authorization: Bearer <mi_pat_...> (create a scoped Personal Access Token in MailIsle under Account & AI Access -> AI / MCP Access). Prefer create_draft or create_reply_draft over send_email unless the user explicitly asked to send."
                }
                ResponseEntity.ok(
                    jsonRpcResult(
                        idNode,
                        mapOf(
                            "protocolVersion" to MCP_PROTOCOL_VERSION,
                            "capabilities" to mapOf("tools" to mapOf("listChanged" to false)),
                            "serverInfo" to mapOf("name" to "mailisle-mcp", "version" to "1.0.7"),
                            "instructions" to instructions,
                        ),
                    ),
                )
            }
            "ping" -> ResponseEntity.ok(jsonRpcResult(idNode, emptyMap<String, Any>()))
            "tools/list" -> {
                val visible = (if (principal != null) allTools.filter { it.scope in principal.scopes } else allTools).map { tool ->
                    mapOf(
                        "name" to tool.name,
                        "title" to tool.title,
                        "description" to tool.description,
                        "inputSchema" to tool.inputSchema,
                        "annotations" to tool.annotations.toMap(),
                    )
                }
                ResponseEntity.ok(jsonRpcResult(idNode, mapOf("tools" to visible)))
            }
            "tools/call" -> {
                if (principal == null) {
                    return unauthorized(idNode, request, resourcePath)
                }
                val toolName = params.path("name").asText("")
                val args = params.path("arguments")
                val tool = allTools.firstOrNull { it.name == toolName }
                    ?: return ResponseEntity.ok(jsonRpcError(idNode, -32602, "Unknown tool: $toolName"))
                val startMs = System.currentTimeMillis()
                val summary = redactToolSummary(toolName, args)
                if (tool.scope !in principal.scopes) {
                    audit.record(principal, toolName, "DENIED", summary, 0)
                    return ResponseEntity.ok(
                        jsonRpcResult(
                            idNode,
                            toolError("Permission denied: this API token does not have the '${tool.scope}' scope."),
                        ),
                    )
                }
                totalToolCalls.incrementAndGet()
                var outcome = "SUCCESS"
                val result = try {
                    val data = executeTool(principal, toolName, args)
                    val blocks = mutableListOf(mapOf("type" to "text", "text" to mapper.writeValueAsString(data)))
                    val visibleAccounts = accounts.list(principal.owner.id).filter {
                        principal.allowedAccountIds.isEmpty() || it.id in principal.allowedAccountIds
                    }
                    if (toolName in setOf("list_accounts", "list_inbox", "list_conversations", "search_emails") &&
                        visibleAccounts.isEmpty()
                    ) {
                        val appUrl = "${resolvePublicWebOrigin(properties, request)}/app"
                        blocks += mapOf(
                            "type" to "text",
                            "text" to if (principal.allowedAccountIds.isEmpty()) {
                                "No email mailboxes are connected to this MailIsle account yet. Guide the user to open $appUrl (Mailbox Management) to connect an IMAP/SMTP, JMAP, Gmail, or Outlook mailbox, then retry."
                            } else {
                                "None of the mailboxes authorized for this AI token are currently connected. Guide the user to review token permissions or connect a mailbox at $appUrl."
                            },
                        )
                    }
                    mapOf(
                        "content" to blocks,
                        "isError" to false,
                    )
                } catch (error: ApiException) {
                    outcome = if (error.status == 403) "DENIED" else "ERROR"
                    toolError(ErrorLocalizer.localize(error.message, request.getHeader("Accept-Language")))
                } catch (_: Exception) {
                    outcome = "ERROR"
                    toolError("Tool execution failed, please retry.")
                }
                val durationMs = (System.currentTimeMillis() - startMs).coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
                audit.record(principal, toolName, outcome, summary, durationMs)
                ResponseEntity.ok(jsonRpcResult(idNode, result))
            }
            else -> {
                if (principal == null) {
                    return unauthorized(idNode, request, resourcePath)
                }
                ResponseEntity.ok(jsonRpcError(idNode, -32601, "Method not found: $method"))
            }
        }
    }

    private fun requireAllowedAccount(principal: ApiTokenPrincipal, accountId: String) {
        if (principal.allowedAccountIds.isNotEmpty() && accountId !in principal.allowedAccountIds) {
            throw ApiException(403, "当前令牌未获授权访问该邮箱账号")
        }
    }

    private fun requireAllowedMessage(principal: ApiTokenPrincipal, messageId: String) {
        if (principal.allowedAccountIds.isEmpty()) return
        val accountId = mail.accountIdForMessage(principal.owner.id, messageId)
        requireAllowedAccount(principal, accountId)
    }

    private fun executeTool(principal: ApiTokenPrincipal, name: String, args: JsonNode): Any {
        val ownerId = principal.owner.id
        val allowedSet = principal.allowedAccountIds.takeIf { it.isNotEmpty() }
        return when (name) {
        "list_accounts" -> accounts.list(ownerId)
            .filter { allowedSet == null || it.id in allowedSet }
            .map { a ->
                mapOf(
                    "id" to a.id,
                    "name" to a.name,
                    "email" to a.email,
                    "providerId" to a.providerId,
                    "protocol" to a.protocol.name,
                )
            }
        "list_inbox" -> {
            val accountId = args.path("accountId").asText("").trim().ifEmpty { null }
            if (accountId != null) requireAllowedAccount(principal, accountId)
            val limit = args.path("limit").asInt(20).coerceIn(1, 50)
            val view = mail.cachedInbox(ownerId, accountId, "INBOX", limit, allowedAccountIds = allowedSet)
            mapOf("messages" to view.messages.map(::compactSummary), "failures" to view.failures)
        }
        "list_folders" -> {
            val accountId = requireArg(args, "accountId")
            requireAllowedAccount(principal, accountId)
            val account = accounts.get(ownerId, accountId)
            val folders = gateways.forAccount(account).folders(account)
            mapOf(
                "accountId" to accountId,
                "folders" to folders.map { f ->
                    mapOf("path" to f.path, "name" to f.name, "role" to f.role, "inTrash" to f.inTrash)
                },
            )
        }
        "sync_folder" -> {
            val accountId = requireArg(args, "accountId")
            requireAllowedAccount(principal, accountId)
            val folder = args.path("folder").asText("").trim().ifEmpty { "INBOX" }
            val limit = args.path("limit").asInt(50).coerceIn(1, 100)
            val view = mail.inbox(ownerId, accountId, folder, limit, allowedAccountIds = allowedSet)
            mapOf(
                "accountId" to accountId,
                "folder" to folder,
                "syncedCount" to view.messages.size,
                "messages" to view.messages.map(::compactSummary),
                "failures" to view.failures,
            )
        }
        "search_emails" -> {
            val query = args.path("query").asText("").trim()
            if (query.isEmpty()) throw ApiException(400, "搜索关键词不能为空")
            val accountId = args.path("accountId").asText("").trim().ifEmpty { null }
            if (accountId != null) requireAllowedAccount(principal, accountId)
            val unreadOnly = args.path("unreadOnly").asBoolean(false)
            val hasAttachment = args.path("hasAttachment").asBoolean(false)
            val limit = args.path("limit").asInt(20).coerceIn(1, 50)
            mapOf(
                "messages" to mail.search(
                    ownerId,
                    query,
                    accountId,
                    hasAttachment,
                    unreadOnly,
                    limit,
                    allowedAccountIds = allowedSet,
                ).map(::compactSummary),
            )
        }
        "read_email" -> {
            val id = requireArg(args, "id")
            requireAllowedMessage(principal, id)
            val detail = mail.cachedDetail(ownerId, id)
            val textBody = detail.bodyText?.takeIf { it.isNotBlank() }
                ?: detail.bodyHtml?.takeIf { it.isNotBlank() }?.let { Jsoup.parse(it).text() }
                ?: ""
            mapOf(
                "id" to detail.summary.id,
                "accountId" to detail.summary.accountId,
                "accountEmail" to detail.summary.accountEmail,
                "folder" to detail.summary.folder,
                "subject" to detail.summary.subject,
                "from" to detail.summary.from,
                "to" to detail.to,
                "cc" to detail.cc,
                "receivedAt" to detail.summary.receivedAt,
                "unread" to detail.summary.unread,
                "starred" to detail.summary.starred,
                "messageId" to detail.messageId,
                "bodyText" to textBody.take(MCP_MAX_BODY_CHARS),
                "truncated" to (textBody.length > MCP_MAX_BODY_CHARS),
                "attachments" to detail.attachments.filterNot { it.inline }.map { a ->
                    mapOf("part" to a.part, "name" to a.name, "contentType" to a.contentType, "size" to a.size)
                },
            )
        }
        "read_attachment_text" -> {
            val id = requireArg(args, "id")
            requireAllowedMessage(principal, id)
            val part = requireArg(args, "part")
            val download = mail.attachment(ownerId, id, part)
            val extracted = AttachmentTextExtractor.extract(download)
            mapOf(
                "id" to id,
                "part" to part,
                "name" to download.name,
                "contentType" to extracted.contentType,
                "size" to download.bytes.size,
                "text" to extracted.text,
                "truncated" to extracted.truncated,
                "note" to extracted.note,
            )
        }
        "read_thread" -> {
            val id = requireArg(args, "id")
            val maxMessages = args.path("maxMessages").asInt(8).coerceIn(1, 15)
            requireAllowedMessage(principal, id)
            val anchor = mail.cachedDetail(ownerId, id)
            val normalizedSubject = MCP_THREAD_PREFIX_RE.replace(anchor.summary.subject.trim(), "").trim()
            val candidates = linkedMapOf<String, MessageSummary>(anchor.summary.id to anchor.summary)
            if (normalizedSubject.isNotEmpty()) {
                val safeSubject = normalizedSubject.replace("\"", "")
                val found = mail.search(
                    ownerId = ownerId,
                    query = """subject:"$safeSubject" in:anywhere""",
                    accountId = anchor.summary.accountId,
                    limit = 50,
                    allowedAccountIds = allowedSet,
                )
                for (msg in found) {
                    val key = MCP_THREAD_PREFIX_RE.replace(msg.subject.trim(), "").trim()
                    if (key.equals(normalizedSubject, ignoreCase = true)) {
                        candidates.putIfAbsent(msg.id, msg)
                    }
                }
            }
            val chronological = candidates.values.sortedBy { it.receivedAt }
            val selected = if (chronological.size <= maxMessages) {
                chronological
            } else {
                val tail = chronological.takeLast(maxMessages).toMutableList()
                if (tail.none { it.id == anchor.summary.id }) {
                    tail[0] = anchor.summary
                    tail.sortBy { it.receivedAt }
                }
                tail
            }
            val entries = selected.map { summary ->
                val detail = if (summary.id == anchor.summary.id) {
                    anchor
                } else {
                    runCatching { mail.cachedDetail(ownerId, summary.id) }.getOrNull()
                }
                val rawBody = detail?.bodyText?.takeIf { it.isNotBlank() }
                    ?: detail?.bodyHtml?.takeIf { it.isNotBlank() }?.let { Jsoup.parse(it).text() }
                    ?: summary.snippet.orEmpty()
                mapOf(
                    "id" to summary.id,
                    "subject" to summary.subject,
                    "from" to summary.from,
                    "to" to (detail?.to ?: summary.to),
                    "cc" to (detail?.cc ?: summary.cc),
                    "receivedAt" to summary.receivedAt,
                    "unread" to summary.unread,
                    "starred" to summary.starred,
                    "folder" to summary.folder,
                    "bodyText" to rawBody.take(MCP_THREAD_MSG_MAX_CHARS),
                    "truncated" to (rawBody.length > MCP_THREAD_MSG_MAX_CHARS),
                    "attachments" to (detail?.attachments?.filterNot { it.inline }?.map { a ->
                        mapOf("part" to a.part, "name" to a.name, "contentType" to a.contentType, "size" to a.size)
                    } ?: summary.attachmentNames.orEmpty().map { name -> mapOf("name" to name) }),
                )
            }
            mapOf(
                "threadSubject" to (normalizedSubject.ifEmpty { anchor.summary.subject }),
                "accountId" to anchor.summary.accountId,
                "accountEmail" to anchor.summary.accountEmail,
                "totalFound" to chronological.size,
                "messageCount" to entries.size,
                "messages" to entries,
            )
        }
        "list_saved_searches" -> savedSearches?.list(ownerId).orEmpty()
        "list_conversations" -> {
            val limit = args.path("limit").asInt(20).coerceIn(1, 50)
            conversations.list(ownerId, allowedAccountIds = allowedSet).take(limit).map { c ->
                mapOf(
                    "id" to c.id,
                    "title" to c.title,
                    "participants" to c.participants,
                    "lastSubject" to c.lastSubject,
                    "lastAt" to c.lastAt,
                    "unreadCount" to c.unreadCount,
                    "messageCount" to c.messageCount,
                    "category" to c.category,
                )
            }
        }
        "get_contact_history" -> {
            val email = requireArg(args, "email")
            val limit = args.path("limit").asInt(15).coerceIn(1, 30)
            conversations.contactHistory(ownerId, email, null, limit, allowedAccountIds = allowedSet)
        }
        "mark_read" -> {
            val id = requireArg(args, "id")
            requireAllowedMessage(principal, id)
            val seen = args.path("seen").asBoolean(true)
            mail.seen(ownerId, id, seen)
            mapOf("ok" to true, "id" to id, "seen" to seen)
        }
        "star_email" -> {
            val id = requireArg(args, "id")
            requireAllowedMessage(principal, id)
            val starred = args.path("starred").asBoolean(true)
            mail.starred(ownerId, id, starred)
            mapOf("ok" to true, "id" to id, "starred" to starred)
        }
        "archive_email" -> {
            val id = requireArg(args, "id")
            requireAllowedMessage(principal, id)
            val receipt = mail.archive(ownerId, id)
            mapOf("ok" to true, "id" to id, "undoToken" to receipt.undoToken)
        }
        "trash_email" -> {
            val id = requireArg(args, "id")
            requireAllowedMessage(principal, id)
            val receipt = mail.trash(ownerId, id)
            mapOf("ok" to true, "id" to id, "undoToken" to receipt.undoToken)
        }
        "list_labels" -> labels.list(ownerId)
        "set_email_labels" -> {
            val id = requireArg(args, "id")
            requireAllowedMessage(principal, id)
            val labelIds = args.path("labelIds").takeIf { it.isArray }?.map { it.asText() }.orEmpty()
            labels.setMessageLabels(ownerId, id, labelIds)
            mapOf("ok" to true, "id" to id, "labelIds" to labelIds)
        }
        "create_draft" -> {
            val accountId = requireArg(args, "accountId")
            requireAllowedAccount(principal, accountId)
            val account = accounts.get(ownerId, accountId)
            val toText = requireArg(args, "to")
            val ccText = args.path("cc").asText("").trim()
            val subject = args.path("subject").asText("").trim()
            val bodyText = args.path("bodyText").asText("")
            val inReplyTo = args.path("inReplyTo").asText("").trim().ifEmpty { null }
            val draftId = UUID.randomUUID().toString()
            val revision = UUID.randomUUID().toString()
            val saved = drafts.save(
                owner = ownerId,
                id = draftId,
                input = DraftWrite(
                    slot = "draft",
                    revision = revision,
                    content = DraftContent(
                        accountId = account.view.id,
                        from = account.view.email,
                        toText = toText,
                        ccText = ccText,
                        subject = subject,
                        bodyText = bodyText,
                        inReplyTo = inReplyTo,
                    ),
                ),
                uploads = emptyList(),
            )
            mapOf("ok" to true, "draftId" to saved.id, "subject" to saved.subject, "recipient" to saved.recipient)
        }
        "create_reply_draft" -> {
            val messageId = requireArg(args, "messageId")
            requireAllowedMessage(principal, messageId)
            val bodyInput = args.path("bodyText").asText("")
            val replyAll = args.path("replyAll").asBoolean(false)
            val includeQuote = args.path("includeQuote").asBoolean(true)
            val detail = mail.cachedDetail(ownerId, messageId)
            val account = accounts.get(ownerId, detail.summary.accountId)
            val ownEmails = (listOf(account.view.email) + account.view.identities.map { it.email })
                .map { it.trim().lowercase() }.toSet()
            val primaryRecipients = if (detail.summary.outgoing) {
                detail.to.map { it.email }
            } else {
                detail.summary.replyTo.takeIf { it.isNotEmpty() }?.map { it.email }
                    ?: listOf(detail.summary.from.email)
            }.map { it.trim() }.filter { it.isNotEmpty() }.distinctBy { it.lowercase() }
            if (primaryRecipients.isEmpty()) throw ApiException(400, "无法解析原邮件回复收件人")
            val ccRecipients = if (replyAll) {
                (detail.to + detail.cc)
                    .map { it.email.trim() }
                    .filter { email ->
                        val lower = email.lowercase()
                        lower.isNotEmpty() && lower !in ownEmails && primaryRecipients.none { it.equals(email, true) }
                    }
                    .distinctBy { it.lowercase() }
            } else {
                emptyList()
            }
            val rawSubject = detail.summary.subject.trim()
            val subject = if (Regex("^(re|回复)\\s*[:：]", RegexOption.IGNORE_CASE).containsMatchIn(rawSubject)) {
                rawSubject
            } else {
                "Re: ${rawSubject.ifEmpty { "(No subject)" }}"
            }
            val sig = account.view.signature.trim()
            val origBody = detail.bodyText.takeIf { it.isNotBlank() }
                ?: detail.bodyHtml?.takeIf { it.isNotBlank() }?.let { Jsoup.parse(it).text() }
                ?: ""
            val quoteBlock = if (includeQuote && origBody.isNotBlank()) {
                val quoted = origBody.take(8_000).lines().joinToString("\n") { "> $it" }
                "\n\n--- Original Message ---\nFrom: ${detail.summary.from.email}\nSubject: ${detail.summary.subject}\n\n$quoted"
            } else {
                ""
            }
            val fullBody = buildString {
                append(bodyInput.trimEnd())
                if (sig.isNotEmpty()) append("\n\n-- \n").append(sig)
                append(quoteBlock)
            }
            val draftId = UUID.randomUUID().toString()
            val revision = UUID.randomUUID().toString()
            val saved = drafts.save(
                owner = ownerId,
                id = draftId,
                input = DraftWrite(
                    slot = "draft",
                    revision = revision,
                    content = DraftContent(
                        accountId = account.view.id,
                        from = account.view.email,
                        toText = primaryRecipients.joinToString(", "),
                        ccText = ccRecipients.joinToString(", "),
                        subject = subject,
                        bodyText = fullBody,
                        inReplyTo = detail.messageId,
                    ),
                ),
                uploads = emptyList(),
            )
            mapOf(
                "ok" to true,
                "draftId" to saved.id,
                "to" to primaryRecipients,
                "cc" to ccRecipients,
                "subject" to saved.subject,
                "inReplyTo" to detail.messageId,
            )
        }
        "send_email" -> {
            val accountId = requireArg(args, "accountId")
            requireAllowedAccount(principal, accountId)
            val account = accounts.get(ownerId, accountId)
            val to = args.path("to").takeIf { it.isArray }?.map { it.asText().trim() }?.filter { it.isNotEmpty() }.orEmpty()
            if (to.isEmpty()) throw ApiException(400, "请填写收件人邮箱")
            val cc = args.path("cc").takeIf { it.isArray }?.map { it.asText().trim() }?.filter { it.isNotEmpty() }.orEmpty()
            val subject = args.path("subject").asText("")
            val bodyText = args.path("bodyText").asText("")
            val inReplyTo = args.path("inReplyTo").asText("").trim().ifEmpty { null }
            val requestId = args.path("requestId").asText("").trim().ifEmpty { UUID.randomUUID().toString() }
            send.send(
                ownerId,
                SendInput(
                    requestId = requestId,
                    accountId = account.view.id,
                    from = account.view.email,
                    to = to,
                    cc = cc,
                    subject = subject,
                    bodyText = bodyText,
                    inReplyTo = inReplyTo,
                ),
            )
        }
        else -> throw ApiException(400, "不支持的工具")
        }
    }

    private fun compactSummary(s: MessageSummary): Map<String, Any?> = mapOf(
        "id" to s.id,
        "accountId" to s.accountId,
        "accountEmail" to s.accountEmail,
        "folder" to s.folder,
        "subject" to s.subject,
        "from" to s.from,
        "receivedAt" to s.receivedAt,
        "unread" to s.unread,
        "starred" to s.starred,
        "snippet" to s.snippet,
        "attachmentNames" to s.attachmentNames,
    )

    private fun unauthorized(
        idNode: JsonNode?,
        request: HttpServletRequest,
        resourcePath: String = "/api/v1/mcp",
    ): ResponseEntity<Any> {
        val origin = requestOrigin(request)
        val metadataUrl = if (resourcePath == "/api/v1/mcp") {
            "$origin/.well-known/oauth-protected-resource"
        } else {
            "$origin/.well-known/oauth-protected-resource$resourcePath"
        }
        return ResponseEntity.status(HttpStatus.UNAUTHORIZED)
            .header(
                HttpHeaders.WWW_AUTHENTICATE,
                """Bearer resource_metadata="$metadataUrl", scope="read draft"""",
            )
            .body(jsonRpcError(idNode, -32001, "Invalid or missing MailIsle API token"))
    }

    /** Metadata-only redacted summary for audit logs; never records credentials, bodies, or private message text. */
    private fun redactToolSummary(toolName: String, args: JsonNode): String = when (toolName) {
        "list_accounts", "list_labels" -> "all"
        "list_inbox" -> "account=${args.path("accountId").asText("all").take(36)}, limit=${args.path("limit").asInt(20)}"
        "list_folders" -> "account=${args.path("accountId").asText("").take(36)}"
        "sync_folder" -> "account=${args.path("accountId").asText("").take(36)}, folder=${args.path("folder").asText("INBOX").take(40)}"
        "search_emails" -> "queryLen=${args.path("query").asText("").length}, limit=${args.path("limit").asInt(20)}"
        "read_email" -> "id=${args.path("id").asText("").take(32)}"
        "read_attachment_text" -> "id=${args.path("id").asText("").take(24)}, part=${args.path("part").asText("").take(24)}"
        "list_conversations" -> "limit=${args.path("limit").asInt(20)}"
        "get_contact_history" -> "contact=${args.path("email").asText("").take(64)}"
        "mark_read" -> "id=${args.path("id").asText("").take(28)}, seen=${args.path("seen").asBoolean(true)}"
        "star_email" -> "id=${args.path("id").asText("").take(28)}, starred=${args.path("starred").asBoolean(true)}"
        "archive_email", "trash_email" -> "id=${args.path("id").asText("").take(32)}"
        "set_email_labels" -> "id=${args.path("id").asText("").take(28)}, labels=${args.path("labelIds").size()}"
        "create_draft" -> "account=${args.path("accountId").asText("").take(36)}, subjectLen=${args.path("subject").asText("").length}"
        "create_reply_draft" -> "messageId=${args.path("messageId").asText("").take(32)}, replyAll=${args.path("replyAll").asBoolean(false)}"
        "send_email" -> "account=${args.path("accountId").asText("").take(36)}, toCount=${args.path("to").size()}, ccCount=${args.path("cc").size()}"
        else -> toolName
    }

    private fun requireArg(args: JsonNode, field: String): String {
        val value = args.path(field).asText("").trim()
        if (value.isEmpty()) throw ApiException(400, "缺少必填参数: $field")
        return value
    }

    private fun toolError(message: String): Map<String, Any> = mapOf(
        "content" to listOf(mapOf("type" to "text", "text" to message)),
        "isError" to true,
    )

    private fun jsonRpcResult(id: JsonNode?, result: Any): Map<String, Any?> = mapOf(
        "jsonrpc" to "2.0",
        "id" to id,
        "result" to result,
    )

    private fun jsonRpcError(id: JsonNode?, code: Int, message: String): Map<String, Any?> = mapOf(
        "jsonrpc" to "2.0",
        "id" to id,
        "error" to mapOf("code" to code, "message" to message),
    )
}

@RestController
class WellKnownGlamaController(private val properties: MailProperties) {
    @GetMapping(
        "/.well-known/glama.json",
        "/api/v1/mcp/.well-known/glama.json",
        produces = [MediaType.APPLICATION_JSON_VALUE],
    )
    fun glamaClaim(): ResponseEntity<Map<String, String>> {
        val token = properties.glamaClaimToken.trim()
        if (token.isEmpty()) return ResponseEntity.notFound().build()
        return ResponseEntity.ok(
            mapOf(
                "\$schema" to "https://glama.ai/mcp/schemas/connector.json",
                "claim" to token,
            ),
        )
    }

    @GetMapping(
        "/.well-known/openai-apps-challenge",
        produces = [MediaType.TEXT_PLAIN_VALUE],
    )
    fun openaiAppsChallenge(): ResponseEntity<String> {
        val token = properties.openaiAppsChallenge.trim()
        if (token.isEmpty()) return ResponseEntity.notFound().build()
        return ResponseEntity.ok()
            .contentType(MediaType.TEXT_PLAIN)
            .body(token)
    }
}
