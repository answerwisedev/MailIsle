package ac.answer.mailisle

import jakarta.annotation.PreDestroy
import org.springframework.stereotype.Component
import java.net.URI
import java.util.concurrent.CompletableFuture
import java.util.concurrent.Executors

/** Shared transport boundary for IMAP/SMTP and JMAP. */
interface MailGateway {
    val protocol: MailProtocol
    fun check(account: StoredAccount)
    fun folders(account: StoredAccount): List<FolderView>
    fun createFolder(account: StoredAccount, name: String): FolderView {
        throw ApiException(501,"此协议暂不支持新建文件夹")
    }
    fun deleteFolder(account: StoredAccount, path: String) {
        throw ApiException(501,"此协议暂不支持删除文件夹")
    }
    fun messages(account: StoredAccount, folder: String, limit: Int): List<MessageSummary>
    fun folderPage(account: StoredAccount, folder: String, limit: Int): MailboxSnapshot =
        MailboxSnapshot(messages(account,folder,limit))
    fun history(account: StoredAccount, query: HistoryQuery): HistoryBatch =
        throw ApiException(501,"此协议暂不支持历史邮件")
    fun detail(account: StoredAccount, locator: MessageLocator): MessageDetail
    fun rawMessage(account: StoredAccount, locator: MessageLocator): AttachmentDownload {
        throw ApiException(501,"此协议暂不支持导出原始邮件")
    }
    fun attachment(account: StoredAccount, locator: MessageLocator, part: String): AttachmentDownload
    fun setSeen(account: StoredAccount, locator: MessageLocator, seen: Boolean)
    fun markRead(account: StoredAccount, locators: List<MessageLocator>, report: (SeenBatch) -> Unit) {
        for (locator in locators) {
            val result = try {
                setSeen(account,locator,true)
                SeenBatch(marked=listOf(locator))
            } catch (_: RemoteMessageMissing) {
                SeenBatch(missing=listOf(locator))
            }
            report(result)
        }
    }
    fun setStarred(account: StoredAccount, locator: MessageLocator, starred: Boolean) {
        throw ApiException(501,"此协议暂不支持星标收藏")
    }
    fun trash(account: StoredAccount, locator: MessageLocator) {
        throw ApiException(501,"此协议暂不支持移入垃圾箱")
    }
    fun archive(account: StoredAccount, locator: MessageLocator) {
        throw ApiException(501,"此协议暂不支持归档邮件")
    }
    fun markSpam(account: StoredAccount, locator: MessageLocator) {
        throw ApiException(501,"此协议暂不支持标记垃圾邮件")
    }
    fun move(account: StoredAccount, locator: MessageLocator, targetFolder: String) {
        throw ApiException(501,"此协议暂不支持移动文件夹")
    }
    fun relocate(account: StoredAccount, locator: MessageLocator, action: BatchMailAction, target: String?): MailMove {
        when (action) {
            BatchMailAction.ARCHIVE -> archive(account,locator)
            BatchMailAction.TRASH -> trash(account,locator)
            BatchMailAction.SPAM -> markSpam(account,locator)
            BatchMailAction.MOVE -> move(account,locator,requireNotNull(target))
            else -> error("Not a move")
        }
        val role = when (action) {
            BatchMailAction.TRASH -> "trash"
            BatchMailAction.SPAM -> "junk"
            BatchMailAction.ARCHIVE -> "archive"
            else -> "custom"
        }
        return MailMove(null,target ?: role,mapOf((target ?: role) to role))
    }
    fun batch(account: StoredAccount, locators: List<MessageLocator>, action: BatchMailAction,
              target: String?): Map<MessageLocator,MailOutcome> = locators.associateWith { locator ->
        try {
            if (action == BatchMailAction.MARK_READ || action == BatchMailAction.MARK_UNREAD) {
                setSeen(account,locator,action == BatchMailAction.MARK_READ)
                MailOutcome()
            } else MailOutcome(relocate(account,locator,action,target))
        } catch (error: ApiException) { MailOutcome(error=error.message) }
    }
    fun restore(account: StoredAccount, locator: MessageLocator, expected: Map<String,String>,
                previous: Map<String,String>): MailMove =
        relocate(account,locator,BatchMailAction.MOVE,previous.keys.single())

    fun trashSnapshot(account: StoredAccount): TrashSnapshot =
        throw ApiException(422,"此协议不支持安全地清空垃圾箱")

    /** Validate the whole selection before writing. Repeat all checks on the connection performing deletion. */
    fun deleteTrash(account: StoredAccount, selected: List<MessageLocator>, verifyOnly: Boolean): Set<MessageLocator> =
        throw ApiException(422,"此协议不支持安全地批量永久删除")

