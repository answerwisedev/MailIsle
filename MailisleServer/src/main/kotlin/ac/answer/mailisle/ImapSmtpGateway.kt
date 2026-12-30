package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.activation.DataHandler
import jakarta.mail.*
import jakarta.mail.internet.InternetAddress
import jakarta.mail.internet.AddressException
import jakarta.mail.internet.MimeMessage
import jakarta.mail.internet.MimeBodyPart
import jakarta.mail.internet.MimeMultipart
import jakarta.mail.internet.MimePart
import jakarta.mail.internet.MimeUtility
import jakarta.mail.search.*
import jakarta.mail.util.ByteArrayDataSource
import org.eclipse.angus.mail.iap.Argument
import org.eclipse.angus.mail.iap.BadCommandException
import org.eclipse.angus.mail.iap.CommandFailedException
import org.eclipse.angus.mail.imap.IMAPBodyPart
import org.eclipse.angus.mail.imap.MessageVanishedEvent
import org.eclipse.angus.mail.imap.ResyncData
import org.eclipse.angus.mail.imap.IMAPFolder
import org.eclipse.angus.mail.imap.IMAPStore
import org.eclipse.angus.mail.imap.protocol.FLAGS
import org.eclipse.angus.mail.imap.protocol.FetchResponse
import org.eclipse.angus.mail.imap.protocol.IMAPResponse
import org.eclipse.angus.mail.imap.protocol.Status
import org.eclipse.angus.mail.imap.protocol.UID
import org.eclipse.angus.mail.imap.protocol.UIDSet
import org.jsoup.Jsoup
import jakarta.annotation.PreDestroy
import org.springframework.stereotype.Component
import org.slf4j.LoggerFactory
import java.util.Base64
import java.util.Date
import java.util.PriorityQueue
import java.util.Properties
import java.util.concurrent.ConcurrentHashMap

private val summaryHeaders = listOf("Subject","From","Sender","To","Cc","Date","Message-ID","In-Reply-To","Reply-To","Bcc","X-MailIsle-Request-ID")
private const val HISTORY_SEARCH_RANGE_LIMIT = 512
// A renamed or newly created Sent folder is picked up within this time.
private const val FOLDER_LIST_TTL_MS = 10 * 60_000L
// IDLE waits for server pushes; a keepalive every 9 minutes stays inside common 10–30 minute limits.
private const val IDLE_READ_TIMEOUT_MS = 12 * 60_000
private const val IDLE_KEEPALIVE_MINUTES = 9L

/** Parse literal RFC headers instead of server-generated ENVELOPE address structures. */
private val attachmentPartPath = Regex("\\d+(\\.\\d+)*")
private val unsafeFilenameChars = Regex("[\\r\\n/\\\\]")

internal fun mailHeaderMessage(source: Message): MimeMessage = MimeMessage(Session.getInstance(Properties())).apply {
    summaryHeaders.forEach { name -> source.getHeader(name)?.forEach { addHeader(name,it) } }
}

@Component
class MessageIds(private val mapper: ObjectMapper) {
    fun encode(locator: MessageLocator): String = Base64.getUrlEncoder().withoutPadding().encodeToString(mapper.writeValueAsBytes(locator))
    fun decode(value: String): MessageLocator = try {
        if (value.startsWith("pending:")) throw ApiException(409,"请刷新目标文件夹，等待原邮箱确认邮件位置")
        if (value.length > 2048) throw IllegalArgumentException()
        mapper.readValue(Base64.getUrlDecoder().decode(value), MessageLocator::class.java).also {
            require(it.uid > 0 && it.uidValidity > 0 && it.folder.length in 1..512)
            require(it.remoteId == null || (it.remoteId.length in 1..512 && it.remoteId.none(Char::isISOControl)))
        }
    } catch (e: ApiException) { throw e }
    catch (_: Exception) { throw ApiException(400, "邮件标识无效，请刷新列表") }
}

