package ac.answer.mailisle

import com.fasterxml.jackson.annotation.JsonIgnore
import jakarta.annotation.PreDestroy
import org.springframework.beans.factory.ObjectProvider
import org.springframework.stereotype.Service
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.locks.ReentrantLock

private const val CONVERSATION_PREFETCH_BODIES = 16

data class CachedMail(val id: String, val conversationId: String, val summary: MessageSummary,
    val outgoing: Boolean, val participants: List<MailAddress>, val blindCopy: Boolean, val detail: MessageDetail? = null,
    @get:JsonIgnore val hasStoredDetail: Boolean = detail != null)
data class ConversationView(val id: String, val accountId: String, val accountName: String, val accountEmail: String,
    val participants: List<MailAddress>, val title: String, val lastSubject: String, val lastAt: Long,
    val unreadCount: Int, val messageCount: Int, val blindCopy: Boolean, val lastOutgoing: Boolean,
    val accountIds: List<String> = listOf(accountId), val legacyConversationIds: Map<String,List<String>> = emptyMap(),
    val category: String = ContactClassifier.PEOPLE,
    val snoozedUntil: Long? = null,
    val muted: Boolean = false, val archived: Boolean = false,
    val unreadByAccount: Map<String,Int> = emptyMap())

object ContactClassifier {
    const val PEOPLE = "PEOPLE"
    const val NOTIFICATIONS = "NOTIFICATIONS"

    private val automatedLocalTokens = setOf(
        "noreply", "no-reply", "no_reply", "donotreply", "do-not-reply", "do_not_reply",
        "mailer-daemon", "postmaster", "notifications", "notification", "notify",
        "newsletter", "newsletters", "digest", "updates", "update", "alerts", "alert",
        "billing", "receipt", "receipts", "invoice", "invoices", "verify", "verification",
        "security", "account", "accounts", "system", "automated", "auto", "bot", "daemon",
        "bounce", "bounces", "support", "helpdesk", "service", "services", "marketing",
        "promo", "promotions", "news", "events", "orders", "order", "shipping", "delivery",
        "calendar-notification", "feedback", "survey", "mailer", "subscriptions",
    )
    private val automatedSubdomains = setOf(
        "mail", "notify", "notifications", "news", "newsletter", "updates", "bounce", "bounces",
        "em", "email", "e", "send", "mg", "sg", "transactional", "alerts", "mailer", "post",
        "reply", "noreply",
    )
    private val automatedSubjectKeywords = listOf(
        "验证码", "校验码", "动态码", "一次性密码", "登录验证", "安全验证", "密码重置",
        "电子发票", "账单", "消费提醒", "订阅", "退订", "每周精选", "每日精选",
        "verification code", "security code", "one-time password", "otp", "confirm your email",
        "reset your password", "receipt for", "your invoice", "order confirmation",
        "weekly digest", "daily digest", "unsubscribe",
    )

    fun classify(email: String, subject: String = "", hasOutgoing: Boolean = false): String {
        if (hasOutgoing) return PEOPLE
        val normalized = email.trim().lowercase(java.util.Locale.ROOT)
        val at = normalized.indexOf('@')
        if (at > 0) {
            val local = normalized.substring(0, at)
            val domain = normalized.substring(at + 1)
            val baseLocal = local.substringBefore('+')
            if (baseLocal in automatedLocalTokens ||
                baseLocal.startsWith("noreply") ||
                baseLocal.startsWith("no-reply") ||
                baseLocal.startsWith("no_reply") ||
                baseLocal.startsWith("donotreply") ||
                baseLocal.startsWith("do-not-reply") ||
                baseLocal.endsWith("-bot") ||
                baseLocal.endsWith("_bot") ||
                local.startsWith("reply+") ||
                local.startsWith("notifications+")
            ) {
                return NOTIFICATIONS
            }
            val labels = domain.split('.')
            if (labels.size >= 3 && labels.first() in automatedSubdomains) {
                return NOTIFICATIONS
            }
        }
        val lowerSubject = subject.trim().lowercase(java.util.Locale.ROOT)
        if (lowerSubject.isNotEmpty() && automatedSubjectKeywords.any { lowerSubject.contains(it) }) {
            return NOTIFICATIONS
        }
        return PEOPLE
    }
}
data class ConversationSync(val failures: List<MailboxFailure>, val warnings: List<MailboxFailure>, val syncing: Boolean = false,
    val revision: Long? = null)
