import 'package:sqflite_common/sqlite_api.dart';

const cacheDatabaseVersion = 2;

Future<void> createTables(Database db, int version) async {
  await db.execute(
    'CREATE TABLE entries(scope TEXT NOT NULL,cache_key TEXT NOT NULL,payload TEXT NOT NULL,updated_at INTEGER NOT NULL,PRIMARY KEY(scope,cache_key))',
  );
  if (version >= 2) await upgradeTables(db, 1, version);
}

Future<void> upgradeTables(Database db, int oldVersion, int newVersion) async {
  if (oldVersion < 2) {
    await db.execute('''CREATE TABLE draft_attachment(
      scope TEXT NOT NULL, draft_key TEXT NOT NULL, file_id TEXT NOT NULL,
      file_index INTEGER NOT NULL, chunk_index INTEGER NOT NULL,
      name TEXT NOT NULL, bytes BLOB NOT NULL,
      PRIMARY KEY(scope, draft_key, file_id, chunk_index)
    )''');
  }
}
