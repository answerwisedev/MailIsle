package ac.answer.mailisle

import com.fasterxml.jackson.databind.ObjectMapper
import jakarta.servlet.http.HttpServletRequest
import jakarta.validation.Valid
import jakarta.validation.constraints.Size
import org.springframework.boot.sql.init.dependency.DependsOnDatabaseInitialization
import org.springframework.dao.DataAccessException
import org.springframework.http.HttpHeaders
import org.springframework.http.MediaType
import org.springframework.http.ResponseEntity
import org.springframework.jdbc.core.ConnectionCallback
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.support.JdbcTransactionManager
import org.springframework.stereotype.Service
import org.springframework.transaction.TransactionException
import org.springframework.transaction.annotation.Transactional
import org.springframework.transaction.support.TransactionTemplate
import org.springframework.web.context.request.ServletWebRequest
import org.springframework.web.bind.annotation.*
import org.springframework.web.multipart.MultipartFile
import java.util.UUID

data class DraftContent(
    val accountId: String,
    @field:Size(max = 254) val from: String? = null,
    @field:Size(max = 13000) val toText: String = "",
    @field:Size(max = 13000) val ccText: String = "",
    @field:Size(max = 998) val subject: String = "",
    @field:Size(max = 200000) val bodyText: String = "",
    @field:Size(max = 998) val inReplyTo: String? = null,
    @field:Size(max = 254) val contactEmail: String? = null,
)
data class DraftWrite(
    val slot: String,
    val revision: String,
    val expectedRevision: String? = null,
    @field:Valid val content: DraftContent,
    val fileIds: List<String> = emptyList(),
    val reuseFiles: Boolean = false,
)
data class DraftFile(val id: String, val name: String, val size: Int, val sha256: String?)
data class DraftSummary(
    val id: String, val slot: String, val revision: String, val accountId: String,
    val subject: String, val recipient: String, val contactEmail: String?, val preview: String,
    val updatedAt: Long, val status: String?,
)
data class DraftView(val summary: DraftSummary, val content: DraftContent, val files: List<DraftFile>,
    val fileRevalidation: Boolean = true)

private const val DRAFT_UUID_LENGTH = 36
internal data class DraftFileRead(val etag: String, val bytes: ByteArray?)
private fun draftFileTag(hash: String) = "W/\"mailisle-draft-file-$hash\""

internal fun requireDraftUuid(value: String) {
    if (value.length != DRAFT_UUID_LENGTH || runCatching { UUID.fromString(value).toString() }.getOrNull() != value)
        throw ApiException(400, "草稿标识无效")
}

@Service
@DependsOnDatabaseInitialization
class DraftService(private val jdbc: JdbcTemplate, private val mapper: ObjectMapper, private val accounts: AccountRepository) {
    private val transaction = TransactionTemplate(JdbcTransactionManager(requireNotNull(jdbc.dataSource)))
    private val slotPattern = Regex("draft|(?:chat|reply)-draft:[0-9a-f]{64}")
    private val fileIdPattern = Regex("[A-Za-z0-9_-]{1,80}")
    private val summaryColumns = "d.id,d.slot,d.revision,d.updated_at,s.delivery_status"
    // An older server can still write a new revision without updating the stored preview.
    private val previewColumns = """d.list_preview,
        CASE WHEN SUBSTRING(d.list_preview,1,$DRAFT_UUID_LENGTH)=d.revision THEN NULL ELSE d.payload END AS payload"""
    private val visibleRows = """FROM mail_draft d
        LEFT JOIN send_attempt s ON s.id=d.revision AND s.owner_id=d.owner_id
        WHERE d.owner_id=? AND d.deleted=FALSE AND (s.delivery_status IS NULL OR s.delivery_status<>'SENT')"""

    init {
        ensureColumn("mail_draft","list_preview","MEDIUMTEXT")
        ensureColumn("mail_draft_file","file_sha256","CHAR(64)")
        // Deleted drafts stay as tombstones, so list and slot lookups should not scan them per owner.
        ensureIndexes(jdbc,"mail_draft",mapOf("mail_draft_owner_slot" to "owner_id,deleted,slot,updated_at"))
    }

    private fun ensureColumn(table: String, column: String, definition: String) {
        fun exists(): Boolean = jdbc.execute(ConnectionCallback { connection ->
            connection.prepareStatement("SELECT * FROM $table WHERE 1=0").use { statement ->
                statement.executeQuery().use { result ->
                    val metadata = result.metaData
                    (1..metadata.columnCount).any { metadata.getColumnName(it).equals(column,true) }
                }
            }
        }) == true
        if (exists()) return
        try {
            jdbc.execute("ALTER TABLE $table ADD COLUMN $column $definition")
        } catch (error: DataAccessException) {
            if (!exists()) throw error
        }
    }