data class MarkReadInput(val accountId: String? = null)
data class MarkReadResult(val marked: Int, val remaining: Int, val failures: List<MailboxFailure>)

/** Legacy cache keys remain stable so old drafts and cached bodies are retained. */
object ConversationKeys {
    fun normalize(email: String): String = email.trim().lowercase(java.util.Locale.ROOT)
    fun contact(email: String): String = sha256("contact|" + normalize(email))
    /** Incoming mail belongs to its sender; outgoing mail appears under each actual recipient. */
    fun contacts(own: Set<String>, summary: MessageSummary): List<MailAddress> {
        if (!summary.outgoing) {
            val sender = summary.from
            val email = normalize(sender.email)
            if (email.isEmpty()) return emptyList()
            return listOf(if (email == sender.email) sender else sender.copy(email = email))
        }
        val recipients = (summary.to + summary.cc + summary.bcc).map { person ->
            val address = normalize(person.email)
            if (address == person.email) person else person.copy(email=address)
        }
        val source = normalize(summary.accountEmail)
        val people = recipients.filter { it.email != source && it.email !in own }.ifEmpty {
            recipients.ifEmpty { listOf(MailAddress("发给自己",source)) }
        }
        return people.filter { it.email.isNotEmpty() }.distinctBy(MailAddress::email)
    }

    /**
     * Every address [contacts] can return for this message, whatever the owner's own addresses are.
     * The contact index stores this superset, so account or alias changes never hide indexed mail.
     */
    fun candidates(summary: MessageSummary): Set<String> = candidateContacts(summary).mapTo(linkedSetOf()) { it.email }

    /** [candidates] with display names; [Candidate.accountAddress] marks the receiving account's own address. */
    fun candidateContacts(summary: MessageSummary): List<Candidate> {
        val source = normalize(summary.accountEmail)
        if (!summary.outgoing) {
            val email = normalize(summary.from.email)
            return if (email.isEmpty()) emptyList() else listOf(Candidate(email,summary.from.name,email == source))
        }
        val recipients = summary.to + summary.cc + summary.bcc
        if (recipients.isEmpty()) return if (source.isEmpty()) emptyList() else listOf(Candidate(source,"发给自己",true))
        return recipients.map { Candidate(normalize(it.email),it.name,normalize(it.email) == source) }
            .filter { it.email.isNotEmpty() }.distinctBy { it.email }
    }

    /** The exact [contacts] result rebuilt from indexed candidates, for the given own addresses. */
    fun contacts(own: Set<String>, outgoing: Boolean, candidates: List<Candidate>): List<Candidate> {
        if (!outgoing) return candidates
        return candidates.filter { !it.accountAddress && it.email !in own }.ifEmpty { candidates }
    }

    data class Candidate(val email: String, val name: String, val accountAddress: Boolean)

    fun participants(account: AccountView, summary: MessageSummary): List<MailAddress> {
        val own = (account.identities.map { it.email } + account.email).map { it.lowercase() }.toSet()
        val people = (listOf(summary.from) + summary.to + summary.cc + summary.bcc)
            .filter { it.email.isNotBlank() && it.email.lowercase() !in own }.distinctBy { it.email.lowercase() }
            .sortedBy { it.email.lowercase() }
        return people.ifEmpty { listOf(MailAddress("发给自己", account.email)) }
    }
    fun conversation(accountId: String, people: List<MailAddress>, blind: Boolean): String =
        sha256(accountId + "|" + (if (blind) "bcc|" else "") + people.map { it.email.lowercase() }.sorted().joinToString("|"))
}