@Component
class ImapSmtpGateway(private val vault: SecretVault, private val policy: EndpointPolicy,
    private val properties: MailProperties, private val ids: MessageIds, private val oauth: OAuthTokenStore? = null,
    private val cache: MailCache? = null, private val gmailRoute: GmailMailRoute = GmailMailRoute(properties)) : MailGateway {
    override val protocol = MailProtocol.IMAP_SMTP
    private val log = LoggerFactory.getLogger(javaClass)
    private val directGmailSockets = ConcurrentHashMap<Endpoint,MailSocketFactory>()
    private val historyFileNames = LinkedHashMap<Triple<String,Long,String>,List<String>>(16,0.75f,true)

    private fun historyFileKey(account: StoredAccount, locator: String) =
        Triple(account.ownerId,account.view.updatedAt,locator)

    private fun session(endpoint: Endpoint, auth: MailAuthType, kind: String,
        readTimeoutMs: Int = properties.connectionTimeoutMs): Session {
        val settings = Properties().apply {
            setProperty("mail.$kind.connectiontimeout", properties.connectionTimeoutMs.toString())
            setProperty("mail.$kind.timeout", readTimeoutMs.toString())
            setProperty("mail.$kind.writetimeout", properties.connectionTimeoutMs.toString())
            setProperty("mail.$kind.ssl.checkserveridentity", "true")
            setProperty("mail.$kind.ssl.enable", (endpoint.security == TransportSecurity.TLS).toString())
            setProperty("mail.$kind.starttls.enable", (endpoint.security == TransportSecurity.STARTTLS).toString())
            setProperty("mail.$kind.starttls.required", (endpoint.security == TransportSecurity.STARTTLS).toString())
            setProperty("mail.$kind.auth", "true")
            if (!gmailRoute.configure(this,endpoint,kind) && endpoint.host in setOf("imap.gmail.com","smtp.gmail.com")) {
                val factory = if (isGmailMailEndpoint(endpoint)) {
                    directGmailSockets.computeIfAbsent(endpoint) { MailSocketFactory(it,properties) }
                } else MailSocketFactory(endpoint,properties)
                put("mail.$kind.socketFactory",factory)
                setProperty("mail.$kind.socketFactory.fallback","false")
            }
            if (auth == MailAuthType.OAUTH2) {
                setProperty("mail.$kind.auth.mechanisms", "XOAUTH2")
                setProperty("mail.$kind.auth.xoauth2.disable", "false")
            }
            setProperty("mail.imap.peek", "true")
            setProperty("mail.imap.partialfetch", "true")
            // Use fewer sequential fetches for large message parts.
            setProperty("mail.imap.fetchsize", (256 * 1024).toString())
            // Some providers report zero octets for non-empty quoted-printable text parts.
            // Keep bounded partial fetching, but determine EOF from the actual literal response.
            setProperty("mail.imap.ignorebodystructuresize", "true")
        }
        return Session.getInstance(settings)
    }
    private class RetryImapRead : RuntimeException()

    private fun <T> withStore(account: StoredAccount, fresh: Boolean = false, background: Boolean = false,
        retryRead: Boolean = false, block: (Store) -> T): T = gmailRoute.operation(account,background) {
        try {
            withStoreConnection(account,fresh,retryRead,block)
        } catch (_: RetryImapRead) {
            // The failed store is closed before retrying this read-only operation.
            withStoreConnection(account,true,false,block)
        }
    }

    /**
     * Sends RFC 2971 IMAP ID metadata when advertised. Required by NetEase 163/126/yeah.net
     * on BOTH regular pooled stores and dedicated IDLE connections (otherwise SELECT returns Unsafe Login).
     */
    private fun sendClientId(store: Store) {
        if (store is IMAPStore && store.hasCapability("ID")) {
            runCatching {
                store.id(
                    mapOf(
                        "name" to "MailIsle",
                        "version" to "1.0.6",
                        "vendor" to "MailIsle",
                        "support-email" to "support@mailisle.com",
                    ),
                )
            }
        }
    }

    private fun connectStore(account: StoredAccount): Store {
        val view = account.view
        for (attempt in 0..1) {
            val store = session(view.imap,view.authType,"imap").getStore("imap")
            try {
                store.connect(view.imap.host,view.imap.port,view.username,credential(account))
                sendClientId(store)
                return store
            } catch (error: Exception) {
                runCatching { store.close() }
                val disconnected = generateSequence<Throwable>(error) { it.cause }.take(8)
                    .any { it is org.eclipse.angus.mail.iap.ConnectionException }
                if (attempt != 0 || !disconnected || error is AuthenticationFailedException || Thread.currentThread().isInterrupted)
                    throw error
                log.info("IMAP connection closed during login; reconnecting once before the mailbox operation")
            }
        }
        error("IMAP login attempts exhausted")
    }
    private fun <T> withStoreConnection(account: StoredAccount, fresh: Boolean, retryRead: Boolean, block: (Store) -> T): T {
        val v = account.view
        policy.check(v.imap)
        // A connection check must authenticate again; it may still leave its new connection for reuse.
        val reusable = !account.credentialOverride
        val proxied = gmailRoute.proxies(account)
        val pool = if (proxied) proxyStores else stores
        val fingerprint = connectionFingerprint(account)
        // Even a fresh check must evict a previous proxy account before it opens sockets.
        var store: Store? = if (reusable || proxied) pool.checkout(v.id,fingerprint) else null
        if (fresh || !reusable) { store?.let { runCatching { it.close() } }; store = null }
        var keep = false
        try {
            if (store == null) {
                store = connectStore(account)
            }
            val result = block(store!!)
            keep = reusable
            return result
        } catch (e: ApiException) { throw e }
        catch (_: MessageRemovedException) { throw RemoteMessageMissing() }
        catch (_: FolderNotFoundException) { throw RemoteMessageMissing() }
        catch (_: AuthenticationFailedException) {
            if (v.providerId == "gmail" && v.authType == MailAuthType.OAUTH2) {
                throw ApiException(422, "Gmail 拒绝了收信登录。请重新授权，并在 Google 页面选择与信屿填写地址一致的账号。")
            }
            if (v.providerId == "outlook" && v.authType == MailAuthType.OAUTH2) {
                throw ApiException(422, "Outlook / Microsoft 拒绝了收信登录。请重新授权，并确认该微软账号已启用 IMAP/SMTP 访问权限。")
            }
            val lowerHost = v.imap.host.lowercase()
            if (v.providerId == "163" || lowerHost.endsWith(".163.com") || lowerHost.endsWith(".126.com") || lowerHost.endsWith(".yeah.net")) {
                throw ApiException(422, "网易邮箱登录失败。请在网页端邮箱设置中开启 IMAP/SMTP 服务，并使用客户端授权码（非登录密码）。")
            }
            throw ApiException(422, "邮箱授权失败，请检查授权码或更新访问令牌")
        }
        catch (error: Exception) {
            if (retryRead && store != null && !Thread.currentThread().isInterrupted &&
                generateSequence<Throwable>(error) { it.cause }.take(8).any {
                    it is FolderClosedException || it is StoreClosedException || it is java.io.EOFException ||
                        it is java.net.SocketTimeoutException || it is java.net.SocketException ||
                        it is org.eclipse.angus.mail.iap.ConnectionException
                }) {
                log.info("IMAP connection ended during a read; retrying once")
                throw RetryImapRead()
            }
            // Exception messages and protocol debug dumps may contain mailbox data or credentials.
            // Keep only exception types and source locations for diagnosing provider compatibility.
            log.warn("IMAP operation failed: {} / {}; locations: {}",error.javaClass.simpleName,
                error.cause?.javaClass?.simpleName.orEmpty(),error.stackTrace.take(6).joinToString(" <- "))
            val causes=generateSequence<Throwable>(error) { it.cause }.take(8).toList()
            log.warn("IMAP cause types: {}; deepest locations: {}",causes.joinToString(" / ") { it.javaClass.simpleName },
                causes.last().stackTrace.take(4).joinToString(" <- "))
            throw ApiException(502, "无法完成邮箱操作，请检查服务器、TLS、网络及服务商设置")
        }
        finally {
            // Only a connection whose operation finished normally is reused; failures close it.
            val current = store
            if (current != null && !(keep && pool.checkin(v.id,fingerprint,current))) runCatching { current.close() }
        }
    }
    /**
     * Holds an IDLE connection on INBOX until [active] turns false or the connection fails, calling [changed]
     * for new, removed or re-flagged mail. Returns false when the server does not support IDLE.
     * The caller reconnects after an exception. A keepalive interrupts IDLE before servers drop it.
     */
    internal fun idleInbox(account: StoredAccount, ready: () -> Unit, changed: () -> Unit, active: () -> Boolean,
        register: (close: () -> Unit) -> Unit, reconcile: () -> Unit = changed): Boolean {
        val v = account.view
        policy.check(v.imap)
        val store = session(v.imap,v.authType,"imap",readTimeoutMs=IDLE_READ_TIMEOUT_MS).getStore("imap") as IMAPStore
        register { runCatching { store.close() } }
        val keepAlive = idleKeepAlive
        var task: java.util.concurrent.ScheduledFuture<*>? = null
        try {
            store.connect(v.imap.host,v.imap.port,v.username,credential(account))
            sendClientId(store)
            if (!store.hasCapability("IDLE")) return false
            val inbox = store.getFolder("INBOX") as IMAPFolder
            inbox.open(Folder.READ_ONLY)
            inbox.addMessageCountListener(object : jakarta.mail.event.MessageCountAdapter() {
                override fun messagesAdded(e: jakarta.mail.event.MessageCountEvent) = changed()
                override fun messagesRemoved(e: jakarta.mail.event.MessageCountEvent) = reconcile()
            })
            inbox.addMessageChangedListener { reconcile() }
            // Reading the count from another thread ends IDLE with a NOOP, then the loop idles again.
            task = keepAlive.scheduleWithFixedDelay({ runCatching { inbox.messageCount } },
                IDLE_KEEPALIVE_MINUTES,IDLE_KEEPALIVE_MINUTES,java.util.concurrent.TimeUnit.MINUTES)
            ready()
            while (active() && inbox.isOpen) inbox.idle(false)
            return true
        } finally {
            task?.cancel(false)
            runCatching { store.close() }
        }
    }
    private val idleKeepAlive = java.util.concurrent.Executors.newSingleThreadScheduledExecutor { task ->
        Thread(task,"imap-idle-keepalive").apply { isDaemon = true }
    }

    // Any change to where or how the account connects must not reuse a connection made with the old settings.
    private fun connectionFingerprint(account: StoredAccount): String = with(account.view) {
        sha256(listOf(account.ownerId,id,updatedAt,account.encryptedSecret,imap.host,imap.port,imap.security,username,authType)
            .joinToString("|"))
    }
    private val stores = ImapStorePool()
    private val proxyStores = ImapStorePool(singleSharedSlot=true)

    @PreDestroy
    fun closeIdleConnections() {
        stores.close()
        proxyStores.close()
        idleKeepAlive.shutdownNow()
    }
    private fun <T> withFolder(account: StoredAccount, name: String, writable: Boolean = false,
        readFlags: Boolean = false, retryRead: Boolean = false,
        block: (Folder, FolderFlags?) -> T): T = withStore(account,retryRead=retryRead) { store ->
        if (name.length !in 1..512) throw ApiException(400, "文件夹名称无效")
        val folder = store.getFolder(name)
        fun selectable() = folder.exists() && folder.type and Folder.HOLDS_MESSAGES != 0
        val nonInbox = name != "INBOX"
        val inspectBeforeOpen = nonInbox && (readFlags || writable)
        if (inspectBeforeOpen && !selectable()) throw RemoteMessageMissing()
        // Opening a folder clears the attributes loaded by LIST.
        val flags = if (readFlags && nonInbox) folderFlags(folder) else null
        try {
            try {
                folder.open(if (writable) Folder.READ_WRITE else Folder.READ_ONLY)
            } catch (error: MessagingException) {
                // An attachment needs no folder attributes. Check folder type only if EXAMINE fails.
                if (nonInbox && !inspectBeforeOpen && error !is FolderNotFoundException &&
                    runCatching { !selectable() }.getOrDefault(false)) throw RemoteMessageMissing()
                throw error
            }
            block(folder,flags)
        } finally { if (folder.isOpen) runCatching { folder.close(false) } }
    }
    override fun check(account: StoredAccount) = gmailRoute.operation(account) {
        withStore(account,fresh=true) { }
        val v = account.view
        policy.check(v.smtp)
        val transport = session(v.smtp, v.authType, "smtp").getTransport("smtp")
        try { transport.connect(v.smtp.host, v.smtp.port, v.username, credential(account)) }
        catch (e: ApiException) { throw e }
        catch (_: AuthenticationFailedException) { throw ApiException(422, "SMTP 授权失败，请检查发信服务是否开启及授权方式") }
        catch (_: Exception) { throw ApiException(502, "无法连接发信服务器，请检查 SMTP 地址、端口和 TLS 设置") }
        finally { runCatching { transport.close() } }
    }
    override fun folders(account: StoredAccount): List<FolderView> = withStore(account) { store ->
        val folders = selectableFolders(store)
        val trash = trashDestination(folders)
        val archive = archiveDestination(folders)
        val spam = spamDestination(folders)
        folders.map { f ->
            val isTrash = f.fullName == trash?.fullName
            val role = when {
                f.fullName.equals("INBOX", true) -> "inbox"
                isTrash -> "trash"
                f.fullName == archive?.fullName -> "archive"
                f.fullName == spam?.fullName -> "junk"
                sentFolder(f) -> "sent"
                draftsFolder(f) -> "drafts"
                else -> null
            }
            FolderView(f.fullName, f.name, isTrash, role)
        }
    }
    override fun createFolder(account: StoredAccount, name: String): FolderView = withStore(account) { store ->
        val clean = name.trim()
        if (clean.isEmpty() || clean.length > 128 || clean.contains('\r') || clean.contains('\n')) {
            throw ApiException(400, "文件夹名称无效")
        }
        val target = store.defaultFolder.getFolder(clean)
        if (target.exists()) throw ApiException(409, "同名文件夹已存在")
        if (!target.create(Folder.HOLDS_MESSAGES)) {
            throw ApiException(422, "邮件服务器未能创建文件夹，请检查名称和权限")
        }
        clearRoles(account)
        FolderView(target.fullName, target.name, false, null)
    }
    override fun deleteFolder(account: StoredAccount, path: String) = withStore(account) { store ->
        val clean = path.trim()
        if (clean.isEmpty() || clean.equals("INBOX", true)) {
            throw ApiException(400, "系统收件箱不允许删除")
        }
        val all = selectableFolders(store)
        val folder = all.firstOrNull { it.fullName == clean } ?: throw ApiException(404, "文件夹不存在")
        val trash = trashDestination(all)
        val archive = archiveDestination(all)
        val spam = spamDestination(all)
        if (folder.fullName == trash?.fullName || folder.fullName == archive?.fullName ||
            folder.fullName == spam?.fullName || sentFolder(folder) || draftsFolder(folder)) {
            throw ApiException(409, "系统文件夹不允许删除")
        }
        clearRoles(account)
        if (!folder.delete(false)) {
            throw ApiException(422, "无法删除该文件夹（可能包含子文件夹或服务器禁止删除）")
        }
    }
    override fun messages(account: StoredAccount, folder: String, limit: Int): List<MessageSummary> = withFolder(account,folder,readFlags=true,retryRead=true) { f,flags ->
        readSummaries(account,f,limit,flags=flags)
    }
    override fun folderPage(account: StoredAccount, folder: String, limit: Int): MailboxSnapshot =
        withFolder(account,folder,readFlags=true,retryRead=true) { source,flags ->
            val imap = source as IMAPFolder
            val count = imap.messageCount
            val recent = readSummaries(account,source,limit,flags=flags)
            val next = imap.uidNext
            val validity = imap.uidValidity
            val remote = recent.mapTo(hashSetOf()) { ids.decode(it.id).uid }
            // A live folder read can prove disappearance only inside a complete UID window.
            val missing = if (count == imap.messageCount && count >= 0 && validity > 0 && next > 0 &&
                remote.size == minOf(count,limit) && remote.all { it in 1 until next }) {
                val first = if (count <= limit) 1L else remote.min()
                cache?.locations?.missingInWindow(account,source.fullName,validity,first,next,remote).orEmpty()
            } else emptySet()
            MailboxSnapshot(recent,missingLocators=missing,positionsOnly=true)
        }
    private fun credential(account: StoredAccount) = oauth?.credential(account) ?: vault.decrypt(account.encryptedSecret)
    private fun sentFolder(folder: Folder): Boolean =
        (folder is IMAPFolder && folder.attributes.any { it.equals("\\Sent",true) }) ||
            folder.fullName.substringAfterLast('/').lowercase() in listOf("sent","sent messages","sent items","sent mail","已发送","已发送邮件")
    private fun draftsFolder(folder: Folder): Boolean =
        (folder is IMAPFolder && folder.attributes.any { it.equals("\\Drafts",true) }) ||
            folder.name.lowercase(java.util.Locale.ROOT) in setOf("drafts","draft","草稿","草稿箱")
    private fun trashFolder(folder: Folder): Boolean =
        (folder is IMAPFolder && folder.attributes.any { it.equals("\\Trash",true) }) ||
            folder.name.lowercase(java.util.Locale.ROOT) in trashFolderNames
    private fun archiveFolder(folder: Folder): Boolean =
        (folder is IMAPFolder && folder.attributes.any { it.equals("\\Archive",true) || it.equals("\\All",true) }) ||
            folder.name.lowercase(java.util.Locale.ROOT) in archiveFolderNames
    private fun spamFolder(folder: Folder): Boolean =
        (folder is IMAPFolder && folder.attributes.any { it.equals("\\Junk",true) }) ||
            folder.name.lowercase(java.util.Locale.ROOT) in spamFolderNames
    private data class FolderFlags(val outgoing: Boolean, val inTrash: Boolean, val role: String? = null)
    private fun folderFlags(folder: Folder) = FolderFlags(sentFolder(folder),trashFolder(folder),when {
        folder.fullName.equals("INBOX",true) -> null
        trashFolder(folder) -> "trash"
        draftsFolder(folder) -> "drafts"
        spamFolder(folder) -> "junk"
        archiveFolder(folder) -> "archive"
        else -> null
    })
    private fun listedInboxFlags(folders: Array<out Folder>): FolderFlags? =
        folders.firstOrNull { it.fullName.equals("INBOX",true) }?.let(::folderFlags)

    override fun snapshot(account: StoredAccount, limit: Int): MailboxSnapshot = snapshot(account,limit) { }

    override fun inboxChanges(account: StoredAccount, position: InboxPosition?,
        publish: (List<MessageSummary>) -> Unit): InboxPosition? = withStore(account,background=true) { store ->
        val inbox = store.getFolder("INBOX") as IMAPFolder
        if (position != null && gmailRoute.proxies(account) && unchangedInbox(inbox,position)) return@withStore position
        inbox.open(Folder.READ_ONLY)
        try {
            val uidValidity = inbox.uidValidity
            val reportedNextUid = inbox.uidNext
            val flags = FolderFlags(outgoing=false,inTrash=false)
            val usable = uidValidity > 0 && reportedNextUid > 0
            var nextUid = 1L
            val messages = if (!usable || position == null || position.uidValidity != uidValidity || position.nextUid > reportedNextUid) {
                recentMessages(inbox,100)
            } else {
                nextUid = position.nextUid
                // An explicit upper bound avoids IMAP's reversed range semantics for a range ending in '*'.
                if (nextUid < reportedNextUid) inbox.getMessagesByUID(nextUid,reportedNextUid - 1) else emptyArray()
            }
            for (batch in messages.asList().chunked(25)) {
                publish(readSummaries(account,inbox,batch.toTypedArray(),cached=emptyMap(),flags=flags))
                // EXAMINE can report UIDNEXT for a delivery that the folder's message cache has not seen yet.
                // Advance only through messages actually fetched and stored.
                nextUid = maxOf(nextUid,batch.maxOf { inbox.getUID(it) } + 1)
            }
            if (usable) InboxPosition(uidValidity,nextUid) else null
        } finally {
            if (inbox.isOpen) inbox.close(false)
        }
    }

    private fun unchangedInbox(inbox: IMAPFolder, position: InboxPosition): Boolean {
        val state = inbox.doCommand { protocol ->
            try { protocol.status("INBOX",arrayOf("UIDVALIDITY","UIDNEXT")) }
            catch (_: BadCommandException) { null }
            catch (_: CommandFailedException) { null }
        } as? Status ?: return false
        return state.uidvalidity == position.uidValidity && state.uidnext == position.nextUid
    }

    /** Folder roles from LIST plus the folder state the last complete snapshot read. */
    private data class SnapshotMemo(val fingerprint: String, val listedAt: Long, val inboxFlags: FolderFlags?,
        val sentName: String?, val sentInTrash: Boolean, val statuses: Map<String,FolderStatus>? = null)
    private data class FolderStatus(val uidValidity: Long, val uidNext: Long, val messages: Int, val modSeq: Long)
    private val snapshotMemos = ConcurrentHashMap<String,SnapshotMemo>()

    private fun listFolders(store: Store, fingerprint: String): SnapshotMemo {
        // Angus clears LIST attributes on open. Keep the roles from the directory we need for Sent discovery.
        val folders = store.defaultFolder.list("*")
        val sent = folders.firstOrNull(::sentFolder)
        return SnapshotMemo(fingerprint,System.currentTimeMillis(),listedInboxFlags(folders),sent?.fullName,
            sent?.let(::trashFolder) ?: false)
    }

    /** STATUS with HIGHESTMODSEQ changes on new mail, expunges and flag changes; null without CONDSTORE. */
    private fun folderStatuses(store: Store, names: List<String>): Map<String,FolderStatus>? {
        if (store !is IMAPStore || !(store.hasCapability("CONDSTORE") || store.hasCapability("QRESYNC"))) return null
        val probe = store.getFolder("INBOX") as IMAPFolder
        return names.associateWith { name ->
            val status = probe.doCommand { protocol ->
                protocol.status(name,arrayOf("MESSAGES","UIDNEXT","UIDVALIDITY","HIGHESTMODSEQ"))
            } as? org.eclipse.angus.mail.imap.protocol.Status ?: return null
            if (status.highestmodseq <= 0 || status.uidvalidity <= 0 || status.uidnext <= 0 || status.total < 0) return null
            FolderStatus(status.uidvalidity,status.uidnext,status.total,status.highestmodseq)
        }
    }

    override fun syncPage(account: StoredAccount, limit: Int, publish: (List<MessageSummary>) -> Unit): MailboxSnapshot {
        val previous = cache?.locations?.checkpoint(account,"INBOX")
        if (previous?.modSeq != null) {
            // Do not publish a partial delta if the server rejects an extension or changed generations.
            val page = try { withStore(account,background=true) { store -> delta(account,store,limit) } }
                catch (_: ApiException) { null }
            if (page != null) {
                try { page.messages.chunked(25).forEach(publish) }
                catch (e: Exception) { snapshotMemos.remove(account.view.id); throw e }
                return page
            }
            snapshotMemos.remove(account.view.id)
        }
        // A memo alone cannot prove that the caller persisted the last page.
        if (previous == null) snapshotMemos.remove(account.view.id)
        return snapshot(account,limit,publish)
    }

    private fun delta(account: StoredAccount, store: Store, limit: Int): MailboxSnapshot? {
        if (store !is IMAPStore) return null
        val locations = cache?.locations ?: return null
        val fingerprint = connectionFingerprint(account)
        val memo = snapshotMemos[account.view.id]?.takeIf {
            it.fingerprint == fingerprint && System.currentTimeMillis() - it.listedAt < FOLDER_LIST_TTL_MS
        } ?: listFolders(store,fingerprint)
        val statuses = folderStatuses(store,listOfNotNull("INBOX",memo.sentName)) ?: return null
        val qresync = store.hasCapability("QRESYNC")
        val changed = mutableListOf<MessageSummary>()
        val gone = mutableSetOf<String>()
        val checkpoints = mutableListOf<FolderCheckpoint>()
        for ((name,status) in statuses) {
            val old = locations.checkpoint(account,name) ?: return null
            val cursor = old.position ?: return null
            val seq = old.modSeq ?: return null
            if (cursor.uidValidity != status.uidValidity || cursor.nextUid > status.uidNext || seq > status.modSeq) return null
            if (seq == status.modSeq && cursor.nextUid == status.uidNext) continue
            val known = locations.knownUids(account,name,cursor.uidValidity)
            if (known.isEmpty() && status.messages == 0) {
                checkpoints.add(FolderCheckpoint(name,InboxPosition(status.uidValidity,status.uidNext),status.modSeq))
                continue
            }
            if (known.isEmpty() || known.size > 5000) return null
            val folder = store.getFolder(name) as IMAPFolder
            try {
                val uids = known.keys.sorted().toLongArray()
                val events = folder.open(Folder.READ_ONLY,if (qresync) ResyncData(cursor.uidValidity,seq,uids)
                    else ResyncData.CONDSTORE).orEmpty()
                if (folder.uidValidity != cursor.uidValidity || folder.highestModSeq < status.modSeq) return null
                val updates = linkedMapOf<Long,Message>()
                if (qresync) {
                    for (event in events) when (event) {
                        is MessageVanishedEvent -> event.getUIDs().forEach { known[it]?.let(gone::add) }
                        is jakarta.mail.event.MessageChangedEvent -> updates[folder.getUID(event.message)] = event.message
                    }
                } else {
                    // CHANGEDSINCE alone cannot describe expunges. Probe stored UIDs without loading bodies.
                    if (status.uidNext > 1) for (msg in folder.getMessagesByUIDChangedSince(1,status.uidNext-1,seq))
                        updates[folder.getUID(msg)] = msg
                    for (batch in uids.asList().chunked(250)) {
                        val present = folder.getMessagesByUID(batch.toLongArray()).filterNotNull().mapTo(hashSetOf(),folder::getUID)
                        batch.filterNot { it in present }.mapNotNullTo(gone) { known[it] }
                    }
                }
                if (cursor.nextUid < status.uidNext) {
                    val arrivals = folder.getMessagesByUID(cursor.nextUid,status.uidNext-1)
                    if (arrivals.size > limit) return null
                    for (msg in arrivals) updates[folder.getUID(msg)] = msg
                }
                val relevant = updates.filterKeys { it in known || it in cursor.nextUid until status.uidNext }
                val sent = name != "INBOX"
                val headers = readSummaries(account,folder,relevant.values.toTypedArray(),
                    flags=FolderFlags(sent,sent && memo.sentInTrash))
                changed.addAll(if (sent) headers.map { it.copy(unread=false) } else headers)
                checkpoints.add(FolderCheckpoint(name,InboxPosition(status.uidValidity,status.uidNext),status.modSeq))
            } finally { if (folder.isOpen) folder.close(false) }
        }
        snapshotMemos[account.view.id] = memo.copy(statuses=statuses)
        val warnings = if (memo.sentName == null) listOf("未找到已发送文件夹；在信屿发送的邮件仍会保留在对话中") else emptyList()
        return MailboxSnapshot(changed,warnings,missingLocators=gone,checkpoints=checkpoints,positionsOnly=true)
    }

    override fun snapshot(account: StoredAccount, limit: Int, publish: (List<MessageSummary>) -> Unit): MailboxSnapshot = withStore(account,background=true) { store ->
        val fingerprint = connectionFingerprint(account)
        val memo = snapshotMemos[account.view.id]
            ?.takeIf { it.fingerprint == fingerprint && System.currentTimeMillis() - it.listedAt < FOLDER_LIST_TTL_MS }
            ?: listFolders(store,fingerprint)
        val noSent = "未找到已发送文件夹；在信屿发送的邮件仍会保留在对话中"
        // Read the state before any FETCH, so a change during this snapshot differs next time.
        val statuses = runCatching { folderStatuses(store,listOfNotNull("INBOX",memo.sentName)) }.getOrNull()
        if (statuses != null && statuses == memo.statuses) {
            return@withStore MailboxSnapshot(emptyList(),if (memo.sentName == null) listOf(noSent) else emptyList())
        }
        snapshotMemos[account.view.id] = memo.copy(statuses=null)
        val inbox = store.getFolder("INBOX")
        val cached = cache?.headers(account.ownerId,account.view.id).orEmpty()
        val list = mutableListOf<MessageSummary>(); val warnings = mutableListOf<String>();val missing=mutableSetOf<String>()
        val checkpoints = mutableListOf<FolderCheckpoint>()
        fun reconcile(folder: Folder, recent: List<MessageSummary>) {
            val imap = folder as IMAPFolder
            val validity = imap.uidValidity
            val next = imap.uidNext
            if (validity <= 0 || next <= 0) return
            val remote = recent.map { ids.decode(it.id).uid }.toSet()
            // Only use a complete, bounded sequence window. A truncated FETCH or a new
            // delivery beyond the observed upper bound must never evict another message.
            val count = imap.messageCount
            if (remote.size != minOf(count,limit) || remote.any { it <= 0 || it >= next }) return
            val first = if (count <= limit) 1L else remote.minOrNull() ?: return
            val previous = cache?.locations?.checkpoint(account,folder.fullName)?.position
            var covered = first
            if (previous != null && previous.uidValidity == validity && previous.nextUid < first) {
                // A long disconnect can leave an entire UID range below the newest page.
                // Publish it before certifying the new cursor, including on non-IDLE servers.
                val sent = folder.fullName != "INBOX"
                val flags = if (sent) FolderFlags(true,memo.sentInTrash) else memo.inboxFlags
                val gap = imap.getMessagesByUID(previous.nextUid,first-1)
                for (batch in gap.asList().chunked(25)) {
                    val headers = readSummaries(account,folder,batch.toTypedArray(),cached=cached,flags=flags)
                    publish(if (sent) headers.map { it.copy(unread=false) } else headers)
                }
                covered = previous.nextUid
            }
            cache?.locations?.missingInWindow(account,folder.fullName,validity,first,next,remote)?.let(missing::addAll)
            checkpoints.add(FolderCheckpoint(folder.fullName,InboxPosition(validity,next),statuses?.get(folder.fullName)?.modSeq,firstUid=covered))
        }
        var complete = true
        try {
            inbox.open(Folder.READ_ONLY)
            val recent = readSummaries(account,inbox,limit,cached,memo.inboxFlags)
            reconcile(inbox,recent)
            list.addAll(recent)
            publish(recent)
            val checked = checkCachedUnread(account,inbox,cached.values,recent.mapTo(hashSetOf()) { it.id })
            list.addAll(checked.messages);missing.addAll(checked.missingLocators)
            if (checked.messages.isNotEmpty()) publish(checked.messages)
        }
        finally {
            if (inbox.isOpen) try { inbox.close(false) }
            catch (error: MessagingException) {
                // Headers already received and published remain usable after a cleanup disconnect.
                complete = false
                log.info("IMAP inbox cleanup disconnected after receiving headers: {}",error.javaClass.simpleName)
            }
        }
        val sent = memo.sentName?.let(store::getFolder)
        if (sent == null) warnings.add(noSent)
        else try {
            val sentFlags = FolderFlags(outgoing=true,inTrash=memo.sentInTrash)
            sent.open(Folder.READ_ONLY)
            val outgoing = readSummaries(account,sent,limit,cached,sentFlags).map { it.copy(unread=false) }
            // A failed Sent write must not certify a cursor for rows that never committed.
            publish(outgoing)
            reconcile(sent,outgoing)
            list.addAll(outgoing)
        } catch (_: Exception) {
            complete = false
            warnings.add("暂时无法同步已发送文件夹，已保留现有对话")
        }
        finally { if (sent?.isOpen == true) runCatching { sent.close(false) } }
        // A failed Sent read lists folders again next time; only a complete read can skip an unchanged mailbox.
        if (complete) snapshotMemos[account.view.id] = memo.copy(statuses=statuses)
        else snapshotMemos.remove(account.view.id)
        MailboxSnapshot(list,warnings,missing,checkpoints,positionsOnly=true)
    }
    override fun history(account: StoredAccount, query: HistoryQuery): HistoryBatch = withStore(account,retryRead=true) { store ->
        val messages = mutableListOf<MessageSummary>()
        val cursor = query.cursor.toMutableMap()
        val warnings = mutableListOf<String>()
        val term = historyTerm(query)
        val searchSent = cursor["sent"] != ""
        val folders by lazy(LazyThreadSafetyMode.NONE) { store.defaultFolder.list("*") }
        val cached by lazy(LazyThreadSafetyMode.NONE) { cache?.headers(account.ownerId,account.view.id).orEmpty() }
        for (role in listOf("inbox","sent")) {
            if (cursor[role] == "") continue
            val folder = if (role == "inbox") store.getFolder("INBOX") else folders.firstOrNull(::sentFolder)
            if (folder == null) {
                warnings.add("未找到已发送文件夹")
                cursor[role] = ""
                continue
            }
            try {
                val flags = when {
                    role == "sent" -> folderFlags(folder)
                    searchSent -> listedInboxFlags(folders)
                    else -> null
                }
                folder.open(Folder.READ_ONLY)
                val uidFolder = folder as UIDFolder
                val anchor = cursor[role]
                val start = anchor?.let { beforeMessage(folder,uidFolder,it) } ?: folder.messageCount
                val candidates = when {
                    start < 1 -> emptyList()
                    term == null -> folder.getMessages((start-HISTORY_PAGE_SIZE).coerceAtLeast(1),start).reversed()
                    else -> {
                        val matches = if (anchor != null && start <= HISTORY_SEARCH_RANGE_LIMIT)
                            searchHistoryRange(folder,term,start) else folder.search(term)
                        historyCandidates(matches,start)
                    }
                }
                val page = candidates.take(HISTORY_PAGE_SIZE).toTypedArray()
                if (page.isNotEmpty()) {
                    messages.addAll(readSummaries(account,folder,page,query.attachmentName,cached,flags))
                }
                cursor[role] = if (candidates.size > HISTORY_PAGE_SIZE)
                    "${uidFolder.uidValidity}:${uidFolder.getUID(page.last())}" else ""
            } finally { if (folder.isOpen) runCatching { folder.close(false) } }
        }
        if (query.attachmentName) {
            // Nonmatches never reach the persistent history cache.
            val unmatched = messages.filterNot(query::matches)
            synchronized(historyFileNames) {
                for (message in unmatched) {
                    val names = message.attachmentNames ?: continue
                    if (names.sumOf { it.length } > 8192) continue
                    historyFileNames[historyFileKey(account,message.id)] = names
                    if (historyFileNames.size > 128) historyFileNames.remove(historyFileNames.keys.first())
                }
            }
        }
        HistoryBatch(messages,cursor,warnings)
    }

    private fun searchHistoryRange(folder: Folder, term: SearchTerm, last: Int): Array<Message> =
        try {
            // Angus converts these message objects to an IMAP sequence set.
            folder.search(term,folder.getMessages(1,last))
        } catch (error: MessagingException) {
            if (error.cause !is BadCommandException) throw error
            folder.search(term)
        }

    private fun historyCandidates(matches: Array<Message>, start: Int): List<Message> {
        val limit = HISTORY_PAGE_SIZE + 1
        val latest = PriorityQueue<Message>(limit,compareBy { it.messageNumber })
        for (index in matches.indices.reversed()) {
            val message = matches[index]
            val number = message.messageNumber
            if (number > start) continue
            if (latest.size == limit) {
                if (number <= latest.peek().messageNumber) continue
                latest.poll()
            }
            latest.add(message)
        }
        return latest.sortedByDescending { it.messageNumber }
    }

    private fun beforeMessage(folder: Folder, uids: UIDFolder, cursor: String): Int {
        val validity = cursor.substringBefore(':').toLongOrNull()
        val uid = cursor.substringAfter(':', "").toLongOrNull()
        if (validity == null || uid == null || uid <= 0) throw ApiException(400,"历史邮件游标无效")
        if (validity != uids.uidValidity) throw ApiException(409,"邮箱历史已变化，请重新搜索")
        if (uid == 1L) return 0
        uids.getMessageByUID(uid)?.let { return it.messageNumber-1 }
        // An expunged anchor must not shift the next page past older UIDs.
        val nearby = (uid-32).coerceAtLeast(1)..<uid
        val previous = try {
            uids.getMessagesByUID(nearby.first,nearby.last).asSequence()
                .filter { !it.isExpunged && uids.getUID(it) in nearby }
                .maxOfOrNull { it.messageNumber }
        } catch (error: MessagingException) {
            if (error.cause !is BadCommandException && error.cause !is CommandFailedException) throw error
            null
        }
        if (previous != null) return previous

        // Sparse UIDs can leave the nearby range empty.
        var low = 1
        var high = folder.messageCount
        while (low <= high) {
            val middle = low+(high-low)/2
            if (uids.getUID(folder.getMessage(middle)) < uid) low = middle+1 else high = middle-1
        }
        return high
    }
    private fun historyTerm(query: HistoryQuery): SearchTerm? {
        val terms = mutableListOf<SearchTerm>()
        // IMAP date comparisons have day granularity and use the server's calendar.
        // Widen the provider filter, then apply exact millisecond bounds to summaries.
        query.since?.let { terms.add(ReceivedDateTerm(ComparisonTerm.GE,Date(it-86_400_000))) }
        query.before?.let { terms.add(ReceivedDateTerm(ComparisonTerm.LT,Date(it+172_800_000))) }
        if (!query.attachmentName) {
            val value = query.contact ?: query.keyword
            val text = listOf(FromStringTerm(value),RecipientStringTerm(Message.RecipientType.TO,value),
                RecipientStringTerm(Message.RecipientType.CC,value),RecipientStringTerm(Message.RecipientType.BCC,value))
            terms.add(OrTerm((text + if (query.contact == null) listOf(SubjectTerm(value)) else emptyList()).toTypedArray()))
        }
        return if (terms.isEmpty()) null else AndTerm(terms.toTypedArray())
    }
    /** Check cached unread UIDs outside the recent-message window. */
    private fun checkCachedUnread(account: StoredAccount, folder: Folder, cached: Collection<MessageSummary>,
        recentIds: Set<String>): MailboxSnapshot {
        val uidFolder=folder as IMAPFolder
        val unread = cached.filter {
            it.folder == folder.fullName && it.unread && !it.outgoing && it.id !in recentIds && !it.id.startsWith("local:") && !it.id.startsWith("pending:")
        }
        val missing=mutableSetOf<String>();val refreshed=mutableListOf<MessageSummary>()
        val valid=unread.mapNotNull { summary ->
            val locator=ids.decode(summary.id)
            if (locator.accountId != account.view.id || locator.folder != folder.fullName || locator.remoteId != null) null
            else if (locator.uidValidity != uidFolder.uidValidity) { missing.add(summary.id);null }
            else summary to locator.uid
        }
        valid.chunked(100).forEach { batch ->
            val byUid = readCachedFlags(uidFolder, batch.map { it.second }.toSet())
            batch.forEach { (summary,uid) ->
                val flags = byUid[uid]
                if (flags == null) {
                    missing.add(summary.id)
                } else {
                    val unread = !flags.contains(Flags.Flag.SEEN)
                    val starred = flags.contains(Flags.Flag.FLAGGED)
                    if (summary.unread != unread || summary.starred != starred) {
                        refreshed.add(summary.copy(unread=unread,starred=starred))
                    }
                }
            }
        }
        return MailboxSnapshot(refreshed,missingLocators=missing)
    }

    private fun readCachedFlags(folder: IMAPFolder, uids: Set<Long>): Map<Long, Flags> {
        val flags = mutableMapOf<Long, Flags>()
        val complete = folder.doCommand { protocol ->
            val items = Argument().writeAtom("UID").writeAtom("FLAGS")
            val args = Argument().writeAtom(uids.joinToString(",")).writeArgument(items)
            val responses = protocol.command("UID FETCH", args)
            val result = responses.last()
            protocol.notifyResponseHandlers(responses)
            if (result.isNO || result.isBAD) return@doCommand false
            protocol.handleResult(result)
            for (response in responses) {
                // Let Angus resolve renumbering or incomplete FETCH responses before pruning cache rows.
                if (response is IMAPResponse && response.keyEquals("EXPUNGE")) return@doCommand false
                if (response !is FetchResponse) continue
                val uid = response.getItem(UID::class.java)?.uid ?: return@doCommand false
                if (uid in uids) flags[uid] = response.getItem(FLAGS::class.java) ?: return@doCommand false
            }
            true
        } == true
        if (complete) return flags

        val found = folder.getMessagesByUID(uids.toLongArray()).filterNotNull()
        if (found.isNotEmpty()) folder.fetch(found.toTypedArray(), FetchProfile().apply { add(FetchProfile.Item.FLAGS) })
        return found.filterNot { it.isExpunged }.associate { folder.getUID(it) to it.flags }
    }

    private fun readSummaries(account: StoredAccount, f: Folder, limit: Int,
        cached: Map<String,MessageSummary>? = null, flags: FolderFlags? = null): List<MessageSummary> =
        readSummaries(account,f,recentMessages(f,limit),cached=cached,flags=flags)

    private fun recentMessages(f: Folder, limit: Int): Array<Message> {
        val count = f.messageCount
        return if (count <= 0) emptyArray() else f.getMessages((count - limit.coerceIn(1, 100) + 1).coerceAtLeast(1),count)
    }
    private fun readSummaries(account: StoredAccount, f: Folder, messages: Array<Message>, filenames: Boolean = false,
        cached: Map<String,MessageSummary>? = null, flags: FolderFlags? = null): List<MessageSummary> {
        if (messages.isEmpty()) return emptyList()
        val headers = cached ?: cache?.headers(account.ownerId,account.view.id).orEmpty()
        val folderName = f.fullName
        val hasFolderHeaders = headers.values.any { it.folder == folderName }
        // Gmail can use a larger batch when the FETCH does not include MIME structure.
        val headerBatchSize = if (account.view.providerId == "gmail") 25 else 10
        val structureBatchSize = 10
        fun fetchMetadata(chunk: List<Message>, includeStructure: Boolean) {
            val profile = summaryProfile()
            if (includeStructure) profile.add(FetchProfile.Item.CONTENT_INFO)
            f.fetch(chunk.toTypedArray(), profile)
        }
        if (!hasFolderHeaders) {
            // The full profile already requests flags and UIDs on a cold read.
            messages.asList().chunked(if (filenames) structureBatchSize else headerBatchSize)
                .forEach { fetchMetadata(it,filenames) }
        } else {
            f.fetch(messages, FetchProfile().apply { add(FetchProfile.Item.FLAGS); add(UIDFolder.FetchProfileItem.UID) })
        }
        val located = messages.map { it to encodedLocator(account,f,it) }
        val knownNames = if (filenames && hasFolderHeaders) synchronized(historyFileNames) {
            buildMap {
                for ((_,id) in located) {
                    if (headers[id]?.attachmentNames != null) continue
                    historyFileNames[historyFileKey(account,id)]?.let { put(id,it) }
                }
            }
        } else emptyMap()
        // Reuse metadata only for the exact UIDVALIDITY/UID locator; flags were refreshed above.
        if (hasFolderHeaders) {
            val uncached = located.filter { (_,id) -> id !in headers }
            val (withStructure, headersOnly) = if (filenames) uncached.partition { it.second !in knownNames }
                else emptyList<Pair<Message,String>>() to uncached
            val headerBatches = headersOnly.chunked(headerBatchSize)
            val structureBatches = withStructure.chunked(structureBatchSize)
            val mixedBatchCount = (uncached.size + structureBatchSize - 1) / structureBatchSize
            // Separate header-only reads whenever that avoids extra structure reads without another round trip.
            if (headerBatches.size + structureBatches.size <= mixedBatchCount) {
                headerBatches.forEach { batch -> fetchMetadata(batch.map { it.first },false) }
                structureBatches.forEach { batch -> fetchMetadata(batch.map { it.first },true) }
            } else {
                for (batch in uncached.chunked(structureBatchSize)) {
                    fetchMetadata(batch.map { it.first },batch.any { it.second !in knownNames })
                }
            }
        }
        if (filenames && hasFolderHeaders) {
            val missingFilenames = located.mapNotNull { (message, id) ->
                val header = headers[id]
                message.takeIf { header != null && header.attachmentNames == null && id !in knownNames }
            }
            missingFilenames.chunked(structureBatchSize).forEach { batch ->
                f.fetch(batch.toTypedArray(),FetchProfile().apply { add(FetchProfile.Item.CONTENT_INFO) })
            }
        }
        val roles = flags ?: folderFlags(f)
        return located.map { (message,id) ->
            val header = headers[id]?.copy(accountName=account.view.name,accountEmail=account.view.email,
                unread=!roles.outgoing && !message.isSet(Flags.Flag.SEEN),outgoing=roles.outgoing,
                starred=message.isSet(Flags.Flag.FLAGGED),inTrash=roles.inTrash,
                folderRoles=roles.role?.let { mapOf(f.fullName to it) }.orEmpty())
                ?: summary(account,f,message,id,flags=roles)
            if (filenames && header.attachmentNames == null)
                header.copy(attachmentNames=knownNames[id] ?: attachmentNames(message)) else header
        }.sortedByDescending { it.receivedAt }
    }
    private fun attachmentNames(message: Message): List<String> {
        val names = mutableListOf<String>()
        var remaining = 500
        fun visit(part: Part, depth: Int) {
            if (depth > 30 || remaining-- <= 0) return
            part.fileName?.let { name -> names.add(runCatching { MimeUtility.decodeText(name) }.getOrDefault(name).take(512)) }
            if (part.isMimeType("multipart/*")) {
                val multi = part.content as? Multipart ?: return
                for (index in 0 until multi.count) {
                    if (remaining <= 0) break
                    visit(multi.getBodyPart(index),depth+1)
                }
            }
        }
        visit(message,0)
        return names.distinct()
    }
    private fun summaryProfile() = FetchProfile().apply {
        add(FetchProfile.Item.FLAGS); add(FetchProfile.Item.SIZE); add(UIDFolder.FetchProfileItem.UID)
        add(IMAPFolder.FetchProfileItem.INTERNALDATE)
        summaryHeaders.forEach { add(it) }
    }
    private fun address(value: Address?): MailAddress {
        val parsed = value as? InternetAddress
        return MailAddress(parsed?.personal.orEmpty(), parsed?.address ?: value?.toString().orEmpty())
    }
    private fun headerAddresses(metadata: MimeMessage, name: String): List<MailAddress> =
        metadata.getHeader(name).orEmpty().flatMap { value ->
            try { InternetAddress.parseHeader(value,false).mapNotNull { parsed ->
                try { parsed.validate();address(parsed) }
                catch (_: AddressException) { null }
            } }
            catch (_: AddressException) { emptyList() }
        }
    private fun encodedLocator(account: StoredAccount, folder: Folder, message: Message): String {
        val uidFolder = folder as? UIDFolder ?: throw ApiException(502, "服务器未提供持久邮件标识")
        return ids.encode(MessageLocator(account.view.id,folder.fullName,uidFolder.uidValidity,uidFolder.getUID(message)))
    }
    private fun summary(account: StoredAccount, folder: Folder, message: Message,
        id: String = encodedLocator(account,folder,message), metadata: MimeMessage = mailHeaderMessage(message),
        flags: FolderFlags): MessageSummary {
        val from = headerAddresses(metadata,"From").ifEmpty { headerAddresses(metadata,"Sender") }
        return MessageSummary(id,
            account.view.id,account.view.name,account.view.email,folder.fullName,metadata.subject ?: "（无主题）",
            from.firstOrNull() ?: MailAddress("无法识别发件人",""),(message.receivedDate ?: metadata.sentDate)?.time ?: 0,
            !message.isSet(Flags.Flag.SEEN),headerAddresses(metadata,"To"),
            headerAddresses(metadata,"Cc"),metadata.getHeader("Message-ID")?.firstOrNull(),
            metadata.getHeader("In-Reply-To")?.firstOrNull(),
            if (metadata.getHeader("Reply-To") == null) from else headerAddresses(metadata,"Reply-To"),
            headerAddresses(metadata,"Bcc"),flags.outgoing,
            metadata.getHeader("X-MailIsle-Request-ID")?.firstOrNull()?.trim()?.takeIf { value ->
                value.length == 36 && runCatching { java.util.UUID.fromString(value).toString().equals(value,true) }.getOrDefault(false)
            },starred=message.isSet(Flags.Flag.FLAGGED),inTrash=flags.inTrash,
            folderRoles=flags.role?.let { mapOf(folder.fullName to it) }.orEmpty())
    }
    private fun find(folder: Folder, locator: MessageLocator): Message {
        if (locator.remoteId != null) throw ApiException(400, "邮件协议标识不匹配，请刷新列表")
        val uidFolder = folder as UIDFolder
        if (uidFolder.uidValidity != locator.uidValidity) throw RemoteMessageMissing(409)
        return uidFolder.getMessageByUID(locator.uid) ?: throw RemoteMessageMissing()
    }
    override fun detail(account: StoredAccount, locator: MessageLocator): MessageDetail = withFolder(account,locator.folder,readFlags=true,retryRead=true) { folder,flags ->
        val message = find(folder,locator)
        folder.fetch(arrayOf(message),summaryProfile().apply {
            add(FetchProfile.Item.CONTENT_INFO)
            add("List-Unsubscribe")
            add("List-Unsubscribe-Post")
            add("Authentication-Results")
        })
        val metadata = mailHeaderMessage(message)
        if (message.size > 32 * 1024 * 1024) throw ApiException(413, "邮件超过首版在线解析限制（32 MB），请使用原邮箱查看")
        val text = StringBuilder()
        val html = StringBuilder()
        val calendar = StringBuilder()
        val attachments = mutableListOf<AttachmentView>()
        var parts = 0
        fun visit(part: Part, path: String) {
            if (++parts > 500) throw ApiException(413, "邮件结构过于复杂")
            val file = part.fileName
            val isCalendar = part.isMimeType("text/calendar") ||
                (file != null && file.lowercase().endsWith(".ics"))
            if (isCalendar && calendar.length < 200_000) {
                runCatching {
                    val raw = when (val c = part.content) {
                        is String -> c
                        is java.io.InputStream -> c.readBytes().toString(Charsets.UTF_8)
                        else -> part.inputStream.readBytes().toString(Charsets.UTF_8)
                    }
                    calendar.append(raw.take(200_000 - calendar.length))
                }
            }
            if (file != null || Part.ATTACHMENT.equals(part.disposition, true) || part.isMimeType("image/*")) {
                // BODYSTRUCTURE already describes the Content-ID of each MIME part, including its absence.
                val contentId = if (part is IMAPBodyPart) part.contentID
                    else (part as? MimePart)?.contentID ?: part.getHeader("Content-ID")?.firstOrNull()
                attachments.add(AttachmentView(path.ifEmpty { "root" }, runCatching { MimeUtility.decodeText(file ?: "附件") }.getOrDefault("附件"),
                    part.contentType.substringBefore(';'),part.size,
                    contentId?.trim()?.removeSurrounding("<", ">")?.take(500),
                    Part.INLINE.equals(part.disposition,true) || (part.isMimeType("image/*") && !Part.ATTACHMENT.equals(part.disposition,true))))
            } else if (part.isMimeType("text/plain")) {
                if (text.length < 200_000) text.append((part.content as? String).orEmpty().take(200_000 - text.length))
            } else if (part.isMimeType("text/html")) {
                if (html.length < 400_000) html.append((part.content as? String).orEmpty().take(400_000 - html.length))
            } else if (part.isMimeType("multipart/*")) {
                val multipart = part.content as Multipart
                for (i in 0 until multipart.count) visit(multipart.getBodyPart(i), if (path.isEmpty()) "$i" else "$path.$i")
            }
        }
        visit(message, "")
        val safeHtml = html.toString().takeIf { it.isNotBlank() }?.let(::mailHtml)
        val unsub = MailMetadataParser.parseUnsubscribe(
            message.getHeader("List-Unsubscribe")?.firstOrNull(),
            message.getHeader("List-Unsubscribe-Post")?.firstOrNull(),
        )
        val authStatus = MailMetadataParser.parseAuthResults(
            message.getHeader("Authentication-Results")?.toList().orEmpty(),
        )
        val invite = calendar.toString().takeIf { it.isNotBlank() }?.let(MailMetadataParser::parseCalendarInvite)
        MessageDetail(summary(account,folder,message,metadata=metadata,flags=flags ?: folderFlags(folder)),
            headerAddresses(metadata,"To"),headerAddresses(metadata,"Cc"),
            text.toString().ifBlank { safeHtml?.let { Jsoup.parse(it).wholeText() }.orEmpty() },safeHtml,attachments,
            message.getHeader("Message-ID")?.firstOrNull(),contentVersion=MAIL_CONTENT_VERSION,
            unsubscribe=unsub,calendarInvite=invite,authStatus=authStatus)
    }
    override fun rawMessage(account: StoredAccount, locator: MessageLocator): AttachmentDownload = withFolder(account,locator.folder,retryRead=true) { folder,_ ->
        val message = find(folder,locator)
        if (message.size > 32 * 1024 * 1024) throw ApiException(413, "邮件超过 32 MB 导出限制")
        val subject = runCatching { message.subject }.getOrNull().orEmpty().replace(Regex("[^\\p{L}\\p{N}._-]+"), "_").take(60).ifBlank { "message" }
        val baos = java.io.ByteArrayOutputStream()
        message.writeTo(baos)
        AttachmentDownload("$subject.eml", baos.toByteArray())
    }
    override fun attachment(account: StoredAccount, locator: MessageLocator, part: String): AttachmentDownload = withFolder(account,locator.folder) { folder,_ ->
        var selected: Part = find(folder,locator)
        if (part != "root") {
            if (part.length > 100 || !attachmentPartPath.matches(part)) throw ApiException(400, "附件标识无效")
            for (index in part.split('.').map { it.toIntOrNull() ?: -1 }) {
                if (!selected.isMimeType("multipart/*")) throw ApiException(404, "附件不存在")
                val multi = selected.content as Multipart
                if (index !in 0 until multi.count) throw ApiException(404, "附件不存在")
                selected = multi.getBodyPart(index)
            }
        }
        if (selected.fileName == null && !Part.ATTACHMENT.equals(selected.disposition,true) && !selected.isMimeType("image/*")) throw ApiException(404, "附件不存在")
        val bytes = selected.inputStream.use { it.readNBytes(properties.maxAttachmentBytes + 1) }
        if (bytes.size > properties.maxAttachmentBytes) throw ApiException(413, "附件超过下载限制（10 MB）")
        val filename = runCatching { MimeUtility.decodeText(selected.fileName ?: "attachment") }.getOrDefault("attachment")
        AttachmentDownload(filename.replace(unsafeFilenameChars,"_").take(200),bytes)
    }
    override fun setSeen(account: StoredAccount, locator: MessageLocator, seen: Boolean) = withFolder(account,locator.folder,true) { folder,_ ->
        find(folder,locator).setFlag(Flags.Flag.SEEN,seen)
    }
    override fun markRead(account: StoredAccount, locators: List<MessageLocator>, report: (SeenBatch) -> Unit) {
        if (locators.any { it.remoteId != null || it.accountId != account.view.id })
            throw ApiException(409,"邮件协议标识已变化，请同步后再试")
        for ((name, entries) in locators.groupBy { it.folder }) {
            try {
                withFolder(account,name,writable=true,readFlags=true) { source, roles ->
                    if (roles?.inTrash == true) return@withFolder
                    val folder = source as IMAPFolder
                    val (current, stale) = entries.partition { it.uidValidity == folder.uidValidity }
                    if (stale.isNotEmpty()) report(SeenBatch(missing=stale))
                    for (batch in current.chunked(100)) {
                        val before = readCachedFlags(folder,batch.map { it.uid }.toSet())
                        val active = batch.filter { before[it.uid]?.contains(Flags.Flag.DELETED) == false }
                        val pending = active.filterNot { before.getValue(it.uid).contains(Flags.Flag.SEEN) }
                        val after = if (pending.isEmpty()) before else {
                            folder.doCommand { protocol ->
                                val uids = pending.joinToString(",") { it.uid.toString() }
                                protocol.simpleCommand("UID STORE $uids +FLAGS.SILENT (\\Seen)",null)
                                null
                            }
                            readCachedFlags(folder,active.map { it.uid }.toSet())
                        }
                        report(SeenBatch(
                            marked=active.filter { after[it.uid]?.contains(Flags.Flag.SEEN) == true },
                            missing=batch.filter { it.uid !in before || (it in active && it.uid !in after) },
                        ))
                    }
                }
            } catch (_: RemoteMessageMissing) {
                report(SeenBatch(missing=entries))
            }
        }
    }
    override fun setStarred(account: StoredAccount, locator: MessageLocator, starred: Boolean) = withFolder(account,locator.folder,true) { folder,_ ->
        if (!folder.permanentFlags.contains(Flags.Flag.FLAGGED)) throw ApiException(422,"该文件夹不支持永久星标")
        val message=find(folder,locator)
        message.setFlag(Flags.Flag.FLAGGED,starred)
    }
    private fun selectableFolders(store: Store) =
        store.defaultFolder.list("*").filter { it.type and Folder.HOLDS_MESSAGES != 0 }

    private fun trashDestination(folders: List<Folder>): Folder? = folders
        .filter { it is IMAPFolder && it.attributes.any { a -> a.equals("\\Trash",true) } }
        .ifEmpty { folders.filter { it is IMAPFolder && trashFolder(it) &&
            it.attributes.none { a -> a.lowercase(java.util.Locale.ROOT) in nonTrashRoles } } }
        .singleOrNull()

    private fun archiveDestination(folders: List<Folder>): Folder? = folders
        .filter { it is IMAPFolder && it.attributes.any { a -> a.equals("\\Archive",true) } }
        .ifEmpty { folders.filter { it is IMAPFolder && it.attributes.any { a -> a.equals("\\All",true) } } }
        .ifEmpty { folders.filter { it is IMAPFolder && archiveFolder(it) &&
            it.attributes.none { a -> a.lowercase(java.util.Locale.ROOT) in nonArchiveRoles } } }
        .singleOrNull()

    private fun spamDestination(folders: List<Folder>): Folder? = folders
        .filter { it is IMAPFolder && it.attributes.any { a -> a.equals("\\Junk",true) } }
        .ifEmpty { folders.filter { it is IMAPFolder && spamFolder(it) &&
            it.attributes.none { a -> a.lowercase(java.util.Locale.ROOT) in nonSpamRoles } } }
        .singleOrNull()

    override fun trash(account: StoredAccount, locator: MessageLocator) {
        relocate(account,locator,BatchMailAction.TRASH,null)
    }
    override fun archive(account: StoredAccount, locator: MessageLocator) {
        relocate(account,locator,BatchMailAction.ARCHIVE,null)
    }
    override fun markSpam(account: StoredAccount, locator: MessageLocator) {
        relocate(account,locator,BatchMailAction.SPAM,null)
    }
    override fun move(account: StoredAccount, locator: MessageLocator, targetFolder: String) {
        relocate(account,locator,BatchMailAction.MOVE,targetFolder)
    }
    private data class Destination(val fingerprint: String, val path: String, val role: String, val listed: Long)
    private val destinations = ConcurrentHashMap<Pair<String,BatchMailAction>,Destination>()

    private fun clearRoles(account: StoredAccount) {
        snapshotMemos.remove(account.view.id)
        destinations.keys.removeIf { it.first == account.view.id }
    }

    private fun resolveDestination(account: StoredAccount, source: Folder, store: IMAPStore, action: BatchMailAction,
                                   target: String?): Pair<Folder,String> {
        val key = account.view.id to action
        val fingerprint = connectionFingerprint(account)
        if (action == BatchMailAction.TRASH && trashFolder(source))
            throw ApiException(422,"邮件已在垃圾箱中，请从邮件视图打开垃圾箱执行永久删除")
        destinations[key]?.takeIf { it.fingerprint == fingerprint && System.currentTimeMillis()-it.listed < FOLDER_LIST_TTL_MS }?.let {
            val folder = store.getFolder(it.path)
            if (folder.exists() && folder.type and Folder.HOLDS_MESSAGES != 0) {
                if (folder.fullName == source.fullName) throw ApiException(409,"邮件已在目标文件夹中")
                return folder to it.role
            }
            destinations.remove(key,it)
        }
        val folders = selectableFolders(store)
        val destination = when (action) {
            BatchMailAction.TRASH -> {
                trashDestination(folders) ?: throw ApiException(422,"未能确定原邮箱的垃圾箱，请在原邮箱中操作")
            }
            BatchMailAction.ARCHIVE -> archiveDestination(folders) ?: run {
                val candidate = store.defaultFolder.getFolder("Archive")
                if (!candidate.exists() && !runCatching { candidate.create(Folder.HOLDS_MESSAGES) }.getOrDefault(false))
                    throw ApiException(422,"未能确定或创建原邮箱的归档文件夹，请使用“移动到文件夹”手动选择")
                candidate
            }
            BatchMailAction.SPAM -> spamDestination(folders) ?: throw ApiException(422,"未能确定原邮箱的垃圾邮件文件夹")
            BatchMailAction.MOVE -> folders.firstOrNull { it.fullName == target?.trim() }
                ?: throw ApiException(404,"目标文件夹不存在，请刷新文件夹列表")
            else -> error("Not a move")
        }
        val path = destination.fullName
        if (path == source.fullName) throw ApiException(409,"邮件已在目标文件夹中")
        val role = when {
            action == BatchMailAction.TRASH || trashFolder(destination) -> "trash"
            action == BatchMailAction.SPAM || spamFolder(destination) -> "junk"
            action == BatchMailAction.ARCHIVE || archiveFolder(destination) -> "archive"
            path.equals("INBOX",true) -> "inbox"
            sentFolder(destination) -> "sent"
            draftsFolder(destination) -> "drafts"
            else -> "custom"
        }
        if (action != BatchMailAction.MOVE) destinations[key] = Destination(fingerprint,path,role,System.currentTimeMillis())
        return destination to role
    }

    override fun batch(account: StoredAccount, locators: List<MessageLocator>, action: BatchMailAction,
                       target: String?): Map<MessageLocator,MailOutcome> {
        val first = locators.first()
        if (locators.any { it.remoteId != null || it.accountId != account.view.id || it.folder != first.folder ||
                it.uidValidity != first.uidValidity || it.uid !in 1..4294967295L }) throw ApiException(409,"邮件位置无效")
        return withFolder(account,first.folder,true) { source,_ ->
            val folder = source as IMAPFolder
            if (folder.uidValidity != first.uidValidity) throw ApiException(409,"文件夹已变化，请刷新后重试")
            val store = folder.store as IMAPStore
            val before = readCachedFlags(folder,locators.map { it.uid }.toSet())
            val active = locators.filter { before[it.uid]?.contains(Flags.Flag.DELETED) == false }.sortedBy { it.uid }
            val rejected = MailOutcome(error="邮件位置已变化，请刷新")
            if (active.isEmpty()) return@withFolder locators.associateWith { rejected }
            val uids = UIDSet.toString(UIDSet.createUIDSets(active.map { it.uid }.toLongArray()))
            if (action == BatchMailAction.MARK_READ || action == BatchMailAction.MARK_UNREAD) {
                val seen = action == BatchMailAction.MARK_READ
                val sign = if (seen) "+" else "-"
                folder.doCommand { it.simpleCommand("UID STORE $uids ${sign}FLAGS.SILENT (\\Seen)",null); null }
                val flags = readCachedFlags(folder,active.map { it.uid }.toSet())
                return@withFolder locators.associateWith {
                    if (flags[it.uid]?.contains(Flags.Flag.SEEN) == seen) MailOutcome() else rejected
                }
            }
            val (dest,role) = resolveDestination(account,source,store,action,target)
            val path = dest.fullName
            val move = store.hasCapability("MOVE")
            if (!move && (!store.hasCapability("UIDPLUS") || !folder.permanentFlags.contains(Flags.Flag.DELETED)))
                throw ApiException(422,"服务器未提供安全移动能力")
            var mapped = emptyMap<Long,MessageLocator>()
            folder.doCommand { protocol ->
                val args = Argument().writeAtom(uids)
                if (protocol.supportsUtf8()) args.writeString(path,Charsets.UTF_8)
                else args.writeString(org.eclipse.angus.mail.imap.protocol.BASE64MailboxEncoder.encode(path))
                val replies = protocol.command(if (move) "UID MOVE" else "UID COPY",args)
                protocol.notifyResponseHandlers(replies)
                protocol.handleResult(replies.last())
                val receiptLines = replies.map { it.toString() }
                mapped = copyReceipts(receiptLines,active,path)
                if (move && mapped.isEmpty() && receiptLines.any { it.contains("[COPYUID ",true) })
                    throw ApiException(502,"目标 UID 映射不完整，请刷新并核对邮箱")
                if (!move) {
                    if (mapped.size != active.size)
                        throw ApiException(502,"目标副本未全部确认，原件未移除，请核对邮箱")
                    protocol.simpleCommand("UID STORE $uids +FLAGS.SILENT (\\Deleted)",null)
                    protocol.uidexpunge(UIDSet.createUIDSets(active.map { it.uid }.toLongArray()))
                }
                null
            }
            val left = readCachedFlags(folder,active.map { it.uid }.toSet())
            locators.associateWith {
                if (it !in active || it.uid in left || (mapped.isNotEmpty() && it.uid !in mapped)) rejected
                else MailOutcome(MailMove(mapped[it.uid],path,mapOf(path to role)))
            }
        }
    }

    override fun relocate(account: StoredAccount, locator: MessageLocator, action: BatchMailAction, target: String?): MailMove =
        withFolder(account,locator.folder,true) { source,_ ->
            val store = source.store as? IMAPStore ?: throw ApiException(422,"此服务器暂不支持安全移动邮件")
            val (destination,role) = resolveDestination(account,source,store,action,target)
            val path = destination.fullName
            val message = find(source,locator)
            val receipt = try {
                moveMessageSafely(source as IMAPFolder,destination,message,store.hasCapability("MOVE"),store.hasCapability("UIDPLUS"),path)
            } catch (e: ApiException) { throw e }
            catch (_: Exception) { throw ApiException(502,"移动结果待确认，请刷新并检查原邮箱后再操作") }
            val next = receipt?.takeIf { it.uidvalidity > 0 && it.uid > 0 }
                ?.let { MessageLocator(locator.accountId,path,it.uidvalidity,it.uid) }
            MailMove(next,path,mapOf(path to role))
        }
    override fun trashSnapshot(account: StoredAccount): TrashSnapshot = withStore(account) { store ->
        val folder = trashDestination(selectableFolders(store)) as? IMAPFolder
            ?: throw ApiException(422,"无法确定唯一的垃圾箱")
        folder.open(Folder.READ_ONLY)
        try {
            val generation = folder.uidValidity
            val count = folder.messageCount
            if (generation <= 0) throw ApiException(422,"垃圾箱缺少持久标识")
            val result = mutableListOf<MessageLocator>()
            for (start in 1..count step 250) {
                val messages = folder.getMessages(start,minOf(start+249,count))
                folder.fetch(messages,FetchProfile().apply { add(UIDFolder.FetchProfileItem.UID) })
                for (message in messages) {
                    val uid = folder.getUID(message)
                    if (uid <= 0) throw ApiException(409,"垃圾箱已变化，请刷新后重试")
                    result.add(MessageLocator(account.view.id,folder.fullName,generation,uid))
                }
            }
            if (folder.messageCount != count || result.distinct().size != count)
                throw ApiException(409,"垃圾箱已变化，请重新确认")
            TrashSnapshot(result)
        } finally { if (folder.isOpen) folder.close(false) }
    }

    override fun deleteTrash(account: StoredAccount, selected: List<MessageLocator>, verifyOnly: Boolean): Set<MessageLocator> =
        withFolder(account,selected.first().folder,true) { source,_ ->
            val folder = source as IMAPFolder
            val store = folder.store as IMAPStore
            if (trashDestination(selectableFolders(store))?.fullName != folder.fullName || selected.any {
                    it.accountId != account.view.id || it.remoteId != null || it.folder != folder.fullName ||
                        it.uidValidity != folder.uidValidity || it.uid !in 1..4294967295L
                }) throw ApiException(409,"只能永久删除当前垃圾箱里的邮件")
            if (!store.hasCapability("UIDPLUS") || !folder.permanentFlags.contains(Flags.Flag.DELETED))
                throw ApiException(422,"原邮箱不支持安全批量永久删除")
            val uids = selected.map { it.uid }.toSortedSet()
            if (readCachedFlags(folder,uids).keys != uids) throw ApiException(409,"邮件位置已变化，请重新确认")
            if (verifyOnly) return@withFolder emptySet()
            val sets = UIDSet.createUIDSets(uids.toLongArray())
            folder.doCommand { protocol ->
                protocol.simpleCommand("UID STORE ${UIDSet.toString(sets)} +FLAGS.SILENT (\\Deleted)",null)
                protocol.uidexpunge(sets)
                null
            }
            val remaining = readCachedFlags(folder,uids)
            selected.filterTo(mutableSetOf()) { it.uid !in remaining }
        }

    override fun permanentlyDelete(account: StoredAccount, locator: MessageLocator) =
        withFolder(account,locator.folder,true) { source,_ ->
            val folder = source as IMAPFolder
            val store = folder.store as IMAPStore
            if (trashDestination(selectableFolders(store))?.fullName != folder.fullName)
                throw ApiException(409,"只能永久删除原邮箱垃圾箱中的邮件，请刷新列表")
            if (!store.hasCapability("UIDPLUS") || !folder.permanentFlags.contains(Flags.Flag.DELETED))
                throw ApiException(422,"原邮箱不支持安全地永久删除单封邮件，请在原邮箱中操作")
            find(folder,locator)
            try {
                val stillPresent = folder.doCommand { protocol ->
                    // Use the validated UID for both commands so sequence shifts cannot change the target.
                    protocol.simpleCommand("UID STORE ${locator.uid} +FLAGS.SILENT (\\Deleted)",null)
                    protocol.uidexpunge(arrayOf(UIDSet(locator.uid,locator.uid)))
                    protocol.fetchSequenceNumbers(locator.uid,locator.uid).contains(locator.uid)
                }
                if (stillPresent == true)
                    throw ApiException(502,"原邮箱尚未确认永久删除，请刷新并检查原邮箱")
            } catch (_: MessagingException) {
                throw ApiException(502,"永久删除结果待确认，请刷新并检查原邮箱")
            }
        }
    override fun send(account: StoredAccount, input: SendInput, attachments: List<OutboundAttachment>): TransportSendResult = gmailRoute.operation(account) {
        val v = account.view
        policy.check(v.smtp)
        val session = session(v.smtp,v.authType,"smtp")
        val message = MimeMessage(session).apply {
            val identity = v.identities.first { it.email.equals(input.from,true) }
            setFrom(InternetAddress(identity.email,identity.name,"UTF-8"))
            setRecipients(Message.RecipientType.TO,input.to.map { InternetAddress(it,true) }.toTypedArray())
            setRecipients(Message.RecipientType.CC,input.cc.map { InternetAddress(it,true) }.toTypedArray())
            setRecipients(Message.RecipientType.BCC,input.bcc.map { InternetAddress(it,true) }.toTypedArray())
            setSubject(input.subject,"UTF-8")
            val safeBodyHtml = input.bodyHtml?.takeIf { it.isNotBlank() }?.let(::mailHtml)
            fun buildBodyAlternative(): MimeMultipart = MimeMultipart("alternative").apply {
                addBodyPart(MimeBodyPart().apply { setText(input.bodyText, "UTF-8") })
                addBodyPart(MimeBodyPart().apply { setContent(safeBodyHtml, "text/html; charset=UTF-8") })
            }
            if (attachments.isEmpty() && safeBodyHtml == null) {
                setText(input.bodyText,"UTF-8")
            } else if (attachments.isEmpty()) {
                setContent(buildBodyAlternative())
            } else {
                setContent(MimeMultipart("mixed").apply {
                    if (safeBodyHtml != null) {
                        addBodyPart(MimeBodyPart().apply { setContent(buildBodyAlternative()) })
                    } else {
                        addBodyPart(MimeBodyPart().apply { setText(input.bodyText,"UTF-8") })
                    }
                    attachments.forEach { file ->
                        addBodyPart(MimeBodyPart().apply {
                            dataHandler = DataHandler(ByteArrayDataSource(file.bytes,file.contentType))
                            fileName = file.name
                            disposition = Part.ATTACHMENT
                            // Preserve attachment bytes when SMTP normalizes line endings.
                            setHeader("Content-Transfer-Encoding","base64")
                        })
                    }
                })
            }
            sentDate = Date()
            setHeader("X-MailIsle-Request-ID",input.requestId)
            input.inReplyTo?.let { setHeader("In-Reply-To",it) }
            val references = (input.references + listOfNotNull(input.inReplyTo)).distinct().takeLast(20)
            if (references.isNotEmpty()) setHeader("References",MimeUtility.fold(12,references.joinToString(" ")))
            saveChanges()
        }
        val transport = session.getTransport("smtp")
        try {
            transport.connect(v.smtp.host,v.smtp.port,v.username,credential(account))
        } catch (e: ApiException) { runCatching { transport.close() }; throw e
        } catch (_: Exception) {
            runCatching { transport.close() }
            throw ApiException(422,"未能连接或登录发信服务器，邮件尚未提交")
        }
        try { transport.sendMessage(message,message.allRecipients) }
        catch (_: Exception) { throw ApiException(502,"发信结果待确认，请先检查原邮箱的已发送邮件，勿直接重复发送") }
        finally { runCatching { transport.close() } }
        val copied = if (!v.saveSentCopy) false else runCatching {
            withStore(account) { store ->
                val folders = store.defaultFolder.list("*")
                val sent = folders.firstOrNull(::sentFolder)
                if (sent == null) false else { message.setFlag(Flags.Flag.SEEN,true); sent.appendMessages(arrayOf(message)); true }
            }
        }.getOrDefault(false)
        TransportSendResult(message.messageID,copied)
    }
}

