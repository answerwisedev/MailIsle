package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.mail.Flags
import jakarta.mail.Folder
import jakarta.mail.Message
import jakarta.mail.Session
import jakarta.mail.internet.MimeMessage
import org.eclipse.angus.mail.imap.IMAPFolder
import org.springframework.stereotype.Component
import java.util.Base64
import java.util.Properties

internal val summaryHeaders = listOf("Subject", "From", "Sender", "To", "Cc", "Date", "Message-ID", "In-Reply-To", "Reply-To", "Bcc", "X-MailIsle-Request-ID")
internal val attachmentPartPath = Regex("\\d+(\\.\\d+)*")
internal val unsafeFilenameChars = Regex("[\\r\\n/\\\\]")

internal val trashFolderNames = setOf("trash", "deleted messages", "deleted items", "已删除", "已删除邮件", "废纸篓")
internal val nonTrashRoles = setOf("\\inbox", "\\all", "\\archive", "\\drafts", "\\flagged", "\\important", "\\junk", "\\sent")
internal val archiveFolderNames = setOf("archive", "archives", "all mail", "归档", "已归档", "所有邮件")
internal val nonArchiveRoles = setOf("\\inbox", "\\trash", "\\drafts", "\\junk", "\\sent")
internal val spamFolderNames = setOf("junk", "spam", "junk e-mail", "junk email", "bulk mail", "垃圾邮件", "广告邮件")
internal val nonSpamRoles = setOf("\\inbox", "\\all", "\\archive", "\\drafts", "\\sent", "\\trash")

internal fun mailHeaderMessage(source: Message): MimeMessage = MimeMessage(Session.getInstance(Properties())).apply {
    summaryHeaders.forEach { name -> source.getHeader(name)?.forEach { addHeader(name, it) } }
}

@Component
class MessageIds(private val mapper: ObjectMapper) {
    fun encode(locator: MessageLocator): String = Base64.getUrlEncoder().withoutPadding().encodeToString(mapper.writeValueAsBytes(locator))
    fun decode(value: String): MessageLocator = try {
        if (value.startsWith("pending:")) throw ApiException(409, "请刷新目标文件夹，等待原邮箱确认邮件位置")
        if (value.length > 2048) throw IllegalArgumentException()
        mapper.readValue(Base64.getUrlDecoder().decode(value), MessageLocator::class.java).also {
            require(it.uid > 0 && it.uidValidity > 0 && it.folder.length in 1..512)
            require(it.remoteId == null || (it.remoteId.length in 1..512 && it.remoteId.none(Char::isISOControl)))
        }
    } catch (e: ApiException) { throw e }
    catch (_: Exception) { throw ApiException(400, "邮件标识无效，请刷新列表") }
}

internal fun moveMessageToTrash(source: IMAPFolder, target: Folder, message: Message, move: Boolean, uidPlus: Boolean) =
    moveMessageSafely(source, target, message, move, uidPlus, "垃圾箱")

internal fun moveMessageSafely(source: IMAPFolder, target: Folder, message: Message, move: Boolean, uidPlus: Boolean, targetLabel: String): org.eclipse.angus.mail.imap.AppendUID? {
    val selected = arrayOf(message)
    if (move) {
        if (uidPlus) return source.moveUIDMessages(selected, target)?.singleOrNull()
        source.moveMessages(selected, target)
        return null
    } else if (uidPlus) {
        // Verify the destination UID before touching the original, then expunge only this UID.
        val copied = source.copyUIDMessages(selected, target)
        if (copied == null || copied.size != 1 || copied[0] == null || copied[0].uid <= 0 || copied[0].uidvalidity <= 0)
            throw ApiException(502, "${targetLabel}副本未获确认，原邮件未移除，请检查原邮箱后重试")
        message.setFlag(Flags.Flag.DELETED, true)
        source.expunge(selected)
        return copied[0]
    } else {
        throw ApiException(422, "服务器未提供安全移动能力，请在原邮箱中操作")
    }
}

/** Bound expansion by the request size. Accept repeated pairs only if the result is a complete bijection. */
internal fun copyReceipts(replies: List<String>, selected: List<MessageLocator>, path: String): Map<Long, MessageLocator> {
    val match = replies.firstNotNullOfOrNull {
        Regex("""\[COPYUID (\d+) ([0-9,:]+) ([0-9,:]+)]""", RegexOption.IGNORE_CASE).find(it)
    } ?: return emptyMap()
    val validity = match.groupValues[1].toLongOrNull()?.takeIf { it in 1..4294967295L } ?: return emptyMap()
    fun expand(encoded: String): List<Long>? {
        val result = mutableListOf<Long>()
        for (part in encoded.split(',')) {
            val range = part.split(':')
            val a = range.first().toLongOrNull() ?: return null
            val b = range.last().toLongOrNull() ?: return null
            if (a !in 1..4294967295L || b !in a..4294967295L || range.size > 2 ||
                b - a + 1 > selected.size * 2 - result.size) return null
            result.addAll(a..b)
        }
        return result
    }
    val source = expand(match.groupValues[2]) ?: return emptyMap()
    val dest = expand(match.groupValues[3]) ?: return emptyMap()
    if (source.size != dest.size || source.toSet() != selected.map { it.uid }.toSet()) return emptyMap()
    val pairs = source.zip(dest).distinct()
    if (pairs.size != selected.size || dest.distinct().size != selected.size) return emptyMap()
    return pairs.associate { (uid, to) -> uid to MessageLocator(selected.first().accountId, path, validity, to) }
}
