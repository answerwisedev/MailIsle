package ac.answer.mailisle

import jakarta.validation.constraints.Email
import jakarta.validation.constraints.NotBlank
import jakarta.validation.constraints.NotNull
import jakarta.validation.constraints.Size

data class ApiResponse<T>(val code: Int = 0, val data: T? = null, val msg: String = "")
open class ApiException(val status: Int, override val message: String) : RuntimeException(message)
/** A successful provider lookup confirmed that this locator is no longer usable. */
class RemoteMessageMissing(status: Int = 404) : ApiException(status,
    if (status == 409) "服务器邮件标识已变化，请刷新列表" else "邮件已被移动或删除，请刷新列表")

data class Owner(val id: String, val username: String)
data class LoginInput(@field:NotBlank val username: String, @field:NotBlank val password: String)
data class SetupInput(
    @field:Size(min = 3, max = 100) val username: String,
    @field:Size(min = 6, max = 72) val password: String,
    @field:NotBlank val setupToken: String,
)
data class RegisterInput(
    @field:Size(min = 3, max = 100) val username: String,
    @field:Size(min = 8, max = 72) val password: String,
)
/** The password may be omitted after a recent re-authentication with a linked sign-in provider. */
data class DeleteAccountInput(val password: String = "")
data class ChangePasswordInput(val currentPassword: String = "", @field:Size(min = 8, max = 72) val newPassword: String)
data class RecoveryCodeInput(val password: String = "")
data class RecoverAccountInput(
    @field:Size(min = 1, max = 100) val username: String,
    @field:Size(min = 1, max = 100) val recoveryCode: String,
    @field:Size(min = 8, max = 72) val newPassword: String,
)
data class RecoveryCodeView(val recoveryCode: String)
data class AccountSecurity(val hasPassword: Boolean, val hasRecoveryCode: Boolean, val identityProviders: List<String>)
data class AuthView(val token: String, val expiresAt: Long, val owner: Owner)

enum class MailProtocol { IMAP_SMTP, JMAP }
enum class TransportSecurity { TLS, STARTTLS, NONE }
enum class MailAuthType { PASSWORD, OAUTH2 }
data class Endpoint(val host: String, val port: Int, val security: TransportSecurity = TransportSecurity.TLS)
data class Identity(val email: String, val name: String = "", val signature: String = "")
data class AccountInput(
    @field:Size(min = 1, max = 100) val name: String,
    @field:Email @field:NotBlank val email: String,
    val providerId: String = "custom",
    val protocol: MailProtocol = MailProtocol.IMAP_SMTP,
    val imap: Endpoint = Endpoint("", 993),
    val smtp: Endpoint = Endpoint("", 465),
    @field:Size(min = 1, max = 254) val username: String,
    val authType: MailAuthType = MailAuthType.PASSWORD,
    val secret: String? = null,
    val identities: List<Identity> = emptyList(),
    val verifyConnection: Boolean = true,
    val saveSentCopy: Boolean = false,
    val jmapUrl: String? = null,
    @field:Size(max = 2000) val signature: String = "",
)
data class AccountView(
    val id: String, val name: String, val email: String, val providerId: String,
    val protocol: MailProtocol, val imap: Endpoint, val smtp: Endpoint,
    val username: String, val authType: MailAuthType, val identities: List<Identity>,
    val hasSecret: Boolean = true, val updatedAt: Long, val saveSentCopy: Boolean = false,
    val jmapUrl: String? = null, val signature: String = "",
)
// Credentials never belong to API views. Do not log this object's fields.
class StoredAccount(val ownerId: String, val view: AccountView, val encryptedSecret: String, val credentialOverride: Boolean = false)

data class ProviderPreset(val id: String, val name: String, val imap: Endpoint?, val smtp: Endpoint?, val hint: String,
    val protocol: MailProtocol = MailProtocol.IMAP_SMTP, val jmapUrl: String? = null)
data class FolderView(val path: String, val name: String, val inTrash: Boolean = false, val role: String? = null)
data class MailAddress(val name: String, val email: String)
data class MessageSummary(
    val id: String, val accountId: String, val accountName: String, val accountEmail: String,
    val folder: String, val subject: String, val from: MailAddress,
    val receivedAt: Long, val unread: Boolean,
    val to: List<MailAddress> = emptyList(), val cc: List<MailAddress> = emptyList(),
    val messageId: String? = null, val inReplyTo: String? = null,
    val replyTo: List<MailAddress> = emptyList(), val bcc: List<MailAddress> = emptyList(),
    val outgoing: Boolean = false,
    val clientRequestId: String? = null,
    val starred: Boolean = false, val inTrash: Boolean = false,
    val attachmentNames: List<String>? = null,
    @get:com.fasterxml.jackson.annotation.JsonInclude(com.fasterxml.jackson.annotation.JsonInclude.Include.NON_NULL)
    val snippet: String? = null,
    @get:com.fasterxml.jackson.annotation.JsonInclude(com.fasterxml.jackson.annotation.JsonInclude.Include.NON_EMPTY)
    val folderRoles: Map<String,String> = emptyMap(),

)
data class AttachmentView(val part: String, val name: String, val contentType: String, val size: Int, val contentId: String? = null,
    val inline: Boolean = false, val downloadMessageId: String? = null)