private val trashFolderNames = setOf("trash","deleted messages","deleted items","已删除","已删除邮件","废纸篓")
private val nonTrashRoles = setOf("\\inbox","\\all","\\archive","\\drafts","\\flagged","\\important","\\junk","\\sent")
private val archiveFolderNames = setOf("archive","archives","all mail","归档","已归档","所有邮件")
private val nonArchiveRoles = setOf("\\inbox","\\trash","\\drafts","\\junk","\\sent")
private val spamFolderNames = setOf("junk","spam","junk e-mail","junk email","bulk mail","垃圾邮件","广告邮件")
private val nonSpamRoles = setOf("\\inbox","\\all","\\archive","\\drafts","\\sent","\\trash")

internal fun moveMessageToTrash(source: IMAPFolder, target: Folder, message: Message, move: Boolean, uidPlus: Boolean) =
    moveMessageSafely(source, target, message, move, uidPlus, "垃圾箱")

internal fun moveMessageSafely(source: IMAPFolder, target: Folder, message: Message, move: Boolean, uidPlus: Boolean, targetLabel: String): org.eclipse.angus.mail.imap.AppendUID? {
    val selected=arrayOf(message)
    if (move) {
        if (uidPlus) return source.moveUIDMessages(selected,target)?.singleOrNull()
        source.moveMessages(selected,target)
        return null
    } else if (uidPlus) {
        // Verify the destination UID before touching the original, then expunge only this UID.
        val copied=source.copyUIDMessages(selected,target)
        if (copied == null || copied.size != 1 || copied[0] == null || copied[0].uid <= 0 || copied[0].uidvalidity <= 0)
            throw ApiException(502,"${targetLabel}副本未获确认，原邮件未移除，请检查原邮箱后重试")
        message.setFlag(Flags.Flag.DELETED,true)
        source.expunge(selected)
        return copied[0]
    } else {
        throw ApiException(422,"服务器未提供安全移动能力，请在原邮箱中操作")
    }
}

