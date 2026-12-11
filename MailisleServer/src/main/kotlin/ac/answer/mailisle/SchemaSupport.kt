package ac.answer.mailisle

import org.springframework.dao.DataAccessException
import org.springframework.jdbc.core.ConnectionCallback
import org.springframework.jdbc.core.JdbcTemplate

/** MySQL has no CREATE INDEX IF NOT EXISTS, so indexes are added after checking metadata. */
internal fun ensureIndexes(jdbc: JdbcTemplate, table: String, indexes: Map<String,String>) {
    val existing = indexNames(jdbc,table)
    indexes.filterKeys { it !in existing }.forEach { (name,columns) ->
        try {
            jdbc.execute("CREATE INDEX $name ON $table($columns)")
        } catch (error: DataAccessException) {
            // A second server may have created the index during startup.
            if (name !in indexNames(jdbc,table)) throw error
        }
    }
}

private fun indexNames(jdbc: JdbcTemplate, table: String): Set<String> = jdbc.execute(ConnectionCallback { connection ->
    val metadata = connection.metaData
    val name = if (metadata.storesUpperCaseIdentifiers()) table.uppercase() else table
    metadata.getIndexInfo(connection.catalog,connection.schema,name,false,false).use { rows ->
        buildSet {
            while (rows.next()) rows.getString("INDEX_NAME")?.lowercase()?.let(::add)
        }
    }
}).orEmpty()

internal fun ensureColumn(jdbc: JdbcTemplate, table: String, column: String, definition: String) {
    val exists = jdbc.execute(ConnectionCallback { connection ->
        val metadata = connection.metaData
        val tableName = if (metadata.storesUpperCaseIdentifiers()) table.uppercase() else table
        val colName = if (metadata.storesUpperCaseIdentifiers()) column.uppercase() else column
        metadata.getColumns(connection.catalog, connection.schema, tableName, colName).use { it.next() }
    }) == true
    if (!exists) {
        try {
            jdbc.execute("ALTER TABLE $table ADD COLUMN $column $definition")
        } catch (_: DataAccessException) {
            // Concurrent startup migration on another replica.
        }
    }
}
