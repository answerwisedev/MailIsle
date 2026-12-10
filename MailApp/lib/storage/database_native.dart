import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart' as mobile;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'database_schema.dart';

Future<Database> openCacheDatabase() async {
  final DatabaseFactory factory;
  final isHarmony = Platform.operatingSystem == 'ohos';
  if (isHarmony || Platform.isWindows || Platform.isLinux) {
    sqfliteFfiInit();
    factory = databaseFactoryFfi;
  } else {
    factory = mobile.databaseFactory;
  }
  final directory = isHarmony
      ? (await getApplicationSupportDirectory()).path
      : await factory.getDatabasesPath();
  return factory.openDatabase(
    '$directory/mailisle.db',
    options: OpenDatabaseOptions(
      version: cacheDatabaseVersion,
      onCreate: createTables,
      onUpgrade: upgradeTables,
    ),
  );
}
