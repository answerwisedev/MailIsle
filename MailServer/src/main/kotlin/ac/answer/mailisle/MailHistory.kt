package ac.answer.mailisle

data class HistoryQuery(
    val accountId: String,
    val keyword: String = "",
    val attachmentName: Boolean = false,
    val contact: String? = null,
    val since: Long? = null,
    val before: Long? = null,
    val cursor: Map<String,String> = emptyMap(),
) {
    internal fun matches(summary: MessageSummary): Boolean {
        if (summary.inTrash || since?.let { summary.receivedAt < it } == true ||
            before?.let { summary.receivedAt >= it } == true) return false
        if (contact != null) return true // Use the same contact projection as the conversation itself.
        if (attachmentName) return summary.attachmentNames.orEmpty().any { it.contains(keyword,true) }
        fun matchesAddress(address: MailAddress) =
            address.name.contains(keyword,true) || address.email.contains(keyword,true)
        return summary.subject.contains(keyword,true) || matchesAddress(summary.from) ||
            summary.to.any(::matchesAddress) || summary.cc.any(::matchesAddress) || summary.bcc.any(::matchesAddress)
    }
}

internal const val HISTORY_PAGE_SIZE = 25
data class HistoryBatch(val messages: List<MessageSummary>, val cursor: Map<String,String>, val warnings: List<String> = emptyList())
data class HistoryResult(val messages: List<CachedMail>, val cursor: Map<String,String>, val more: Boolean, val warnings: List<String>)
