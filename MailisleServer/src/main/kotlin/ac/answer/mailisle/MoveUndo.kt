package ac.answer.mailisle

import com.fasterxml.jackson.core.type.TypeReference
import com.fasterxml.jackson.databind.ObjectMapper
import org.springframework.jdbc.core.JdbcTemplate
import org.springframework.jdbc.support.JdbcTransactionManager
import org.springframework.transaction.support.TransactionTemplate

internal data class UndoEntry(val key: String, val account: String, val version: Long, val locator: String,
    val previous: Map<String,String>, val expected: Map<String,String>)

/** A receipt is tied to the current location. Claim it before any network write, never retry on ambiguity. */
internal class MoveUndo(private val jdbc: JdbcTemplate, private val mapper: ObjectMapper) {
    private val tx = TransactionTemplate(JdbcTransactionManager(requireNotNull(jdbc.dataSource)))
    private val roles = object : TypeReference<Map<String,String>>() {}
    init {
        ensureIndexes(jdbc,"mail_move_undo",mapOf(
            "move_undo_owner" to "owner_id,token","move_undo_expiry" to "expires_at"))
    }

    fun invalidate(key: String) {
        jdbc.update("DELETE FROM mail_move_undo WHERE cache_id=?",key)
    }

    fun record(account: StoredAccount, key: String, token: String, locator: String,
               previous: Map<String,String>, expected: Map<String,String>) {
        jdbc.update("""INSERT INTO mail_move_undo(cache_id,token,owner_id,account_id,account_version,
            current_locator,previous_roles,expected_roles,expires_at) VALUES(?,?,?,?,?,?,?,?,?)""",
            key,token,account.ownerId,account.view.id,account.view.updatedAt,locator,
            mapper.writeValueAsString(previous),mapper.writeValueAsString(expected),deadline())
    }

    // Five seconds of UI time plus two seconds for the return trip.
    private fun deadline() = System.currentTimeMillis() + 7_000
    fun finish(owner: String, token: String): Int =
        jdbc.update("UPDATE mail_move_undo SET expires_at=? WHERE owner_id=? AND token=?",deadline(),owner,token)

    fun cleanup() {
        jdbc.update("DELETE FROM mail_move_undo WHERE expires_at<=?",System.currentTimeMillis())
    }

    fun claim(owner: String, token: String): List<UndoEntry> = tx.execute {
        val entries = jdbc.query("""SELECT cache_id,account_id,account_version,current_locator,previous_roles,expected_roles
            FROM mail_move_undo WHERE owner_id=? AND token=? AND expires_at>? FOR UPDATE""",
            { rs,_ -> UndoEntry(rs.getString(1),rs.getString(2),rs.getLong(3),rs.getString(4),
                mapper.readValue(rs.getString(5),roles),mapper.readValue(rs.getString(6),roles)) },
            owner,token,System.currentTimeMillis())
        if (entries.isEmpty()) throw ApiException(409,"撤销已过期或邮件位置已变化，请刷新邮箱")
        jdbc.update("DELETE FROM mail_move_undo WHERE owner_id=? AND token=?",owner,token)
        entries
    }.orEmpty()
}