/** Bound expansion by the request size. Accept repeated pairs only if the result is a complete bijection. */
internal fun copyReceipts(replies: List<String>, selected: List<MessageLocator>, path: String): Map<Long,MessageLocator> {
    val match = replies.firstNotNullOfOrNull {
        Regex("""\[COPYUID (\d+) ([0-9,:]+) ([0-9,:]+)]""",RegexOption.IGNORE_CASE).find(it)
    } ?: return emptyMap()
    val validity = match.groupValues[1].toLongOrNull()?.takeIf { it in 1..4294967295L } ?: return emptyMap()
    fun expand(encoded: String): List<Long>? {
        val result = mutableListOf<Long>()
        for (part in encoded.split(',')) {
            val range = part.split(':')
            val a = range.first().toLongOrNull() ?: return null
            val b = range.last().toLongOrNull() ?: return null
            if (a !in 1..4294967295L || b !in a..4294967295L || range.size > 2 ||
                b-a+1 > selected.size*2-result.size) return null
            result.addAll(a..b)
        }
        return result
    }
    val source = expand(match.groupValues[2]) ?: return emptyMap()
    val dest = expand(match.groupValues[3]) ?: return emptyMap()
    if (source.size != dest.size || source.toSet() != selected.map { it.uid }.toSet()) return emptyMap()
    val pairs = source.zip(dest).distinct()
    if (pairs.size != selected.size || dest.distinct().size != selected.size) return emptyMap()
    return pairs.associate { (uid,to) -> uid to MessageLocator(selected.first().accountId,path,validity,to) }
}
