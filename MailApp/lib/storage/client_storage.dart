import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show compute, kIsWeb;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common/sqlite_api.dart';

import '../draft_attachment.dart';
import '../models.dart';
import '../platform/session_token_store.dart';
import 'database_native.dart'
    if (dart.library.js_interop) 'database_web.dart'
    as platform;

const conversationCacheKey = 'contact-conversations-v1';
const _backgroundCacheThreshold = 256 * 1024;
const _backgroundConversationCount = 1024;

String _encodeConversationCache(
  ({List<ChatConversation> items, String? etag}) snapshot,
) => jsonEncode(
  snapshot.etag == null
      ? snapshot.items
      : {'items': snapshot.items, 'etag': snapshot.etag},
);

Map<String, dynamic> _decodeCacheBatch(Map<String, String> payloads) {
  final entries = <String, dynamic>{};
  for (final entry in payloads.entries) {
    try {
      entries[entry.key] = jsonDecode(entry.value);
    } on FormatException {
      // A damaged row should not discard the other cached entries.
    }
  }
  return entries;
}

abstract class ClientStorage {
  Future<String?> preference(String key);
  Future<void> setPreference(String key, String? value);
  Future<String?> token(String server);
  Future<void> setToken(String server, String? token);
  Future<dynamic> cached(String scope, String key);
  Future<Map<String, dynamic>> cachedEntries(String scope, List<String> keys);
  Future<void> cache(String scope, String key, dynamic value);
  Future<void> cacheConversations(
    String scope,
    List<ChatConversation> items, {
    String? etag,
  });
  Future<List<DraftAttachment>> draftAttachments(String scope, String key);
  Future<void> cacheDraft(
    String scope,
    String key,
    Json? value,
    List<DraftAttachment> attachments, {
    Set<String> replaceFiles = const {},
  });
  Future<void> clearScope(String scope);
  Future<void> clearAccount(String scope, String accountId);
}

class PersistentStorage implements ClientStorage {
  PersistentStorage(this._preferences, this._database);
  final SharedPreferences _preferences;
  final Database _database;
  final _secure = const SessionTokenStore();
  static Future<PersistentStorage> open() async {
    final parts = await Future.wait<Object>(
      [SharedPreferences.getInstance(), platform.openCacheDatabase()],
      cleanUp: (value) {
        if (value is Database) {
          unawaited(value.close().catchError((Object _) {}));
        }
      },
    );
    return PersistentStorage(
      parts[0] as SharedPreferences,
      parts[1] as Database,
    );
  }

  String _key(String server) =>
      'mailisle_session_${sha256.convert(utf8.encode(server))}';
  @override
  Future<String?> preference(String key) async => _preferences.getString(key);
  @override
  Future<void> setPreference(String key, String? value) async {
    if (value == null) {
      await _preferences.remove(key);
    } else {
      await _preferences.setString(key, value);
    }
  }

  @override
  Future<String?> token(String server) => _secure.read(_key(server));
  @override
  Future<void> setToken(String server, String? token) =>
      _secure.write(_key(server), token);