    fun permanentlyDelete(account: StoredAccount, locator: MessageLocator) {
        throw ApiException(501,"此协议暂不支持永久删除")
    }
    fun send(account: StoredAccount, input: SendInput, attachments: List<OutboundAttachment> = emptyList()): TransportSendResult
    fun snapshot(account: StoredAccount, limit: Int): MailboxSnapshot =
        MailboxSnapshot(messages(account, "INBOX", limit), listOf("尚未同步此账户的已发送文件夹"))
    fun snapshot(account: StoredAccount, limit: Int, publish: (List<MessageSummary>) -> Unit): MailboxSnapshot =
        snapshot(account,limit).also { publish(it.messages) }
    fun syncPage(account: StoredAccount, limit: Int, publish: (List<MessageSummary>) -> Unit): MailboxSnapshot =
        snapshot(account,limit,publish)
    fun inboxChanges(account: StoredAccount, position: InboxPosition?, publish: (List<MessageSummary>) -> Unit): InboxPosition? = null
}

data class MailMove(val locator: MessageLocator?, val folder: String, val roles: Map<String,String>,
    val previous: Map<String,String>? = null)
data class MailOutcome(val move: MailMove? = null, val error: String? = null)

data class InboxPosition(val uidValidity: Long, val nextUid: Long)

data class SeenBatch(val marked: List<MessageLocator> = emptyList(), val missing: List<MessageLocator> = emptyList())

data class MailboxSnapshot(val messages: List<MessageSummary>, val warnings: List<String> = emptyList(),
    val missingLocators: Set<String> = emptySet(),
    val checkpoints: List<FolderCheckpoint> = emptyList(), val positionsOnly: Boolean = false, val more: Boolean = false)

@Component
class GatewayRegistry(gateways: List<MailGateway>) {
    private val adapters = gateways.associateBy { it.protocol }
    fun protocols(): List<String> = adapters.keys.map { it.name }.sorted()
    fun forAccount(account: StoredAccount): MailGateway = adapters[account.view.protocol]
        ?: throw ApiException(501, "该邮件协议尚未启用")
}

/** Bound aggregate reads while leaving one-account requests on their existing path. */
@Component
class MailboxReads {
    private val workers = Executors.newFixedThreadPool(2)
    private val interactiveWorkers = Executors.newFixedThreadPool(2)
    private val pending = mutableMapOf<String,CompletableFuture<*>>()

    @PreDestroy
    fun close() { workers.shutdown(); interactiveWorkers.shutdown() }

    fun <T> read(accounts: List<AccountView>, action: (AccountView) -> T): List<T> {
        if (accounts.size < 2) return accounts.map(action)
        val tasks = accounts.map { account -> submit(account,action) }
        CompletableFuture.allOf(*tasks.toTypedArray()).join()
        return tasks.map { it.join() }
    }

    /** A user action must not join the chain of every mailbox in an ongoing background sync. */
    fun <T> interactive(accounts: List<AccountView>, action: (AccountView) -> T): List<T> {
        if (accounts.size < 2) return accounts.map(action)
        val tasks=accounts.map { account -> CompletableFuture.supplyAsync({ action(account) },interactiveWorkers) }
        CompletableFuture.allOf(*tasks.toTypedArray()).join()
        return tasks.map { it.join() }
    }

    private fun <T> submit(account: AccountView, action: (AccountView) -> T): CompletableFuture<T> =
        synchronized(pending) {
            val route = route(account)
            val previous = pending[route] ?: CompletableFuture.completedFuture(Unit)
            val task = previous.handleAsync({ _,_ -> action(account) },workers)
            pending[route] = task
            task.whenComplete { _,_ ->
                synchronized(pending) {
                    if (pending[route] === task) pending.remove(route)
                }
            }
            task
        }

    private fun route(account: AccountView): String {
        if (account.protocol == MailProtocol.JMAP) {
            return account.jmapUrl?.let { runCatching { URI(it).host }.getOrNull() }?.lowercase() ?: account.imap.host
        }
        return if (isGmailMailEndpoint(account.imap) || isGmailMailEndpoint(account.smtp)) "imap.gmail.com"
            else account.imap.host.lowercase()
    }
}

/** Serialize remote snapshots and mutations for one mailbox, including their cache writes. */
@Component
class MailboxLocks {
    private val locks = java.util.concurrent.ConcurrentHashMap<String,java.util.concurrent.locks.ReentrantLock>()
    fun <T> withAccount(accountId: String, block: () -> T): T {
        val lock=locks.computeIfAbsent(accountId) { java.util.concurrent.locks.ReentrantLock() }
        lock.lock()
        try { return block() } finally { lock.unlock() }
    }

    fun <T : Any> tryWithAccount(accountId: String, block: () -> T): T? {
        val lock = locks.computeIfAbsent(accountId) { java.util.concurrent.locks.ReentrantLock() }
        if (!lock.tryLock()) return null
        try { return block() } finally { lock.unlock() }
    }
}