    private data class Preview(val accountId: String, val subject: String, val recipient: String,
        val contactEmail: String?, val preview: String)

    private fun content(row: Map<String, Any?>): DraftContent =
        mapper.readValue(row["payload"] as String, DraftContent::class.java)

    private fun preview(content: DraftContent) = Preview(content.accountId,content.subject,content.toText,
        content.contactEmail,content.bodyText.trim().take(100))

    private fun storedPreview(row: Map<String, Any?>): Preview =
        if (row["payload"] != null) preview(content(row))
        else mapper.readValue((row["list_preview"] as String).drop(DRAFT_UUID_LENGTH),Preview::class.java)

    private fun summary(row: Map<String, Any?>, preview: Preview) = DraftSummary(
        row["id"] as String, row["slot"] as String, row["revision"] as String, preview.accountId,
        preview.subject, preview.recipient, preview.contactEmail, preview.preview, (row["updated_at"] as Number).toLong(),
        row["delivery_status"] as String?,
    )

    fun list(owner: String, slot: String?): List<DraftSummary> {
        if (slot != null && !slotPattern.matches(slot)) throw ApiException(400, "草稿位置无效")
        val query = "SELECT $summaryColumns,$previewColumns $visibleRows"
        val rows = if (slot == null) jdbc.queryForList("$query ORDER BY d.updated_at DESC,d.id", owner)
            else jdbc.queryForList("$query AND d.slot=? ORDER BY d.updated_at DESC,d.id", owner, slot)
        return rows.map { summary(it,storedPreview(it)) }
    }

    private fun files(id: String): List<DraftFile> = jdbc.query(
        "SELECT file_id,file_name,file_size,file_sha256 FROM mail_draft_file WHERE draft_id=? ORDER BY position_index",
        { rs,_ -> DraftFile(rs.getString(1),rs.getString(2),rs.getInt(3),rs.getString(4)) },id)

    private fun fileIds(id: String): List<String> = jdbc.queryForList(
        "SELECT file_id FROM mail_draft_file WHERE draft_id=? ORDER BY position_index",String::class.java,id)

    @Transactional(readOnly = true, isolation = org.springframework.transaction.annotation.Isolation.REPEATABLE_READ)
    fun get(owner: String, id: String): DraftView {
        requireDraftUuid(id)
        val row = jdbc.queryForList("""SELECT $summaryColumns,d.payload,
            CASE WHEN EXISTS (SELECT 1 FROM mail_draft_file f WHERE f.draft_id=d.id) THEN 1 ELSE 0 END AS has_files
            $visibleRows AND d.id=?""",owner,id).firstOrNull()
            ?: throw ApiException(404, "草稿不存在")
        val content = content(row)
        val manifest = if ((row["has_files"] as Number).toInt() == 1) files(id) else emptyList()
        return DraftView(summary(row,preview(content)),content,manifest)
    }

    internal fun attachment(owner: String, id: String, revision: String, fileId: String,
        notModified: ((String) -> Boolean)?): DraftFileRead {
        requireDraftUuid(id)
        requireDraftUuid(revision)
        val source = """FROM mail_draft_file f JOIN mail_draft d ON d.id=f.draft_id
            WHERE d.owner_id=? AND d.id=? AND d.revision=? AND d.deleted=FALSE AND f.file_id=?"""
        val args = arrayOf(owner,id,revision,fileId)
        fun missing(): Nothing = throw ApiException(404,"草稿附件已变化，请重新打开草稿")
        if (notModified != null) {
            val hashes = jdbc.queryForList("SELECT f.file_sha256 $source",String::class.java,*args)
            if (hashes.isEmpty()) missing()
            val tag = hashes.first()?.let(::draftFileTag)
            if (tag != null && notModified(tag)) return DraftFileRead(tag,null)
        }
        val (storedHash,bytes) = jdbc.query("SELECT f.file_sha256,f.file_content $source",
            { rs,_ -> rs.getString(1) to rs.getBytes(2) },*args).firstOrNull() ?: missing()
        val hash = storedHash ?: sha256(bytes).also { rememberAttachmentHash(owner,id,revision,fileId,it) }
        return DraftFileRead(draftFileTag(hash),bytes)
    }

