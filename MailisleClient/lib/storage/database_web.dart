import 'package:sqflite_common_ffi_web/sqflite_ffi_web.dart';
import 'package:sqflite_common/sqlite_api.dart';

import 'database_schema.dart';

Future<Database> openCacheDatabase() => databaseFactoryFfiWeb.openDatabase(
  'mailisle.db',
  options: OpenDatabaseOptions(
    version: cacheDatabaseVersion,
    onCreate: createTables,
    onUpgrade: upgradeTables,
  ),
);