@Service
class ConversationService(private val accounts: AccountRepository, private val gateways: GatewayRegistry,
    private val cache: MailCache, private val mail: MailService, private val mailboxLocks: MailboxLocks = MailboxLocks(),
    private val mailboxReads: MailboxReads = MailboxReads(),
    private val preferences: ConversationPreferenceRepository? = null,
    private val prewarmer: ObjectProvider<MailBodyPrewarmer>? = null) {
    private val syncLocks = ConcurrentHashMap<String,ReentrantLock>()
    private val syncWorkers = Executors.newFixedThreadPool(2)
    private val syncReports = ConcurrentHashMap<String,ConversationSync>()
    private val syncRevision = AtomicLong()

    internal data class InboxSync(val position: InboxPosition?)

    @PreDestroy
    fun stopSyncWorkers() { syncWorkers.shutdownNow() }

    fun syncStatus(ownerId: String): ConversationSync = syncReports[ownerId]
        ?: ConversationSync(emptyList(),emptyList(),revision=syncRevision.get())

    fun startSync(ownerId: String): ConversationSync = synchronized(syncReports) {
        val previous = syncReports[ownerId]
        if (previous?.syncing == true) return@synchronized previous
        val started = ConversationSync(emptyList(),emptyList(),syncing=true,revision=syncRevision.incrementAndGet())
        syncReports[ownerId] = started
        syncWorkers.execute {
            // A background job joins legacy syncs without launching duplicate provider work.
            val syncLock = syncLocks.computeIfAbsent(ownerId) { ReentrantLock() }
            syncLock.lock()
            try {
                val result = sync(ownerId) {
                    publishSyncProgress(ownerId)
                }
                syncReports[ownerId] = result.copy(revision=syncRevision.incrementAndGet())
            } catch (_: Exception) {
                syncReports[ownerId] = ConversationSync(
                    listOf(MailboxFailure("","同步","同步未完成，请重试")),emptyList(),revision=syncRevision.incrementAndGet())
            } finally { syncLock.unlock() }
        }
        started
    }

    fun sync(ownerId: String, onProgress: () -> Unit = {}): ConversationSync {
        val syncLock = syncLocks.computeIfAbsent(ownerId) { ReentrantLock() }
        if (!syncLock.tryLock()) return ConversationSync(emptyList(),emptyList(),syncing=true)
        try {
            val reports = mailboxReads.read(accounts.list(ownerId)) { syncAccount(ownerId,it,onProgress) }
            return ConversationSync(reports.flatMap { it.failures },reports.flatMap { it.warnings })
        } finally { syncLock.unlock() }
    }

    private fun publishSyncProgress(ownerId: String) {
        syncReports.computeIfPresent(ownerId) { _,report ->
            if (report.syncing) report.copy(revision=syncRevision.incrementAndGet()) else report
        }
    }

    internal fun syncInbox(ownerId: String, accountId: String, updatedAt: Long, position: InboxPosition?,
        reconcileFlags: Boolean): InboxSync? = mailboxLocks.tryWithAccount(accountId) {
        val account = accounts.get(ownerId,accountId)
        if (account.view.updatedAt != updatedAt) return@tryWithAccount InboxSync(null)
        val gateway = gateways.forAccount(account)
        if (account.view.protocol == MailProtocol.JMAP) {
            syncSnapshot(account) { publishSyncProgress(ownerId) }
            return@tryWithAccount InboxSync(null)
        }
        val next = gateway.inboxChanges(account,position ?: cache.locations.position(account)) { messages ->
            if (messages.isNotEmpty()) {
                cache.upsertSummaries(account,messages,notifyNewMail=true)
                publishSyncProgress(ownerId)
                runCatching { prewarmer?.ifAvailable?.enqueue(ownerId,accountId) }
            }
        }
        if (next != null) cache.locations.save(account,FolderCheckpoint("INBOX",next))
        // A flag change or expunge needs the normal reconciliation for this mailbox.
        if (reconcileFlags) syncSnapshot(account) { publishSyncProgress(ownerId) }
        InboxSync(next)
    }

    private fun syncAccount(ownerId: String, account: AccountView, onProgress: () -> Unit): ConversationSync = try {
        mailboxLocks.withAccount(account.id) {
            syncSnapshot(accounts.get(ownerId,account.id),onProgress)
        }
    } catch (e: ApiException) {
        ConversationSync(listOf(MailboxFailure(account.id,account.name,e.message)),emptyList())
    }

    private fun syncSnapshot(account: StoredAccount, onProgress: () -> Unit): ConversationSync {
        val gateway = gateways.forAccount(account)
        val warnings = mutableListOf<MailboxFailure>()
        repeat(20) {
            val snapshot = gateway.syncPage(account,100) { messages ->
                cache.upsertSummaries(account,messages,notifyNewMail=true)
                onProgress()
            }
            if (snapshot.positionsOnly) cache.detach(account.ownerId,account.view.id,snapshot.missingLocators)
            else cache.removeMissing(account.ownerId,account.view.id,snapshot.missingLocators)
            snapshot.checkpoints.forEach { cache.locations.save(account,it) }
            warnings.addAll(snapshot.warnings.map { MailboxFailure(account.view.id,account.view.name,it) })
            if (!snapshot.more) {
                runCatching { prewarmer?.ifAvailable?.enqueue(account.ownerId,account.view.id) }
                return ConversationSync(emptyList(),warnings)
            }
        }
        runCatching { prewarmer?.ifAvailable?.enqueue(account.ownerId,account.view.id) }
        return ConversationSync(emptyList(),warnings + MailboxFailure(account.view.id,account.view.name,"变更较多，将在下轮继续同步"))
    }

    private fun ownAddresses(ownerId: String): Set<String> =
        accounts.addresses(ownerId).map(ConversationKeys::normalize).toSet()
    private fun project(entry: CachedMail, own: Set<String>, contactId: String?,
        contactIds: MutableMap<String,String>? = null, keyword: String? = null): CachedMail? {
        if (entry.summary.hiddenFromContacts) return null
        val contacts = ConversationKeys.contacts(own,entry.summary)
        fun keyFor(person: MailAddress) = contactIds?.getOrPut(person.email) { ConversationKeys.contact(person.email) }
            ?: ConversationKeys.contact(person.email)
        val person = if (contactId != null) {
            contacts.firstOrNull { keyFor(it) == contactId }
        } else {
            keyword?.let { value ->
                contacts.firstOrNull { it.email.contains(value,true) || it.name.contains(value,true) }
            } ?: contacts.firstOrNull()
        } ?: return null
        return entry.copy(conversationId=contactId ?: keyFor(person),participants=listOf(person),
            blindCopy=entry.outgoing && entry.summary.bcc.any { ConversationKeys.normalize(it.email) == person.email })
    }
    fun list(ownerId: String, only: Set<String>? = null, allowedAccountIds: Set<String>? = null): List<ConversationView> {
        val own by lazy(LazyThreadSafetyMode.NONE) { ownAddresses(ownerId) }
        val contacts = linkedMapOf<String,ContactPreview>()
        // Read narrow index rows for all cached mail, so contacts older than the recent window still appear.
        cache.forEachContactGroup(ownerId,only) { entry ->
            if (entry.inTrash) return@forEachContactGroup
            if (allowedAccountIds != null && entry.accountId !in allowedAccountIds) return@forEachContactGroup
            for (person in ConversationKeys.contacts(if (entry.outgoing) own else emptySet(),entry.outgoing,entry.candidates)) {
                if (only != null && ConversationKeys.contact(person.email) !in only) continue
                contacts.getOrPut(person.email) { ContactPreview() }.add(entry,MailAddress(person.name,person.email))
            }
        }
        val summaries = cache.summaries(ownerId,contacts.values.flatMap { it.summaryIds() })
        val prefs = preferences?.forOwner(ownerId).orEmpty()
        return contacts.values.mapNotNull { preview ->
            val base = preview.view(summaries) ?: return@mapNotNull null
            val pref = prefs[base.id]
            if (pref == null) base else base.copy(snoozedUntil = pref.snoozedUntil, muted = pref.muted, archived = pref.archived)
        }.sortedByDescending { it.lastAt }
    }

    fun setArchived(ownerId: String, conversationId: String, archived: Boolean) {
        val repo = preferences ?: throw ApiException(501,"会话归档尚未启用")
        if (cache.collectContact(ownerId,conversationId,1) { it }.isEmpty()) throw ApiException(404,"会话不存在")
        repo.setArchived(ownerId,conversationId,archived)
    }

    fun setSnooze(ownerId: String, conversationId: String, until: Long?) {
        val repo = preferences ?: throw ApiException(501, "稍后处理功能尚未启用")
        repo.setSnooze(ownerId, conversationId, until)
    }

    fun setMuted(ownerId: String, conversationId: String, muted: Boolean) {
        val repo = preferences ?: throw ApiException(501, "静音功能尚未启用")
        repo.setMuted(ownerId, conversationId, muted)
    }

    private fun normalizeSubjectKey(subject: String?): String =
        subject.orEmpty().trim()
            .replace(Regex("^((re|fwd?|fw|回复|转发)\\s*[:：]\\s*)+", RegexOption.IGNORE_CASE), "")
            .trim()
            .lowercase(java.util.Locale.ROOT)

    fun contactHistory(
        ownerId: String,
        email: String,
        subject: String? = null,
        limit: Int = 50,
        allowedAccountIds: Set<String>? = null,
    ): ContactHistoryResponse {
        val normalized = ConversationKeys.normalize(email)
        if (normalized.isEmpty() || !normalized.contains("@")) {
            throw ApiException(400, "请输入有效的联系人邮箱地址")
        }
        val capped = limit.coerceIn(1, 100)
        val contactId = ConversationKeys.contact(normalized)
        val own = ownAddresses(ownerId)
        val subjectKey = normalizeSubjectKey(subject)
        val fetchLimit = if (allowedAccountIds != null) (capped * 4).coerceAtMost(200) else capped
        val entries = cache.collectContact(ownerId, contactId, fetchLimit) { entry ->
            project(entry, own, contactId)
        }.filter { allowedAccountIds == null || it.summary.accountId in allowedAccountIds }.take(capped)
        val items = entries.map { entry ->
            val matchedSubject = subjectKey.isNotEmpty() && normalizeSubjectKey(entry.summary.subject) == subjectKey
            ContactHistoryItem(
                id = entry.id,
                summary = entry.summary,
                outgoing = entry.outgoing,
                sameSubject = matchedSubject
            )
        }
        val accountIds = items.map { it.summary.accountId }.distinct()
        return ContactHistoryResponse(
            email = normalized,
            conversationId = contactId,
            totalCount = items.size,
            entries = items,
            accountIds = accountIds
        )
    }

    fun contacts(ownerId: String, query: String? = null, limit: Int = 20): List<ContactSuggestion> {
        val capped = limit.coerceIn(1, 50)
        val filter = query?.trim()?.lowercase(java.util.Locale.ROOT).orEmpty()
        val own by lazy(LazyThreadSafetyMode.NONE) { ownAddresses(ownerId) }
        val map = linkedMapOf<String, ContactPreview>()
        cache.forEachContactGroup(ownerId) { entry ->
            if (entry.inTrash) return@forEachContactGroup
            for (person in ConversationKeys.contacts(if (entry.outgoing) own else emptySet(), entry.outgoing, entry.candidates)) {
                map.getOrPut(person.email) { ContactPreview() }.add(entry, MailAddress(person.name, person.email))
            }
        }
        return map.values
            .map { it.suggestion() }
            .filter { item ->
                filter.isEmpty() ||
                    item.email.lowercase(java.util.Locale.ROOT).contains(filter) ||
                    item.name.lowercase(java.util.Locale.ROOT).contains(filter)
            }
            .sortedWith(
                compareByDescending<ContactSuggestion> { it.category == ContactClassifier.PEOPLE }
                    .thenByDescending { it.messageCount }
                    .thenByDescending { it.lastAt }
            )
            .take(capped)
    }

    private class ContactPreview {
        private var latest: MailCache.ContactGroup? = null
        private var latestPerson: MailAddress? = null
        private var namedPerson: MailAddress? = null
        private var latestIncoming: MailCache.ContactGroup? = null
        private var unreadCount = 0
        private val unreadByAccount = mutableMapOf<String,Int>()
        private var messageCount = 0
        private var hasOutgoing = false
        private var legacyIds: MutableMap<String,MutableSet<String>>? = null

        fun add(entry: MailCache.ContactGroup, person: MailAddress) {
            val newest = latest
            if (newest == null || entry.receivedAt > newest.receivedAt) {
                latest = entry
                latestPerson = person
            }
            if (namedPerson == null && person.name.isNotBlank()) namedPerson = person
            if (entry.outgoing) {
                hasOutgoing = true
            } else {
                val incoming = latestIncoming
                if (incoming == null || entry.receivedAt > incoming.receivedAt) latestIncoming = entry
                if (entry.unread) {
                    unreadCount++
                    unreadByAccount.merge(entry.accountId,1,Int::plus)
                }
            }
            messageCount++
            // One account and legacy ID can be read directly from the latest entry.
            if (legacyIds == null && newest != null &&
                (newest.accountId != entry.accountId || newest.conversationId != entry.conversationId)) {
                legacyIds = linkedMapOf(newest.accountId to linkedSetOf(newest.conversationId))
            }
            legacyIds?.getOrPut(entry.accountId) { linkedSetOf() }?.add(entry.conversationId)
        }

        fun summaryIds(): List<String> = listOfNotNull(latest?.cacheId,latestIncoming?.cacheId)

        fun suggestion(): ContactSuggestion {
            val newest = checkNotNull(latest)
            val person = namedPerson ?: checkNotNull(latestPerson)
            val category = ContactClassifier.classify(person.email, "", hasOutgoing)
            return ContactSuggestion(person.email, person.name, newest.receivedAt, messageCount, category)
        }

        fun view(summaries: Map<String,MessageSummary>): ConversationView? {
            val newest = checkNotNull(latest)
            // A row removed between the index scan and the summary read drops out until the next list.
            val newestSummary = summaries[newest.cacheId] ?: return null
            val preferred = latestIncoming?.let { summaries[it.cacheId] ?: return null } ?: newestSummary
            val person = namedPerson ?: checkNotNull(latestPerson)
            val ids = legacyIds
            val category = ContactClassifier.classify(person.email, newestSummary.subject, hasOutgoing)
            return ConversationView(ConversationKeys.contact(person.email),preferred.accountId,preferred.accountName,
                preferred.accountEmail,listOf(person),person.name.ifBlank { person.email },newestSummary.subject,
                newest.receivedAt,unreadCount,messageCount,false,newest.outgoing,
                ids?.keys?.toList() ?: listOf(newest.accountId),
                ids?.mapValues { (_,values) -> values.toList() }
                    ?: mapOf(newest.accountId to listOf(newest.conversationId)),
                category,unreadByAccount=unreadByAccount)
        }
    }

    fun messages(ownerId: String, conversationId: String): List<CachedMail> =
        timeline(ownerId,conversationId,100,paginated=false).entries

    fun timeline(ownerId: String, conversationId: String, limit: Int, unreadOnly: Boolean = false,
        before: TimelineCursor? = null, sentAccount: String? = null, sentMessageId: String? = null,
        replyAccount: String? = null, paginated: Boolean = true): ConversationTimeline {
        val own by lazy(LazyThreadSafetyMode.NONE) { ownAddresses(ownerId) }
        val contactIds = HashMap<String,String>()
        // The contact index reaches this contact's mail beyond the recent-cache window.
        fun match(entry: CachedMail): CachedMail? {
            val addresses = if (entry.summary.outgoing && !entry.summary.hiddenFromContacts) own else emptySet()
            return project(entry,addresses,conversationId,contactIds)
        }
        val fetched = cache.collectContact(ownerId,conversationId,if (paginated) limit + 1 else limit,unreadOnly,before,match=::match)
        val page = fetched.take(limit)
        val next = if (fetched.size > limit) page.last().let { TimelineCursor(it.summary.receivedAt,it.id) } else null
        val sent = if (sentAccount != null && sentMessageId != null) try {
            member(ownerId,conversationId,sha256("$sentAccount|$sentMessageId")).takeIf { it.outgoing }
        } catch (error: ApiException) {
            if (error.status == 404) null else throw error
        } else null
        val messages = page.asReversed() + listOfNotNull(sent)
        val details = cache.prefetchDetails(ownerId,messages.takeLast(CONVERSATION_PREFETCH_BODIES).map { it.id })
        val entries = messages.map { entry ->
            val detail = details[entry.id] ?: return@map entry
            entry.copy(detail=detail.copy(summary=entry.summary,messageId=entry.summary.messageId))
        }
        val replyTo = replyAccount?.let {
            cache.collectContact(ownerId,conversationId,1,accountId=it,match=::match).firstOrNull()?.summary?.messageId
        }
        return ConversationTimeline(entries,next,replyTo)
    }
    fun history(ownerId: String, input: HistoryQuery): HistoryResult {
        val query = input.copy(keyword=input.keyword.trim(),contact=input.contact?.let(ConversationKeys::normalize))
        if (query.keyword.length > 200 || query.keyword.any(Char::isISOControl) ||
            (query.contact == null && query.keyword.isEmpty()) ||
            (query.contact != null && (query.keyword.isNotEmpty() || query.attachmentName)) ||
            query.since?.let { it !in 0..253402300799000L || (query.before != null && it >= query.before) } == true ||
            query.before?.let { it !in 1..253402300799000L } == true ||
            query.cursor.keys.any { it !in setOf("inbox","sent") } || query.cursor.values.any { it.length > 512 || it.any(Char::isISOControl) })
            throw ApiException(400,"历史搜索条件无效")
        val contactId = query.contact?.let { ConversationKeys.contact(validAddress(it)) }
        val (batch,stored) = mailboxLocks.withAccount(query.accountId) {
            val account = accounts.get(ownerId,query.accountId)
            val batch = gateways.forAccount(account).history(account,query)
            val stored = buildList<CachedMail> {
                cache.upsertSummaries(account,batch.messages.filter(query::matches)) { add(it) }
            }
            batch to stored
        }
        val own by lazy(LazyThreadSafetyMode.NONE) { ownAddresses(ownerId) }
        val contactIds = HashMap<String,String>()
        val matches = stored.mapNotNull { entry ->
            project(entry,if (entry.summary.outgoing) own else emptySet(),contactId,contactIds,keyword=query.keyword)
        }.distinctBy { it.id }.sortedByDescending { it.summary.receivedAt }
        return HistoryResult(matches,batch.cursor,batch.cursor.values.any(String::isNotEmpty),batch.warnings)
    }
    private fun member(ownerId: String, conversationId: String, id: String, includeDetail: Boolean = false): CachedMail {
        val entry = cache.get(ownerId,id,includeDetail,includeParticipantMetadata=false)
        val own = if (entry.summary.outgoing) ownAddresses(ownerId) else emptySet()
        return project(entry,own,conversationId)
            ?: throw ApiException(404,"消息不属于此联系人或已移入垃圾箱")
    }
    fun starred(ownerId: String, conversationId: String, id: String, value: Boolean): MessageSummary {
        val initial=member(ownerId,conversationId,id)
        return mailboxLocks.withAccount(initial.summary.accountId) {
            val entry=member(ownerId,conversationId,id)
            mail.starred(ownerId,entry.summary.id,value)
            cache.flags(ownerId,id,starred=value)
        }
    }
    fun trash(ownerId: String, conversationId: String, id: String): MoveReceipt {
        val initial=member(ownerId,conversationId,id)
        return mailboxLocks.withAccount(initial.summary.accountId) {
            val entry=member(ownerId,conversationId,id)
            mail.trash(ownerId,entry.summary.id)
        }
    }
    fun archive(ownerId: String, conversationId: String, id: String): MoveReceipt {
        val initial=member(ownerId,conversationId,id)
        return mailboxLocks.withAccount(initial.summary.accountId) {
            val entry=member(ownerId,conversationId,id)
            mail.archive(ownerId,entry.summary.id)
        }
    }
    fun markSpam(ownerId: String, conversationId: String, id: String): MoveReceipt {
        val initial=member(ownerId,conversationId,id)
        return mailboxLocks.withAccount(initial.summary.accountId) {
            val entry=member(ownerId,conversationId,id)
            mail.markSpam(ownerId,entry.summary.id)
        }
    }
    fun move(ownerId: String, conversationId: String, id: String, targetFolder: String): MoveReceipt {
        val initial=member(ownerId,conversationId,id)
        return mailboxLocks.withAccount(initial.summary.accountId) {
            val entry=member(ownerId,conversationId,id)
            mail.move(ownerId,entry.summary.id,targetFolder)
        }
    }
    private fun availableDetail(entry: CachedMail) =
        entry.detail?.takeIf { entry.outgoing || it.contentVersion >= MAIL_CONTENT_VERSION }

    private fun discardMissing(ownerId: String, entry: CachedMail): Nothing {
        cache.removeMissing(ownerId,entry)
        throw ApiException(410,"邮件位置已失效，旧缓存已清理")
    }

    fun markRead(ownerId: String, conversationId: String, id: String) {
        val initial = member(ownerId,conversationId,id)
        if (!initial.summary.unread || initial.outgoing) return
        mailboxLocks.withAccount(initial.summary.accountId) {
            val entry = member(ownerId,conversationId,id)
            if (!entry.summary.unread || entry.outgoing) return@withAccount
            try {
                mail.seen(ownerId,entry.summary.id,true)
                cache.flags(ownerId,id,unread=false)
            } catch (_: RemoteMessageMissing) {
                discardMissing(ownerId,entry)
            }
        }
    }

    fun markAllRead(ownerId: String, accountId: String?, conversationId: String? = null): MarkReadResult {
        val selected = accounts.list(ownerId).filter { accountId == null || it.id == accountId }
        if (accountId != null && selected.isEmpty()) throw ApiException(404,"邮箱不存在")
        fun unread(entry: CachedMail) = entry.summary.unread && !entry.outgoing && !entry.summary.hiddenFromContacts &&
            "inbox" in entry.summary.locations().values && !entry.summary.id.startsWith("pending:") && entry.summary.from.email.isNotBlank() &&
            (conversationId == null || project(entry,emptySet(),conversationId) != null)
        val candidates = (if (conversationId == null)
            cache.collectRecent(ownerId,5000,includeParticipantMetadata=false) { it.takeIf(::unread) }
        else cache.collectContact(ownerId,conversationId,5000) { it.takeIf(::unread) })
            .groupBy { it.summary.accountId }
        val results = mailboxReads.interactive(selected.filter { it.id in candidates }) { view ->
            mailboxLocks.withAccount(view.id) {
                val original = candidates.getValue(view.id).associateBy { it.id }
                var marked = 0
                var remaining = original.size
                val pending = mutableMapOf<MessageLocator,MutableList<CachedMail>>()
                var failure: MailboxFailure? = null
                try {
                    val account = accounts.get(ownerId,view.id)
                    val current = cache.readCandidates(ownerId,view.id,original.keys.toList()).filter {
                        unread(it) && it.summary.id == original.getValue(it.id).summary.id
                    }
                    remaining = current.size
                    for (entry in current) {
                        val locator = mail.locator(entry.summary.id)
                        if (locator.accountId == view.id) pending.getOrPut(locator) { mutableListOf() }.add(entry)
                    }
                    if (pending.isNotEmpty()) gateways.forAccount(account).markRead(account,pending.keys.toList()) { batch ->
                        val confirmed = batch.marked.flatMap { pending[it].orEmpty() }
                        cache.markRead(ownerId,confirmed)
                        marked += confirmed.size
                        batch.marked.forEach(pending::remove)
                        val missing = batch.missing.flatMap { pending.remove(it).orEmpty() }
                        missing.forEach { cache.removeMissing(ownerId,it) }
                        remaining -= confirmed.size + missing.size
                    }
                } catch (e: ApiException) {
                    failure = MailboxFailure(view.id,view.name,e.message)
                }
                MarkReadResult(marked,remaining,listOfNotNull(failure))
            }
        }
        return MarkReadResult(results.sumOf { it.marked },results.sumOf { it.remaining },results.flatMap { it.failures })
    }

    fun detail(ownerId: String, conversationId: String, id: String, markSeen: Boolean = true): MessageDetail {
        val initial=member(ownerId,conversationId,id,includeDetail=!markSeen)
        if (initial.summary.id.startsWith("pending:")) return cache.pendingDetail(ownerId,initial.summary.id)
        // A cached read needs no mailbox lock unless it must confirm Seen.
        if (!markSeen) {
            availableDetail(initial)?.let { return it }
            val result = try {
                // Reading a body does not need to wait for an unrelated mailbox snapshot.
                mail.detail(ownerId,initial.summary.id)
            } catch (_: RemoteMessageMissing) {
                discardMissing(ownerId,initial)
            } catch (error: Exception) {
                initial.detail ?: throw error
            }
            val current = member(ownerId,conversationId,id)
            if (current.summary.id != initial.summary.id)
                throw ApiException(409,"邮件位置已变化，请刷新后重试")
            val detail = result.copy(summary=current.summary,messageId=current.summary.messageId)
            cache.cacheDetail(ownerId,id,detail,updateSummary=false)
            return detail
        } else if (!initial.summary.unread && initial.hasStoredDetail) {
            val current = member(ownerId,conversationId,id,includeDetail=true)
            if (!current.summary.unread) availableDetail(current)?.let { return it }
        }
        // Keep a snapshot fetched before Seen from restoring the old unread flag.
        return mailboxLocks.withAccount(initial.summary.accountId) {
            val entry=member(ownerId,conversationId,id,includeDetail=true)
            val cached = availableDetail(entry)
            if (cached != null && (!markSeen || !entry.summary.unread)) return@withAccount cached
            try {
                // Return stored outgoing bodies even before the provider exposes its Sent copy.
                val result = cached
                    ?: try { mail.detail(ownerId,entry.summary.id) }
                    catch (error: RemoteMessageMissing) { throw error }
                    catch (error: Exception) { entry.detail ?: throw error }
                if (markSeen && entry.summary.unread && !entry.outgoing) mail.seen(ownerId,entry.summary.id,true)
                // Cached bodies are returned with flags from the stored summary.
                val summary = if (cached != null) cache.flags(ownerId,id,unread=false)
                    else entry.summary.copy(unread=!markSeen && entry.summary.unread)
                val detail = result.copy(summary=summary,messageId=summary.messageId)
                if (cached == null) cache.cacheDetail(ownerId,id,detail,updateSummary=markSeen)
                detail
            } catch (_: RemoteMessageMissing) {
                discardMissing(ownerId,entry)
            }
        }
    }
}