    private fun rememberAttachmentHash(owner: String, id: String, revision: String, fileId: String, hash: String) {
        // Take the draft lock before writing metadata, as save and delete do.
        try {
            transaction.executeWithoutResult {
                val row = lock(owner,id)
                if (row?.get("revision") == revision && row["deleted"] == false) {
                    jdbc.update("UPDATE mail_draft_file SET file_sha256=? WHERE draft_id=? AND file_id=? AND file_sha256 IS NULL",
                        hash,id,fileId)
                }
            }
        } catch (_: DataAccessException) {
            // The bytes already read can still be returned if the backfill fails.
        } catch (_: TransactionException) {
            // The hash can be backfilled on the next download.
        }
    }

    private fun lock(owner: String, id: String) = jdbc.queryForList(
        "SELECT id,slot,revision,updated_at,deleted FROM mail_draft WHERE owner_id=? AND id=? FOR UPDATE",
        owner,id).firstOrNull()

    private fun ensureEditable(owner: String, revision: String) {
        val status = jdbc.queryForList("SELECT delivery_status FROM send_attempt WHERE owner_id=? AND id=?",owner,revision)
            .firstOrNull()?.get("delivery_status")
        if (status != null && status != "FAILED") throw ApiException(409,"这版草稿已提交或正在等待发送结果")
    }

    @Transactional(isolation = org.springframework.transaction.annotation.Isolation.READ_COMMITTED)
    fun save(owner: String, id: String, input: DraftWrite, uploads: List<MultipartFile>): DraftSummary {
        requireDraftUuid(id)
        requireDraftUuid(input.revision)
        input.expectedRevision?.let(::requireDraftUuid)
        val content = input.content
        if (!slotPattern.matches(input.slot) || input.fileIds.any { !fileIdPattern.matches(it) } ||
            input.fileIds.distinct().size != input.fileIds.size)
            throw ApiException(400,"草稿位置或附件标识无效")
        if (input.slot.startsWith("chat-draft:")) {
            val contact = content.contactEmail?.let(::validAddress)?.lowercase(java.util.Locale.ROOT)
                ?: throw ApiException(400,"聊天草稿缺少联系人")
            if (input.slot != "chat-draft:" + sha256("${content.accountId}|$contact"))
                throw ApiException(400,"聊天草稿位置无效")
        } else if (content.contactEmail != null) throw ApiException(400,"草稿位置无效")
        if (input.fileIds.size > MAX_SEND_ATTACHMENTS || uploads.sumOf { it.size } > MAX_SEND_ATTACHMENT_BYTES)
            throw ApiException(413,"每封邮件最多 8 个附件，合计不超过 10 MB")
        if (input.reuseFiles && uploads.isNotEmpty() || !input.reuseFiles && uploads.size != input.fileIds.size)
            throw ApiException(400,"草稿附件与文件清单不一致")
        val names = uploads.map { it.originalFilename.orEmpty() }
        if (names.any { !validAttachmentName(it) }) throw ApiException(400,"附件文件名无效")
        accounts.requireOwned(owner,content.accountId)
        // Serialize first writes for the same owner so retries and the active draft limit agree.
        if (input.expectedRevision == null) jdbc.queryForList("SELECT id FROM app_owner WHERE id=? FOR UPDATE",owner)
        val row = lock(owner,id)
        if (row?.get("deleted") == true || row != null && row["slot"] != input.slot)
            throw ApiException(409,"草稿已变化")
        if (row != null && row["revision"] == input.revision) {
            val stored = jdbc.queryForMap("SELECT $previewColumns FROM mail_draft d WHERE d.owner_id=? AND d.id=?",owner,id)
            return summary(row,storedPreview(stored))
        }
        if (row?.get("revision") != input.expectedRevision) throw ApiException(409,"草稿已变化")
        input.expectedRevision?.let { ensureEditable(owner,it) }
        if (input.reuseFiles && (row == null || fileIds(id) != input.fileIds))
            throw ApiException(409,"草稿附件已变化")

        val now = System.currentTimeMillis()
        val payload = mapper.writeValueAsString(content)
        val preview = preview(content)
        val listPreview = input.revision + mapper.writeValueAsString(preview)
        val attachmentRows = uploads.mapIndexed { index, file ->
            val bytes = file.bytes
            arrayOf<Any>(id,index,input.fileIds[index],names[index],file.size,sha256(bytes),bytes)
        }
        if (row == null) {
            if (jdbc.queryForObject("SELECT COUNT(*) FROM mail_draft WHERE owner_id=? AND deleted=FALSE",Long::class.java,owner)!! >= 100)
                throw ApiException(422,"同步草稿已满，请先处理已有草稿")
            try {
                jdbc.update("INSERT INTO mail_draft(id,owner_id,account_id,slot,revision,payload,list_preview,updated_at) VALUES(?,?,?,?,?,?,?,?)",
                    id,owner,content.accountId,input.slot,input.revision,payload,listPreview,now)
            } catch (_: org.springframework.dao.DuplicateKeyException) {
                throw ApiException(409,"草稿标识已使用")
            }
        } else {
            jdbc.update("UPDATE mail_draft SET account_id=?,revision=?,payload=?,list_preview=?,updated_at=? WHERE owner_id=? AND id=?",
                content.accountId,input.revision,payload,listPreview,now,owner,id)
        }
        if (!input.reuseFiles) {
            if (row != null) jdbc.update("DELETE FROM mail_draft_file WHERE draft_id=?",id)
            if (attachmentRows.isNotEmpty()) {
                jdbc.batchUpdate("INSERT INTO mail_draft_file(draft_id,position_index,file_id,file_name,file_size,file_sha256,file_content) VALUES(?,?,?,?,?,?,?)",attachmentRows)
            }
        }
        return DraftSummary(id,input.slot,input.revision,preview.accountId,preview.subject,preview.recipient,preview.contactEmail,
            preview.preview,now,null)
    }

