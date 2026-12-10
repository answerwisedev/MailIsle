import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mailisle/draft_attachment.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/storage/client_storage.dart';
import 'package:mailisle/storage/database_schema.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/fakes.dart' show conversationJson;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'replacing a draft file removes its old chunks and keeps the other files',
    () async {
      sqfliteFfiInit();
      SharedPreferences.setMockInitialValues({});
      var emptyBatches = 0, combinedBatches = 0;
      // Observe database calls only in this test fixture.
      // ignore: experimental_member_use
      final factory = SqfliteDatabaseFactoryLogger(
        databaseFactoryFfi,
        options: SqfliteLoggerOptions(
          log: (event) {
            if (event is SqfliteLoggerBatchEvent) {
              final operations = event.operations;
              if (operations.isEmpty) emptyBatches++;
              if (operations.any((op) => op.sql.contains('draft_attachment')) &&
                  operations.any(
                    (op) => op.sql.contains('INSERT OR REPLACE INTO entries'),
                  )) {
                combinedBatches++;
              }
            }
          },
        ),
      );
      final db = await factory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: cacheDatabaseVersion,
          onCreate: createTables,
        ),
      );
      addTearDown(db.close);
      final storage = PersistentStorage(
        await SharedPreferences.getInstance(),
        db,
      );
      final oldBytes = Uint8List(256 * 1024 + 1)
        ..[0] = 1
        ..[256 * 1024] = 2;
      final old = DraftAttachment('file', '旧附件.bin', oldBytes);
      final other = DraftAttachment(
        'earlier-id',
        '保留.txt',
        Uint8List.fromList([9]),
      );
      final replacement = DraftAttachment(
        'file',
        '新附件.bin',
        Uint8List.fromList([1, 2]),
      );
      await storage.cacheDraft(
        'owner',
        'draft',
        {'revision': 'old'},
        [old, other],
      );
      await storage.cacheDraft(
        'other-owner',
        'draft',
        {'revision': 'old'},
        [old],
      );

      await storage.cacheDraft(
        'owner',
        'draft',
        {'revision': 'new'},
        [replacement, other],
        replaceFiles: {'file'},
      );

      expect(await storage.cached('owner', 'draft'), {'revision': 'new'});
      final files = await storage.draftAttachments('owner', 'draft');
      expect(files.map((file) => file.name), ['新附件.bin', '保留.txt']);
      expect(files.map((file) => file.bytes), [replacement.bytes, other.bytes]);
      expect(
        (await storage.draftAttachments(
          'other-owner',
          'draft',
        )).single.bytes,
        old.bytes,
      );

      await storage.cacheDraft('owner', 'draft', {'revision': 'reordered'}, [
        other,
        replacement,
      ]);
      final reordered = await storage.draftAttachments('owner', 'draft');
      expect(reordered.map((file) => file.id), [other.id, replacement.id]);
      expect(reordered.map((file) => file.bytes), [
        other.bytes,
        replacement.bytes,
      ]);

      await storage.cacheDraft('owner', 'draft', {'revision': 'text-edit'}, [
        other,
        replacement,
      ]);
      expect(await storage.cached('owner', 'draft'), {'revision': 'text-edit'});
      expect(emptyBatches, 0);
      expect(combinedBatches, 4);

      await storage.cacheDraft('owner', 'draft', {'revision': 'no-files'}, []);
      expect(await storage.draftAttachments('owner', 'draft'), isEmpty);
      expect(await storage.cached('owner', 'draft'), {'revision': 'no-files'});
      expect(combinedBatches, 5);
    },
  );

  test(
    'saving a draft without attachments clears only its own files',
    () async {
      sqfliteFfiInit();
      SharedPreferences.setMockInitialValues({});
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: cacheDatabaseVersion,
          onCreate: createTables,
        ),
      );
      addTearDown(db.close);
      final storage = PersistentStorage(
        await SharedPreferences.getInstance(),
        db,
      );
      final file = DraftAttachment(
        'fixture',
        '附件.txt',
        Uint8List.fromList([1, 2]),
      );
      const original = {'accountId': 'account', 'bodyText': '有附件'};
      const edited = {'accountId': 'account', 'bodyText': '纯文本'};
      await storage.cacheDraft('owner', 'draft', original, [file]);
      await storage.cacheDraft('owner', 'other-draft', original, [file]);
      await storage.cacheDraft('other-owner', 'draft', original, [file]);

      await storage.cacheDraft('owner', 'draft', edited, []);
      expect(await storage.cached('owner', 'draft'), edited);
      expect(await storage.draftAttachments('owner', 'draft'), isEmpty);
      expect(
        (await storage.draftAttachments('owner', 'other-draft')).single.bytes,
        file.bytes,
      );
      expect(
        (await storage.draftAttachments('other-owner', 'draft')).single.bytes,
        file.bytes,
      );

      final changes = await db.rawQuery('SELECT total_changes() AS count');
      await storage.cacheDraft('owner', 'draft', edited, []);
      expect(await db.rawQuery('SELECT total_changes() AS count'), changes);
    },
  );

  test(
    'a cache batch returns only readable selected keys for the requested owner',
    () async {
      sqfliteFfiInit();
      SharedPreferences.setMockInitialValues({});
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: cacheDatabaseVersion,
          onCreate: createTables,
        ),
      );
      addTearDown(db.close);
      final storage = PersistentStorage(
        await SharedPreferences.getInstance(),
        db,
      );
      await storage.cache('owner', 'accounts', [
        {'id': 'a'},
      ]);
      final conversations = [
        {'id': 'chat', 'lastSubject': '邮件缓存' * 70000},
      ];
      await storage.cache('owner', conversationCacheKey, conversations);
      await storage.cache('owner', 'draft', {'accountId': 'a'});
      await db.update(
        'entries',
        {'payload': '{${' ' * (256 * 1024)}'},
        where: 'scope=? AND cache_key=?',
        whereArgs: ['owner', 'draft'],
      );
      await storage.cache('other-owner', 'accounts', [
        {'id': 'b'},
      ]);
      await storage.cache('other-owner', 'inbox:all:INBOX', [
        {'id': 'other-mail'},
      ]);

      expect(
        await storage.cachedEntries('owner', [
          'accounts',
          'draft',
          conversationCacheKey,
          'inbox:all:INBOX',
          for (var i = 0; i < 1000; i++) 'missing:$i',
        ]),
        {
          'accounts': [
            {'id': 'a'},
          ],
          conversationCacheKey: conversations,
        },
      );
      expect(await storage.cachedEntries('owner', []), isEmpty);
      expect(await storage.cached('owner', conversationCacheKey), conversations);
      await expectLater(storage.cached('owner', 'draft'), throwsFormatException);
    },
  );

  test('unchanged cached snapshots do not write SQLite rows', () async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: cacheDatabaseVersion,
        onCreate: createTables,
      ),
    );
    addTearDown(db.close);
    final storage = PersistentStorage(
      await SharedPreferences.getInstance(),
      db,
    );
    Future<int> writes() async =>
        (await db.rawQuery('SELECT total_changes() AS count')).single['count']
            as int;
    const key = 'contact-conversations-v1';
    await storage.cache('owner', key, [
      {'id': 'contact', 'unreadCount': 1},
    ]);
    final beforeRefresh = await writes();
    await storage.cache('owner', key, [
      {'id': 'contact', 'unreadCount': 1},
    ]);
    expect(await writes(), beforeRefresh);

    await storage.cache('owner', key, [
      {'id': 'contact', 'unreadCount': 0},
    ]);
    expect(await writes(), beforeRefresh + 1);
    expect(await storage.cached('owner', key), [
      {'id': 'contact', 'unreadCount': 0},
    ]);
  });

  test('large snapshots retain the conversation cache format', () async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: cacheDatabaseVersion,
        onCreate: createTables,
      ),
    );
    addTearDown(db.close);
    final storage = PersistentStorage(
      await SharedPreferences.getInstance(),
      db,
    );
    final items = List.generate(
      1024,
      (index) => ChatConversation.fromJson({
        ...conversationJson,
        'id': 'conversation-$index',
        'lastSubject': '往来邮件 $index',
      }),
    );
    final rows = items.map((item) => item.toJson()).toList();
    await storage.cache('owner', conversationCacheKey, rows);
    final writes = await db.rawQuery('SELECT total_changes() AS count');
    await storage.cacheConversations('owner', items);
    expect(await db.rawQuery('SELECT total_changes() AS count'), writes);

    const etag = 'W/"mailisle-conversations-fixture"';
    await storage.cacheConversations('owner', items, etag: etag);
    expect(await storage.cached('owner', conversationCacheKey), {
      'items': rows,
      'etag': etag,
    });
  });

  test('draft attachment chunks survive a v1 database upgrade and are removed with their mailbox', () async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    final directory = await Directory.systemTemp.createTemp(
      'mailisle-draft-test',
    );
    try {
      final path = '${directory.path}/draft.db';
      final old = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(version: 1, onCreate: createTables),
      );
      final preferences = await SharedPreferences.getInstance();
      await PersistentStorage(
        preferences,
        old,
      ).cache('owner', 'draft', {'accountId': 'a', 'bodyText': '旧草稿'});
      await old.close();
      final db = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: cacheDatabaseVersion,
          onUpgrade: upgradeTables,
        ),
      );
      try {
        final storage = PersistentStorage(preferences, db);
        final draft =
            await storage.cached('owner', 'draft') as Map<String, dynamic>;
        expect(draft['bodyText'], '旧草稿');
        final bytes = Uint8List.fromList(List.generate(600000, (i) => i % 256));
        await storage.cacheDraft('owner', 'draft', draft, [
          DraftAttachment('one', '报告.bin', bytes),
        ]);
        await storage.cacheDraft('other', 'draft', draft, [
          DraftAttachment('empty', '空文件', Uint8List(0)),
        ]);
        final file = (await storage.draftAttachments('owner', 'draft')).single;
        expect(file.name, '报告.bin');
        expect(file.bytes, bytes);
        await storage.clearAccount('owner', 'a');
        expect(await storage.draftAttachments('owner', 'draft'), isEmpty);
        expect(
          (await storage.draftAttachments('other', 'draft')).single.bytes,
          isEmpty,
        );
      } finally {
        await db.close();
      }
    } finally {
      await directory.delete(recursive: true);
    }
  });
  test('removing one account preserves other accounts drafts and other owner scopes in real SQLite', () async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: cacheDatabaseVersion,
        onCreate: createTables,
      ),
    );
    final storage = PersistentStorage(
      await SharedPreferences.getInstance(),
      db,
    );
    await storage.cache('owner', 'chat-draft:a', {
      'accountId': 'a',
      'bodyText': 'remove',
    });
    await storage.cache('owner', 'chat-draft:unsent-b', {
      'accountId': 'b',
      'bodyText': 'keep unsent draft',
    });
    await storage.cache('owner', 'draft', {
      'accountId': 'b',
      'bodyText': 'keep legacy draft',
    });
    await storage.cache('owner', 'mail-check:a', {
      'accountId': 'a',
      'status': 'SENT',
    });
    await storage.cache('owner', 'accounts', [
      {'id': 'a'},
      {'id': 'b'},
    ]);
    await storage.cache('owner', 'inbox:a:Archive', [
      {'accountId': 'a'},
    ]);
    final otherInbox = [{'accountId': 'b', 'id': 'unchanged'}];
    await storage.cache('owner', 'inbox:b:INBOX', otherInbox);
    await storage.cache('owner', 'inbox:b:Archive', otherInbox);
    await db.update(
      'entries',
      {'payload': '{'},
      where: 'scope=? AND cache_key=?',
      whereArgs: ['owner', 'inbox:b:Archive'],
    );
    await storage.cache('owner', 'inbox:all:INBOX', [
      {'accountId': 'a'},
      {'accountId': 'b'},
    ]);
    await storage.cache('owner', conversationCacheKey, {
      'items': [
        {'accountId': 'a'},
        {'accountId': 'b'},
      ],
      'etag': 'W/"mailisle-conversations-fixture"',
    });
    await storage.cache('another-owner', 'chat-draft:a', {
      'accountId': 'a',
      'bodyText': 'other owner',
    });
    Future<int> writes() async =>
        (await db.rawQuery('SELECT total_changes() AS count')).single['count']
            as int;
    final beforeRemoval = await writes();
    await storage.clearAccount('owner', 'a');
    // Three deleted rows and three changed lists.
    expect(await writes() - beforeRemoval, 6);
    expect(await storage.cached('owner', 'inbox:b:INBOX'), otherInbox);
    await expectLater(
      storage.cached('owner', 'inbox:b:Archive'),
      throwsFormatException,
    );
    expect(await storage.cached('owner', 'chat-draft:a'), isNull);
    expect(await storage.cached('owner', 'mail-check:a'), isNull);
    expect(await storage.cached('owner', 'inbox:a:Archive'), isNull);
    expect(
      (await storage.cached('owner', 'chat-draft:unsent-b'))['bodyText'],
      'keep unsent draft',
    );
    expect(
      (await storage.cached('owner', 'draft'))['bodyText'],
      'keep legacy draft',
    );
    expect(await storage.cached('owner', 'accounts'), [
      {'id': 'b'},
    ]);
    expect(await storage.cached('owner', conversationCacheKey), [
      {'accountId': 'b'},
    ]);
    expect(await storage.cached('owner', 'inbox:all:INBOX'), [
      {'accountId': 'b'},
    ]);
    expect(
      (await storage.cached('another-owner', 'chat-draft:a'))['bodyText'],
      'other owner',
    );
    await db.close();
  });
}