  @override
  Future<dynamic> cached(String scope, String key) async {
    final rows = await _database.query(
      'entries',
      where: 'scope=? AND cache_key=?',
      whereArgs: [scope, key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final payload = rows.first['payload'] as String;
    if (!kIsWeb && payload.length >= _backgroundCacheThreshold) {
      return compute(jsonDecode, payload, debugLabel: 'mail-cache-decode');
    }
    return jsonDecode(payload);
  }

  @override
  Future<Map<String, dynamic>> cachedEntries(
    String scope,
    List<String> keys,
  ) async {
    const batchSize = 500;
    final entries = <String, dynamic>{};
    for (var offset = 0; offset < keys.length; offset += batchSize) {
      final batch = keys.sublist(offset, min(offset + batchSize, keys.length));
      final placeholders = List.filled(batch.length, '?').join(', ');
      final rows = await _database.query(
        'entries',
        columns: ['cache_key', 'payload'],
        where: 'scope = ? AND cache_key IN ($placeholders)',
        whereArgs: [scope, ...batch],
      );
      final payloads = {
        for (final row in rows)
          row['cache_key'] as String: row['payload'] as String,
      };
      final decodeInBackground =
          !kIsWeb &&
          payloads.values.fold(0, (sum, payload) => sum + payload.length) >=
              _backgroundCacheThreshold;
      entries.addAll(
        decodeInBackground
            ? await compute(
                _decodeCacheBatch,
                payloads,
                debugLabel: 'mail-cache-decode',
              )
            : _decodeCacheBatch(payloads),
      );
    }
    return entries;
  }

  @override
  Future<void> cache(String scope, String key, dynamic value) async =>
      _writeEntry(_database, scope, key, jsonEncode(value));

  @override
  Future<void> cacheConversations(
    String scope,
    List<ChatConversation> items, {
    String? etag,
  }) async {
    final snapshot = (items: items, etag: etag);
    final payload = !kIsWeb && items.length >= _backgroundConversationCount
        ? await compute(
            _encodeConversationCache,
            snapshot,
            debugLabel: 'mail-conversation-cache-encode',
          )
        : _encodeConversationCache(snapshot);
    await _writeEntry(_database, scope, conversationCacheKey, payload);
  }

  static const _writeEntrySql = '''
      INSERT OR REPLACE INTO entries(scope, cache_key, payload, updated_at)
      SELECT ?1, ?2, ?3, ?4
      WHERE NOT EXISTS (
        SELECT 1 FROM entries WHERE scope = ?1 AND cache_key = ?2 AND payload = ?3
      )
      ''';

  List<Object> _entryArgs(String scope, String key, String payload) => [
    scope,
    key,
    payload,
    DateTime.now().millisecondsSinceEpoch,
  ];

  Future<void> _writeEntry(
    DatabaseExecutor database,
    String scope,
    String key,
    String payload,
  ) => database.execute(_writeEntrySql, _entryArgs(scope, key, payload));

  @override
  Future<List<DraftAttachment>> draftAttachments(
    String scope,
    String key,
  ) async {
    final rows = await _database.query(
      'draft_attachment',
      columns: ['file_id', 'file_index', 'name', 'bytes'],
      where: 'scope=? AND draft_key=?',
      whereArgs: [scope, key],
      // Use the primary key order instead of sorting the attachment BLOBs.
      orderBy: 'file_id,chunk_index',
    );
    final chunks = <String, ({int index, String name, BytesBuilder bytes})>{};
    for (final row in rows) {
      final file = chunks.putIfAbsent(
        row['file_id'] as String,
        () => (
          index: row['file_index'] as int,
          name: row['name'] as String,
          bytes: BytesBuilder(copy: false),
        ),
      );
      file.bytes.add(row['bytes'] as Uint8List);
    }
    final ordered = chunks.entries.toList()
      ..sort((a, b) {
        final index = a.value.index.compareTo(b.value.index);
        return index == 0 ? a.key.compareTo(b.key) : index;
      });
    return [
      for (final entry in ordered)
        DraftAttachment(
          entry.key,
          entry.value.name,
          entry.value.bytes.takeBytes(),
        ),
    ];
  }

  @override
  Future<void> cacheDraft(
    String scope,
    String key,
    Json? value,
    List<DraftAttachment> attachments, {
    Set<String> replaceFiles = const {},
  }) => _database.transaction((transaction) async {
    const where = 'scope=? AND draft_key=?';
    final payload = jsonEncode(value);
    final batch = transaction.batch();
    Future<void> commitWithEntry() async {
      batch.execute(_writeEntrySql, _entryArgs(scope, key, payload));
      await batch.commit(noResult: true);
    }

    if (attachments.isEmpty) {
      batch.delete('draft_attachment', where: where, whereArgs: [scope, key]);
      await commitWithEntry();
      return;
    }
    final stored = await transaction.query(
      'draft_attachment',
      columns: ['file_id', 'file_index'],
      // Every file has a first chunk, including empty attachments.
      where: '$where AND chunk_index=0',
      whereArgs: [scope, key],
    );
    final positions = {
      for (final row in stored)
        row['file_id'] as String: row['file_index'] as int,
    };
    final selected = attachments.map((file) => file.id).toSet();
    for (final id in positions.keys.where(
      (id) => !selected.contains(id) || replaceFiles.contains(id),
    )) {
      batch.delete(
        'draft_attachment',
        where: '$where AND file_id=?',
        whereArgs: [scope, key, id],
      );
    }
    // Keep each row below Android's cursor window, even for a full-size file.
    const chunkSize = 256 * 1024;
    for (final (index, file) in attachments.indexed) {
      if (!positions.containsKey(file.id) || replaceFiles.contains(file.id)) {
        final length = file.bytes.length;
        for (var offset = 0; offset < max(1, length); offset += chunkSize) {
          batch.insert('draft_attachment', {
            'scope': scope,
            'draft_key': key,
            'file_id': file.id,
            'file_index': index,
            'chunk_index': offset ~/ chunkSize,
            'name': file.name,
            'bytes': Uint8List.sublistView(
              file.bytes,
              offset,
              min(length, offset + chunkSize),
            ),
          });
        }
      } else if (positions[file.id] != index) {
        batch.update(
          'draft_attachment',
          {'file_index': index},
          where: '$where AND file_id=?',
          whereArgs: [scope, key, file.id],
        );
      }
    }
    if (batch.length > 0) {
      await commitWithEntry();
    } else {
      await _writeEntry(transaction, scope, key, payload);
    }
  });

  @override
  Future<void> clearScope(String scope) => _database.transaction((
    transaction,
  ) async {
    await transaction.delete(
      'draft_attachment',
      where: 'scope=?',
      whereArgs: [scope],
    );
    await transaction.delete('entries', where: 'scope=?', whereArgs: [scope]);
  });

  @override
  Future<void> clearAccount(String scope, String accountId) =>
      _database.transaction((transaction) async {
        final inboxPrefix = 'inbox:$accountId:';
        final entries = await transaction.query(
          'entries',
          columns: ['cache_key', 'payload'],
          // Folder caches are scoped to one mailbox. Only unified inboxes
          // can contain rows from a different mailbox.
          where: "scope=? AND (cache_key NOT GLOB 'inbox:*' "
              "OR cache_key GLOB 'inbox:all:*' OR instr(cache_key, ?)=1)",
          whereArgs: [scope, inboxPrefix],
        );
        final batch = transaction.batch();
        for (final entry in entries) {
          final key = entry['cache_key'] as String;
          final removedInbox = key.startsWith(inboxPrefix);
          final value = removedInbox
              ? null
              : jsonDecode(entry['payload'] as String);
          final items = key == conversationCacheKey && value is Map
              ? value['items']
              : value;
          if (removedInbox ||
              (value is Map && value['accountId'] == accountId)) {
            batch.delete(
              'draft_attachment',
              where: 'scope=? AND draft_key=?',
              whereArgs: [scope, key],
            );
            batch.delete(
              'entries',
              where: 'scope=? AND cache_key=?',
              whereArgs: [scope, key],
            );
          } else if (items is List) {
            final kept = items
                .where(
                  (v) =>
                      v is! Map ||
                      (v['accountId'] != accountId &&
                          !(key == 'accounts' && v['id'] == accountId)),
                )
                .toList();
            // Removing a secondary account can invalidate a tagged list too.
            if (value is List && kept.length == items.length) continue;
            batch.update(
              'entries',
              {'payload': jsonEncode(kept)},
              where: 'scope=? AND cache_key=?',
              whereArgs: [scope, key],
            );
          }
        }
        await batch.commit(noResult: true);
      });
}