data class MessageDetail(
    val summary: MessageSummary, val to: List<MailAddress>, val cc: List<MailAddress>,
    val bodyText: String, val bodyHtml: String?, val attachments: List<AttachmentView>,
    val messageId: String? = null,
    val contentVersion: Int = 0,
    @get:com.fasterxml.jackson.annotation.JsonInclude(com.fasterxml.jackson.annotation.JsonInclude.Include.NON_NULL)
    val unsubscribe: UnsubscribeInfo? = null,
    @get:com.fasterxml.jackson.annotation.JsonInclude(com.fasterxml.jackson.annotation.JsonInclude.Include.NON_NULL)
    val calendarInvite: CalendarInviteView? = null,
    @get:com.fasterxml.jackson.annotation.JsonInclude(com.fasterxml.jackson.annotation.JsonInclude.Include.NON_NULL)
    val authStatus: MailAuthStatus? = null,
)
@com.fasterxml.jackson.annotation.JsonInclude(com.fasterxml.jackson.annotation.JsonInclude.Include.NON_NULL)
data class MessageLocator(val accountId: String, val folder: String, val uidValidity: Long, val uid: Long, val remoteId: String? = null)
data class AttachmentDownload(val name: String, val bytes: ByteArray)
data class OutboundAttachment(val name: String, val bytes: ByteArray, val customContentType: String? = null) {
    val contentType: String = customContentType ?: org.springframework.http.MediaTypeFactory.getMediaType(name)
        .orElse(org.springframework.http.MediaType.APPLICATION_OCTET_STREAM).toString()
}
internal const val MAX_SEND_ATTACHMENTS = 8
internal const val MAX_SEND_ATTACHMENT_BYTES = 10 * 1024 * 1024
data class SeenInput(val seen: Boolean)
data class StarredInput(@field:NotNull val starred: Boolean? = null)
data class MoveInput(@field:NotBlank @field:Size(max = 512) val folder: String)
enum class BatchMailAction { MARK_READ, MARK_UNREAD, ARCHIVE, SPAM, TRASH, MOVE, PERMANENT_DELETE }
data class BatchMailInput(
    @field:Size(min = 1, max = 50) val ids: List<String>,
    @field:NotNull val action: BatchMailAction? = null,
    @field:Size(max = 512) val folder: String? = null,
)
data class TrashSnapshot(val messages: List<MessageLocator>, val protectedCount: Int = 0)
data class TrashPreview(val count: Int, val protectedCount: Int, val confirmation: String)
data class EmptyTrashInput(@field:NotBlank val confirmation: String)
data class EmptyTrashResult(val deleted: Int, val failed: Int, val protectedCount: Int)
data class BatchMailFailure(val id: String, val message: String)
data class BatchMailResult(val succeeded: List<String>, val failed: List<BatchMailFailure>,
    val undoToken: String? = null, val undoCount: Int = 0)
data class MoveReceipt(val summary: MessageSummary?, val undoToken: String? = null, val ok: Boolean = true)
data class ContactSuggestion(val email: String, val name: String, val lastAt: Long, val messageCount: Int, val category: String)
data class SendInput(
    @field:NotBlank val requestId: String,
    @field:NotBlank val accountId: String,
    @field:Email @field:NotBlank val from: String,
    val to: List<String>, val cc: List<String> = emptyList(), val bcc: List<String> = emptyList(),
    @field:Size(max = 998) val subject: String,
    @field:Size(max = 200000) val bodyText: String,
    val inReplyTo: String? = null,
    @field:Size(max = 30) val references: List<String> = emptyList(),
    @get:com.fasterxml.jackson.annotation.JsonInclude(com.fasterxml.jackson.annotation.JsonInclude.Include.NON_NULL)
    val draftId: String? = null,
    @field:Size(max = 400000)
    @get:com.fasterxml.jackson.annotation.JsonInclude(com.fasterxml.jackson.annotation.JsonInclude.Include.NON_NULL)
    val bodyHtml: String? = null,
)
data class SendResult(val requestId: String, val status: String, val messageId: String?, val sentCopySaved: Boolean)
data class TimelineCursor(val at: Long, val id: String)
data class ConversationTimeline(val entries: List<CachedMail>, val next: TimelineCursor?, val replyTo: String? = null)
data class TransportSendResult(val messageId: String, val sentCopySaved: Boolean)

data class ContactHistoryItem(
    val id: String,
    val summary: MessageSummary,
    val outgoing: Boolean,
    val sameSubject: Boolean = false
)

data class ContactHistoryResponse(
    val email: String,
    val conversationId: String,
    val totalCount: Int,
    val entries: List<ContactHistoryItem>,
    val accountIds: List<String>
)