    @Transactional(isolation = org.springframework.transaction.annotation.Isolation.READ_COMMITTED)
    fun delete(owner: String, id: String, revision: String) {
        requireDraftUuid(id)
        requireDraftUuid(revision)
        val row = lock(owner,id) ?: return
        if (row["revision"] != revision) throw ApiException(409,"另一台设备已更新草稿，请重新打开")
        if (row["deleted"] == true) return
        ensureEditable(owner,revision)
        clearDraft(jdbc,owner,id,revision)
    }
}

internal fun clearDraft(jdbc: JdbcTemplate, owner: String, id: String, revision: String) {
    if (jdbc.update("UPDATE mail_draft SET deleted=TRUE,payload=NULL,list_preview=NULL WHERE owner_id=? AND id=? AND revision=?",
            owner,id,revision) != 0)
        jdbc.update("DELETE FROM mail_draft_file WHERE draft_id=?",id)
}

@RestController
@RequestMapping("/api/v1/drafts")
class DraftController(private val drafts: DraftService, mapper: ObjectMapper) {
    private val listResponses = ResponseCache<Map<String,List<DraftSummary>>>(mapper,"drafts")

    @GetMapping(produces=[MediaType.APPLICATION_JSON_VALUE])
    fun list(@RequestParam(required=false) slot: String?, request: HttpServletRequest): ResponseEntity<ByteArray> {
        val ownerId = owner(request).id
        return listResponses.render(ownerId,mapOf("drafts" to drafts.list(ownerId,slot)),slot)
    }

    @GetMapping("/{id}")
    fun get(@PathVariable id: String, request: HttpServletRequest) = ApiResponse(data = drafts.get(owner(request).id,id))

    @GetMapping("/{id}/files/{fileId}")
    fun attachment(@PathVariable id: String, @PathVariable fileId: String, @RequestParam revision: String,
        request: HttpServletRequest): ResponseEntity<ByteArray> {
        val validator: ((String) -> Boolean)? = if (request.getHeader(HttpHeaders.IF_NONE_MATCH) != null)
            ServletWebRequest(request)::checkNotModified else null
        val file = drafts.attachment(owner(request).id,id,revision,fileId,validator)
        val response = ResponseEntity.status(if (file.bytes == null) 304 else 200)
            .header("Cache-Control","no-store").header("X-Content-Type-Options","nosniff").eTag(file.etag)
        return if (file.bytes == null) response.build()
            else response.contentType(MediaType.APPLICATION_OCTET_STREAM).body(file.bytes)
    }

    @PutMapping("/{id}", consumes=[MediaType.APPLICATION_JSON_VALUE])
    fun save(@PathVariable id: String, @Valid @RequestBody input: DraftWrite, request: HttpServletRequest) =
        ApiResponse(data = drafts.save(owner(request).id,id,input,emptyList()))

    @PutMapping("/{id}", consumes=[MediaType.MULTIPART_FORM_DATA_VALUE])
    fun saveFiles(@PathVariable id: String, @Valid @RequestPart("message") input: DraftWrite,
        @RequestPart("attachments") files: List<MultipartFile>, request: HttpServletRequest) =
        ApiResponse(data = drafts.save(owner(request).id,id,input,files))

    @DeleteMapping("/{id}")
    fun delete(@PathVariable id: String, @RequestParam revision: String, request: HttpServletRequest): ApiResponse<Boolean> {
        drafts.delete(owner(request).id,id,revision)
        return ApiResponse(data=true)
    }
}
