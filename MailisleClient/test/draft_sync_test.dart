import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/draft_attachment.dart';
import 'package:mailisle/draft_sync.dart';
import 'package:mailisle/main.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/chat_bubble.dart';
import 'package:mailisle/ui/compose_dialog.dart';
import 'package:mailisle/ui/draft_list.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

const filename = '手机附件.txt';
final fixtureBytes = Uint8List.fromList([0, 255, 10, 13, 0, 42]);
final chatKey =
    'chat-draft:${sha256.convert(utf8.encode('account|sender@example.test'))}';

class CountingDraftStorage extends MemoryStorage {
  int draftWrites = 0;
  final replaced = <String>{};

  @override
  Future<void> cacheDraft(
    String scope,
    String key,
    Json? value,
    List<DraftAttachment> attachments, {
    Set<String> replaceFiles = const {},
  }) {
    draftWrites++;
    replaced.addAll(replaceFiles);
    return super.cacheDraft(
      scope,
      key,
      value,
      attachments,
      replaceFiles: replaceFiles,
    );
  }
}

class DelayedDraftStorage extends MemoryStorage {
  final readingFiles = Completer<void>();
  final releaseFiles = Completer<void>();

  @override
  Future<List<DraftAttachment>> draftAttachments(
    String scope,
    String key,
  ) async {
    if (!readingFiles.isCompleted) readingFiles.complete();
    await releaseFiles.future;
    return super.draftAttachments(scope, key);
  }
}

class DraftEndpoint {
  final drafts = <String, Json>{};
  final files = <String, Uint8List>{};
  int uploads = 0;
  int draftLists = 0, detailReads = 0;
  final multipartRevisions = <String>[];
  int fileBytesSent = 0, fileReads = 0;
  bool fileRevalidation = false;
  bool fileHashes = false;
  bool offline = false;
  bool loseNextWriteResponse = false;
  bool interruptNextWrite = false;

  http.Response call(http.Request request) {
    if (offline) throw http.ClientException('disconnected');
    final path = request.url.pathSegments;
    if (path.last == 'drafts') {
      draftLists++;
      final slot = request.url.queryParameters['slot'];
      return jsonResponse({
        'drafts': [
          for (final row in drafts.values)
            if (slot == null || row['summary']['slot'] == slot) row['summary'],
        ],
      });
    }
    if (path.contains('files')) {
      fileReads++;
      final id = path[path.length - 3];
      if (request.url.queryParameters['revision'] !=
              drafts[id]?['summary']['revision'] ||
          !files.containsKey(id)) {
        return jsonResponse(null, 404);
      }
      final bytes = files[id]!;
      final tag = 'W/"mailisle-draft-file-${sha256.convert(bytes)}"';
      if (fileRevalidation && request.headers['if-none-match'] == tag) {
        return http.Response('', 304, headers: {'etag': tag});
      }
      fileBytesSent += bytes.length;
      return http.Response.bytes(bytes, 200);
    }
    final id = path.last, old = drafts[id];
    if (request.method == 'GET') {
      detailReads++;
      return old == null
          ? jsonResponse(null, 404)
          : jsonResponse({
              ...old,
              if (fileRevalidation) 'fileRevalidation': true,
              if (fileHashes)
                'files': [
                  for (final file in old['files'] as List)
                    {...file as Json, 'sha256': sha256.convert(files[id]!).toString()},
                ],
            });
    }
    final type = request.headers['content-type']!;
    final multipart = type.startsWith('multipart/');
    final Json data;
    Uint8List? uploaded;
    if (multipart) {
      final boundary = type.split('boundary=').last;
      final parts = latin1.decode(request.bodyBytes).split('--$boundary');
      String payload(String part) {
        final offset = part.indexOf('\r\n\r\n') + 4;
        return part.substring(offset, part.length - 2);
      }

      data = jsonDecode(utf8.decode(latin1.encode(payload(parts[1])))) as Json;
      uploaded = Uint8List.fromList(latin1.encode(payload(parts[2])));
      expect(
        utf8.decode(latin1.encode(parts[2].split('\r\n\r\n').first)),
        contains(filename),
      );
    } else {
      data = jsonDecode(request.body) as Json;
    }
    if (multipart) multipartRevisions.add(data['revision'] as String);
    if (interruptNextWrite) {
      interruptNextWrite = false;
      throw http.ClientException('fixture interrupted before commit');
    }
    if (old?['summary']['revision'] == data['revision']) {
      return jsonResponse(old!['summary']);
    }
    if (old?['summary']['revision'] != data['expectedRevision']) {
      return jsonResponse(null, 409);
    }
    if (uploaded != null) {
      files[id] = uploaded;
      uploads++;
    } else if (data['reuseFiles'] != true) {
      files.remove(id);
    }
    final content = data['content'] as Json;
    final summary = {
      'id': id,
      'slot': data['slot'],
      'revision': data['revision'],
      'accountId': content['accountId'],
      'subject': content['subject'],
      'recipient': content['toText'],
      'contactEmail': content['contactEmail'],
      'preview': content['bodyText'],
      'updatedAt': 1790000000000,
    };
    drafts[id] = {
      'summary': summary,
      'content': content,
      'files': [
        if (files[id] case final bytes?)
          {
            'id': (data['fileIds'] as List).single,
            'name': filename,
            'size': bytes.length,
          },
      ],
    };
    if (loseNextWriteResponse) {
      loseNextWriteResponse = false;
      throw http.ClientException('lost response');
    }
    return jsonResponse(summary);
  }
}

void main() {
  testWidgets('leaving a read-only conversation skips empty draft writes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final storage = CountingDraftStorage();
    final endpoint = DraftEndpoint();
    final state = testState(
      storage: storage,
      withAccount: true,
      entryFixtures: [],
      conversationFixtures: [
        conversationJson,
        {
          ...conversationJson,
          'id': 'second-chat',
          'title': '第二位联系人',
          'participants': [
            {'email': 'second@example.test', 'name': '第二位联系人'},
          ],
        },
      ],
      onDraftRequest: endpoint.call,
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('第二位联系人'));
    await tester.pumpAndSettle();
    expect(storage.draftWrites, 0);

    await tester.enterText(
      find.widgetWithText(TextField, '输入消息，将以邮件发送…'),
      '离开前保存',
    );
    await tester.tap(find.text('测试发件人'));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(endpoint.drafts.values.single['content']['bodyText'], '离开前保存');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final stage in ['drafts', 'fixture-draft', 'file']) {
    test('closing a draft restore cancels its $stage request', () async {
      const summary = {
        'id': 'fixture-draft',
        'slot': 'draft',
        'revision': 'fixture-revision',
        'accountId': 'account',
        'subject': '草稿',
        'recipient': '',
        'updatedAt': 1790000000000,
      };
      final started = Completer<void>();
      final release = Completer<void>();
      var aborted = false;
      final state = AppState(CountingDraftStorage())
        ..authenticated = true
        ..api = ApiClient(
          'https://mail.example.test',
          client: MockClient.streaming((request, _) async {
            final path = request.url.pathSegments.last;
            if (path == stage) {
              started.complete();
              final abort = (request as http.AbortableRequest).abortTrigger!;
              await Future.any<void>([
                abort.then((_) => aborted = true),
                release.future,
              ]);
              throw http.RequestAbortedException(request.url);
            }
            final response = jsonResponse(
              path == 'drafts'
                  ? {
                      'drafts': [summary],
                    }
                  : {
                      'summary': summary,
                      'content': {'accountId': 'account', 'bodyText': '草稿正文'},
                      'files': [
                        {
                          'id': 'file',
                          'name': filename,
                          'size': fixtureBytes.length,
                        },
                      ],
                    },
            );
            return http.StreamedResponse(Stream.value(response.bodyBytes), 200);
          }),
        );
      addTearDown(state.dispose);
      final sync = DraftSync(state, 'draft');
      final restoring = sync.restore();
      try {
        await started.future.timeout(const Duration(seconds: 2));
        sync.cancelRestore();
        expect(await restoring.timeout(const Duration(seconds: 2)), isNull);
        expect(aborted, isTrue);
        expect((state.storage as CountingDraftStorage).draftWrites, 0);
      } finally {
        release.complete();
        await restoring;
      }
    });
  }

  test(
    'invalid remote draft manifests are rejected before any download',
    () async {
      const summary = {
        'id': 'fixture-draft',
        'slot': 'draft',
        'revision': 'fixture-revision',
        'accountId': 'account',
        'subject': '草稿',
        'recipient': '',
        'updatedAt': 1790000000000,
      };
      var downloads = 0;
      List<Json> manifest = [];
      final state = testState(
        withAccount: true,
        onDraftRequest: (request) {
          if (request.url.pathSegments.contains('files')) {
            downloads++;
            return http.Response.bytes([], 200);
          }
          return jsonResponse({
            'summary': summary,
            'content': {'accountId': 'account', 'bodyText': '草稿正文'},
            'files': manifest,
          });
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      const valid = {'id': 'first', 'name': '第一份.txt', 'size': 0};
      for (final files in <List<Json>>[
        [
          {...valid, 'size': maxSendAttachmentBytes},
          {...valid, 'id': 'second', 'size': 1},
        ],
        [
          valid,
          {...valid, 'id': 'second', 'size': -1},
        ],
        [
          valid,
          {...valid, 'id': 'second', 'size': 'unknown'},
        ],
        [
          valid,
          {...valid, 'name': '重复.txt'},
        ],
      ]) {
        manifest = files;
        final sync = DraftSync(
          state,
          'draft',
          selected: DraftSummary.fromJson(summary),
        );
        await expectLater(sync.restore(), throwsA(isA<ApiFailure>()));
      }
      expect(downloads, 0);
      expect(
        await state.storage.cached(state.scope, 'draft:fixture-draft'),
        isNull,
      );
      manifest = [valid];
      final sync = DraftSync(
        state,
        'draft',
        selected: DraftSummary.fromJson(summary),
      );
      final restored = await sync.restore();
      expect(restored!.files.single.bytes, isEmpty);
      expect(downloads, 1);
    },
  );

  test('restoring an edited draft reuses verified attachment bytes', () async {
    final endpoint = DraftEndpoint()..fileRevalidation = true;
    final first = testState(withAccount: true, onDraftRequest: endpoint.call);
    final storage = CountingDraftStorage();
    final second = testState(
      storage: storage,
      withAccount: true,
      onDraftRequest: endpoint.call,
    );
    for (final state in [first, second]) {
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
    }
    final source = DraftSync(first, 'draft');
    final data = {'accountId': 'account', 'bodyText': '初稿'};
    final bytes = Uint8List(1024 * 1024)..[0] = 1;
    final files = [DraftAttachment('fixture', filename, bytes)];
    await source.save(data, files, meaningful: true);
    final copy = (await DraftSync(second, 'draft').restore())!;
    final bytesSent = endpoint.fileBytesSent;

    await source.save({...data, 'bodyText': '更新正文'}, files, meaningful: true);
    final refreshed = (await DraftSync(second, 'draft').restore())!;
    expect(refreshed.data['bodyText'], '更新正文');
    expect(refreshed.files.single, same(copy.files.single));
    expect(endpoint.fileBytesSent, bytesSent);
    expect(endpoint.fileReads, 2);
    expect(storage.replaced, isEmpty);

    endpoint.fileHashes = true;
    await source.save({...data, 'bodyText': '新版服务更新正文'}, files, meaningful: true);
    final reused = (await DraftSync(second, 'draft').restore())!;
    expect(reused.data['bodyText'], '新版服务更新正文');
    expect(reused.files.single.bytes, same(copy.files.single.bytes));
    expect(endpoint.fileReads, 2);

    await source.save({...data, 'bodyText': '更新附件'}, files, meaningful: true);
    final replaced = Uint8List.fromList(bytes)..[bytes.length - 1] ^= 0xff;
    endpoint.files[endpoint.files.keys.single] = replaced;
    final changed = (await DraftSync(second, 'draft').restore())!;
    expect(changed.files.single.bytes, replaced);
    expect(endpoint.fileReads, 3);
    expect(endpoint.fileBytesSent, bytesSent + bytes.length);
    expect(storage.replaced, {'fixture'});

    await source.save({...data, 'bodyText': '旧服务端'}, files, meaningful: true);
    endpoint.fileRevalidation = false;
    endpoint.fileHashes = false;
    storage.replaced.clear();
    final legacy = (await DraftSync(second, 'draft').restore())!;
    expect(legacy.data['bodyText'], '旧服务端');
    expect(legacy.files.single, same(changed.files.single));
    expect(endpoint.fileBytesSent, bytesSent + 2 * bytes.length);
    expect(storage.replaced, isEmpty);
  });
  test('draft restore checks the remote revision while local attachments are loading', () async {
    const slot = 'draft';
    final storage = DelayedDraftStorage();
    final endpoint = DraftEndpoint();
    final lookup = Completer<void>();
    var restoring = false, lookups = 0;
    final state = testState(
      storage: storage,
      withAccount: true,
      onDraftRequest: (request) {
        if (restoring && request.url.path.endsWith('/drafts')) {
          lookups++;
          if (!lookup.isCompleted) lookup.complete();
        }
        return endpoint.call(request);
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final files = [DraftAttachment('fixture', filename, fixtureBytes)];
    await DraftSync(state, slot).save(
      {'accountId': 'account', 'bodyText': '继续写'},
      files,
      meaningful: true,
    );

    restoring = true;
    final restoration = DraftSync(state, slot).restore();
    try {
      await lookup.future.timeout(const Duration(seconds: 2));
      expect(storage.readingFiles.isCompleted, isTrue);
    } finally {
      storage.releaseFiles.complete();
    }
    final result = (await restoration)!;
    expect(result.data['bodyText'], '继续写');
    expect(result.files.single.bytes, fixtureBytes);

    await storage.cacheDraft(state.scope, slot, {
      ...result.data,
      'status': 'UNKNOWN',
    }, result.files);
    final pending = await DraftSync(state, slot).restore();
    expect(pending?.data['status'], 'UNKNOWN');
    expect(lookups, 1);
  });

  for (final legacy in [false, true]) {
    test('draft restore reads attachments only when needed ($legacy)', () async {
      const slot = 'draft';
      final storage = DelayedDraftStorage();
      final endpoint = DraftEndpoint();
      final state = testState(
        storage: storage,
        withAccount: true,
        onDraftRequest: endpoint.call,
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final files = [
        if (legacy) DraftAttachment('fixture', filename, fixtureBytes),
      ];
      const data = {'accountId': 'account', 'bodyText': '继续写'};
      await DraftSync(state, slot).save(data, files, meaningful: true);
      if (legacy) {
        final stored = await storage.cached(state.scope, slot) as Json;
        final metadata = {...stored['_draftSync'] as Json}
          ..remove('hasLocalFiles');
        await storage.cacheDraft(state.scope, slot, {
          ...stored,
          '_draftSync': metadata,
        }, files);
      }

      final restoration = DraftSync(state, slot).restore();
      try {
        await Future<void>.delayed(Duration.zero);
        expect(storage.readingFiles.isCompleted, legacy);
      } finally {
        storage.releaseFiles.complete();
      }
      final restored = (await restoration)!;
      expect(restored.data['bodyText'], data['bodyText']);
      expect(
        restored.files.map((file) => file.bytes),
        files.map((file) => file.bytes),
      );
    });
  }

  test(
    'a selected draft removed on another device reports it is gone',
    () async {
      final requests = <String>[];
      final state = testState(
        withAccount: true,
        onDraftRequest: (request) {
          requests.add(request.url.path);
          return jsonResponse(null, 404);
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final selected = DraftSummary.fromJson({
        'id': 'removed',
        'slot': 'draft',
        'revision': 'fixture-revision',
        'accountId': 'account',
        'subject': '旧列表项',
        'recipient': '',
        'updatedAt': 1,
      });

      await expectLater(
        DraftSync(state, selected.slot, selected: selected).restore(),
        throwsA(
          isA<ApiFailure>()
              .having((error) => error.status, 'status', 404)
              .having((error) => error.message, 'message', contains('已发送或删除')),
        ),
      );
      expect(requests, ['/api/v1/drafts/removed']);
    },
  );

  test(
    'draft attachments download together and keep their saved order',
    () async {
      const slot = 'draft';
      const id = 'fixture-draft';
      const revision = 'fixture-revision';
      const summary = {
        'id': id,
        'slot': slot,
        'revision': revision,
        'accountId': 'account',
        'subject': '双附件草稿',
        'recipient': 'sender@example.test',
        'updatedAt': 1790000000000,
      };
      final first = Completer<http.Response>();
      final secondRequested = Completer<void>();
      final state = testState(
        withAccount: true,
        onDraftRequest: (request) async {
          final path = request.url.pathSegments;
          if (path.last == 'drafts') {
            return jsonResponse({
              'drafts': [summary],
            });
          }
          if (!path.contains('files')) {
            return jsonResponse({
              'summary': summary,
              'content': {'accountId': 'account', 'bodyText': '继续写'},
              'files': [
                {'id': 'first', 'name': '一.txt', 'size': fixtureBytes.length},
                {'id': 'second', 'name': '二.txt', 'size': 2},
              ],
            });
          }
          expect(request.url.queryParameters['revision'], revision);
          if (path.last == 'first') return first.future;
          secondRequested.complete();
          return http.Response.bytes([1, 2], 200);
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final restoration = DraftSync(state, slot).restore();

      try {
        await secondRequested.future.timeout(const Duration(seconds: 2));
        expect(await state.storage.cached(state.scope, slot), isNull);
      } finally {
        first.complete(http.Response.bytes(fixtureBytes, 200));
      }
      final snapshot = (await restoration)!;
      expect(snapshot.files.map((file) => file.id), ['first', 'second']);
      expect(snapshot.files.first.bytes, fixtureBytes);
      expect(snapshot.files.last.bytes, [1, 2]);
      expect(
        (await state.storage.draftAttachments(
          state.scope,
          slot,
        )).map((file) => file.id),
        ['first', 'second'],
      );
    },
  );

  test('a failed draft attachment aborts the remaining downloads', () async {
    const summary = {
      'id': 'fixture-draft',
      'slot': 'draft',
      'revision': 'fixture-revision',
      'accountId': 'account',
      'subject': '双附件草稿',
      'recipient': 'sender@example.test',
      'updatedAt': 1790000000000,
    };
    final failDownload = Completer<void>();
    final slowStarted = Completer<void>();
    final slowAborted = Completer<void>();
    final releaseSlow = Completer<void>();
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final http.Response response;
          switch (request.url.pathSegments.last) {
            case 'broken':
              await failDownload.future;
              response = jsonResponse({'msg': '上游连接失败'}, 502);
            case 'slow':
              final abort = (request as http.AbortableRequest).abortTrigger!;
              slowStarted.complete();
              await Future.any<void>([
                abort.then((_) => slowAborted.complete()),
                releaseSlow.future,
              ]);
              throw http.RequestAbortedException(request.url);
            default:
              response = jsonResponse({
                'summary': summary,
                'content': {'accountId': 'account', 'bodyText': '继续写'},
                'files': [
                  {'id': 'broken', 'name': '一.txt', 'size': 2},
                  {'id': 'slow', 'name': '二.txt', 'size': 2},
                ],
              });
          }
          return http.StreamedResponse(
            Stream.value(response.bodyBytes),
            response.statusCode,
            headers: response.headers,
          );
        }),
      );
    addTearDown(state.dispose);
    final selected = DraftSummary.fromJson(summary);
    final restoration = DraftSync(state, selected.slot, selected: selected);
    final failure = expectLater(
      restoration.restore(),
      throwsA(isA<ApiFailure>().having((error) => error.status, 'status', 502)),
    );
    const timeout = Duration(seconds: 2);
    try {
      await slowStarted.future.timeout(timeout);
      failDownload.complete();
      await failure.timeout(timeout);
      await slowAborted.future.timeout(timeout);
    } finally {
      if (!failDownload.isCompleted) failDownload.complete();
      releaseSlow.complete();
      await failure;
    }
  });

  test('an oversized draft stream restores the local copy without waiting', () async {
    final storage = CountingDraftStorage();
    final endpoint = DraftEndpoint();
    final state = testState(
      storage: storage,
      withAccount: true,
      onDraftRequest: endpoint.call,
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final localFile = DraftAttachment('local', filename, fixtureBytes);
    await DraftSync(state, 'draft').save(
      {'accountId': 'account', 'bodyText': '本机草稿'},
      [localFile],
      meaningful: true,
    );
    final remote = endpoint.drafts.values.single;
    remote['summary'] = {
      ...remote['summary'] as Json,
      'revision': 'new-revision',
    };
    remote['content'] = {'accountId': 'account', 'bodyText': '另一台设备的草稿'};
    remote['files'] = [
      {'id': 'broken', 'name': '一.txt', 'size': 2},
      {'id': 'slow', 'name': '二.txt', 'size': 2},
    ];
    final started = [Completer<void>(), Completer<void>()];
    final cancelled = [Completer<void>(), Completer<void>()];
    final bodies = [
      for (var i = 0; i < started.length; i++)
        StreamController<List<int>>(
          onListen: started[i].complete,
          onCancel: cancelled[i].complete,
        ),
    ];
    final oldApi = state.api;
    var failAttachments = true;
    state.api = ApiClient(
      oldApi.baseUrl,
      token: oldApi.token,
      client: MockClient.streaming((request, _) async {
        if (failAttachments && request.url.pathSegments.contains('files')) {
          final index = request.url.pathSegments.last == 'broken' ? 0 : 1;
          return http.StreamedResponse(bodies[index].stream, 200);
        }
        final response = endpoint.call(request as http.Request);
        return http.StreamedResponse(Stream.value(response.bodyBytes), 200);
      }),
    );
    oldApi.close();
    final writes = storage.draftWrites;
    final sync = DraftSync(state, 'draft');
    final restoration = sync.restore();
    const timeout = Duration(seconds: 2);
    try {
      await Future.wait(started.map((event) => event.future)).timeout(timeout);
      bodies.first.add([0, 1, 2]);
      final draft = (await restoration.timeout(timeout))!;
      await Future.wait(cancelled.map((event) => event.future)).timeout(timeout);
      expect(draft.data['bodyText'], '本机草稿');
      expect(draft.files.single, same(localFile));
      expect(storage.draftWrites, writes);
      expect(sync.notice, '远端草稿读取失败，已显示本机版本');

      await sync.save(draft.data, draft.files, meaningful: true);
      expect(sync.notice, '远端草稿读取失败，已显示本机版本');

      failAttachments = false;
      remote['files'] = [
        {'id': 'remote', 'name': filename, 'size': fixtureBytes.length},
      ];
      final refreshed = (await sync.restore())!;
      expect(refreshed.data['bodyText'], '另一台设备的草稿');
      expect(refreshed.files.single.bytes, fixtureBytes);
      expect(sync.notice, '草稿已同步');
    } finally {
      for (final body in bodies) {
        body.close().ignore();
      }
      await restoration.timeout(timeout);
    }
  });

  testWidgets('closing compose cancels a pending draft attachment download', (
    tester,
  ) async {
    final storage = CountingDraftStorage();
    final attachmentRequested = Completer<void>();
    final release = Completer<void>();
    var cancelled = false;
    final summary = {
      'id': 'remote-draft',
      'slot': 'draft',
      'revision': 'fixture-revision',
      'accountId': 'account',
      'subject': '同步草稿',
      'recipient': '',
      'updatedAt': 1790000000000,
    };
    final state = AppState(storage)
      ..authenticated = true
      ..accounts = [MailAccount.fromJson(accountJson)]
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          expect(request.method, 'GET');
          if (request.url.pathSegments.contains('files')) {
            attachmentRequested.complete();
            final abort = (request as http.AbortableRequest).abortTrigger!;
            await Future.any<void>([
              abort.then((_) => cancelled = true),
              release.future,
            ]);
            throw http.RequestAbortedException(request.url);
          }
          expect(request.url.path, '/api/v1/drafts/remote-draft');
          final response = jsonResponse({
            'summary': summary,
            'content': {
              'accountId': 'account',
              'subject': '同步中的主题',
              'bodyText': '同步中的正文',
            },
            'files': [
              {'id': 'file', 'name': filename, 'size': fixtureBytes.length},
            ],
          });
          return http.StreamedResponse(Stream.value(response.bodyBytes), 200);
        }),
      );
    addTearDown(state.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  showCompose(context, draft: DraftSummary.fromJson(summary)),
              child: const Text('打开草稿'),
            ),
          ),
        ),
      ),
    );
    try {
      await tester.tap(find.text('打开草稿'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(attachmentRequested.isCompleted, isTrue);
      expect(find.text('同步中的正文'), findsOneWidget);
      expect(find.text('同步中的主题'), findsOneWidget);
      final subject = find.widgetWithText(TextFormField, '主题');
      expect(tester.widget<TextFormField>(subject).enabled, isFalse);
      final close = find.widgetWithIcon(IconButton, Icons.close);
      expect(tester.widget<IconButton>(close).onPressed, isNotNull);
      await tester.tap(close);
      await tester.pump();
      expect(cancelled, isTrue);
      await tester.pumpAndSettle();
      expect(find.byType(ComposeDialog), findsNothing);
      expect(storage.draftWrites, 0);
    } finally {
      release.complete();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('compose updates its draft notice without rebuilding fields', (
    tester,
  ) async {
    final endpoint = DraftEndpoint();
    final storage = CountingDraftStorage();
    final state = testState(
      storage: storage,
      withAccount: true,
      onDraftRequest: endpoint.call,
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showCompose(context),
              child: const Text('打开写信'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开写信'));
    await tester.pumpAndSettle();
    final sender = find.widgetWithText(DropdownButtonFormField<String>, '发信账户');
    final field = tester.widget<DropdownButtonFormField<String>>(sender);
    state.setFilter('经典邮件列表筛选');
    await tester.pump();
    expect(tester.widget<DropdownButtonFormField<String>>(sender), same(field));

    final subject = find.widgetWithText(TextFormField, '主题');
    endpoint.offline = true;
    await tester.enterText(subject, '离线编辑的主题');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('草稿已保存在本机，待同步'), findsOneWidget);
    expect(tester.widget<DropdownButtonFormField<String>>(sender), same(field));

    endpoint.offline = false;
    await tester.enterText(subject, '恢复联网后继续编辑');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('草稿已同步'), findsOneWidget);
    expect(tester.widget<DropdownButtonFormField<String>>(sender), same(field));
    expect(endpoint.drafts.values.single['content']['subject'], '恢复联网后继续编辑');

    final writes = storage.draftWrites;
    final close = find.byTooltip('保存草稿并关闭');
    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(find.byType(ComposeDialog), findsNothing);
    expect(storage.draftWrites, writes);

    await tester.tap(find.text('打开写信'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextFormField>(subject).controller!.text,
      '恢复联网后继续编辑',
    );
    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(find.byType(ComposeDialog), findsNothing);
    expect(storage.draftWrites, writes);

    await tester.tap(find.text('打开写信'));
    await tester.pumpAndSettle();
    await tester.enterText(subject, '关闭前的最后一次改动');
    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(find.byType(ComposeDialog), findsNothing);
    expect(
      endpoint.drafts.values.single['content']['subject'],
      '关闭前的最后一次改动',
    );
  });

  testWidgets('reply typing and autosave keep the conversation rows stable', (
    tester,
  ) async {
    final endpoint = DraftEndpoint();
    final state = testState(
      withAccount: true,
      entryFixtures: [outgoingEntryJson],
      onDraftRequest: endpoint.call,
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人').first);
    await tester.pumpAndSettle();
    final row = find.byType(ChatBubble);
    final bubble = tester.widget<ChatBubble>(row);
    final input = find.widgetWithText(TextField, '输入消息，将以邮件发送…');
    final send = find.widgetWithText(FilledButton, '发送');
    expect(tester.widget<FilledButton>(send).onPressed, isNull);

    await tester.enterText(input, '继续回复');
    await tester.pump();
    expect(tester.widget<FilledButton>(send).onPressed, isNotNull);
    expect(tester.widget<ChatBubble>(row), same(bubble));

    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('草稿已同步'), findsOneWidget);
    expect(tester.widget<ChatBubble>(row), same(bubble));
    expect(endpoint.drafts.values.single['content']['bodyText'], '继续回复');
  });

  testWidgets('a local draft is visible while its remote revision is checked', (
    tester,
  ) async {
    final endpoint = DraftEndpoint();
    final releaseLookup = Completer<void>();
    var holdLookup = false;
    final state = testState(
      withAccount: true,
      onDraftRequest: (request) async {
        if (holdLookup && request.url.path.endsWith('/drafts')) {
          await releaseLookup.future;
        }
        return endpoint.call(request);
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await DraftSync(state, chatKey, contactEmail: 'sender@example.test').save(
      {'accountId': 'account', 'subject': '本机草稿主题', 'bodyText': '本机草稿预览'},
      [],
      meaningful: true,
    );
    endpoint.drafts.clear();
    holdLookup = true;

    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人'));
    await tester.pumpAndSettle();
    final input = find.widgetWithText(TextField, '输入消息，将以邮件发送…');
    final preview = tester.widget<TextField>(input);
    final previewText = preview.controller!.text;
    final canEditDuringLookup = preview.enabled;
    await tester.tap(find.byTooltip('展开邮件选项'));
    await tester.pump();
    final subject = find.byWidgetPredicate(
      (widget) => widget is TextField && widget.decoration?.prefixText == '主题  ',
    );
    expect(tester.widget<TextField>(subject).controller!.text, '本机草稿主题');

    releaseLookup.complete();
    await tester.pumpAndSettle();
    expect(previewText, '本机草稿预览');
    expect(canEditDuringLookup, isFalse);
    final restored = tester.widget<TextField>(input);
    expect(restored.controller!.text, isEmpty);
    expect(restored.enabled, isTrue);
    expect(
      tester.widget<TextField>(subject).controller!.text,
      conversationJson['lastSubject'],
    );
  });

  testWidgets('a local edit is writable while its remote draft lookup runs', (
    tester,
  ) async {
    final endpoint = DraftEndpoint();
    final started = Completer<void>(), release = Completer<void>();
    final lookup = Completer<void>(), releaseLookup = Completer<void>();
    var lookups = 0;
    var holdUpload = false;
    final state = testState(
      withAccount: true,
      onDraftRequest: (request) async {
        if (holdUpload && request.url.path.endsWith('/drafts')) {
          lookups++;
          if (!lookup.isCompleted) lookup.complete();
          await releaseLookup.future;
        }
        if (holdUpload && request.method == 'PUT' && !started.isCompleted) {
          started.complete();
          await release.future;
        }
        return endpoint.call(request);
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final sync = DraftSync(state, chatKey, contactEmail: 'sender@example.test');
    final data = {'accountId': 'account', 'bodyText': '已同步的草稿'};
    final files = [DraftAttachment('fixture', filename, fixtureBytes)];
    await sync.save(data, files, meaningful: true);
    endpoint.offline = true;
    await sync.save({...data, 'bodyText': '离线编辑的草稿'}, files, meaningful: true);
    endpoint.offline = false;
    holdUpload = true;

    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人'));
    final input = find.widgetWithText(TextField, '输入消息，将以邮件发送…');
    try {
      await tester.pumpAndSettle();
      expect(lookup.isCompleted, isTrue);
      final field = tester.widget<TextField>(input);
      expect(field.controller!.text, '离线编辑的草稿');
      expect(field.enabled, isTrue);
      expect(find.textContaining(filename), findsOneWidget);
      await tester.enterText(input, '恢复后继续写');
      await tester.pump(const Duration(milliseconds: 400));
      expect(started.isCompleted, isFalse);
      expect(
        await state.storage.cached(state.scope, chatKey),
        containsPair('bodyText', '恢复后继续写'),
      );
      await tester.enterText(input, '查询期间再次编辑');
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        await state.storage.cached(state.scope, chatKey),
        containsPair('bodyText', '查询期间再次编辑'),
      );
      releaseLookup.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(started.isCompleted, isTrue);
      expect(lookups, 1);
      await tester.enterText(input, '上传期间继续写');
      await tester.pump(const Duration(milliseconds: 400));
    } finally {
      if (!releaseLookup.isCompleted) releaseLookup.complete();
      release.complete();
      await tester.pumpAndSettle();
    }
    expect(endpoint.drafts.values.single['content']['bodyText'], '上传期间继续写');
    expect(endpoint.uploads, 1);
    expect(endpoint.files.values.single, fixtureBytes);
  });

  testWidgets('a legacy draft is editable during its first upload', (
    tester,
  ) async {
    final endpoint = DraftEndpoint();
    final upload = Completer<void>(), release = Completer<void>();
    final state = testState(
      withAccount: true,
      conversationFixtures: [
        {
          ...conversationJson,
          'legacyConversationIds': {'account': ['legacy-thread']},
        },
      ],
      onDraftRequest: (request) async {
        if (request.method == 'PUT' && !upload.isCompleted) {
          upload.complete();
          await release.future;
        }
        return endpoint.call(request);
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await state.storage.cache(state.scope, 'chat-draft:legacy-thread', {
      'accountId': 'account',
      'bodyText': '已有的旧草稿',
    });
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人'));
    await tester.pumpAndSettle();
    final input = find.widgetWithText(TextField, '输入消息，将以邮件发送…');
    try {
      expect(upload.isCompleted, isTrue);
      final field = tester.widget<TextField>(input);
      expect(field.controller!.text, '已有的旧草稿');
      expect(field.enabled, isTrue);
      await tester.enterText(input, '上传期间继续写');
      await tester.pump(const Duration(milliseconds: 400));
      expect(endpoint.drafts, isEmpty);
    } finally {
      release.complete();
      await tester.pumpAndSettle();
    }
    expect(endpoint.drafts.values.single['content']['bodyText'], '上传期间继续写');
    expect(await state.storage.cached(state.scope, 'chat-draft:legacy-thread'), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('closing the draft list cancels its active read', (tester) async {
    final started = <String>[], aborted = <String>[];
    final release = Completer<void>();
    var opens = 0;
    final state = AppState(MemoryStorage())
      ..homeMode = 'chat'
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final path = request.url.pathSegments.last;
          started.add(path);
          if (path == 'drafts' && ++opens == 2) {
            final response = jsonResponse(null, 500);
            return http.StreamedResponse(Stream.value(response.bodyBytes), 500);
          }
          final abort = (request as http.AbortableRequest).abortTrigger!;
          await Future.any<void>([
            abort.then((_) => aborted.add(path)),
            release.future,
          ]);
          throw http.RequestAbortedException(request.url);
        }),
      )
      ..authenticated = true
      ..starting = false
      ..accounts = [MailAccount.fromJson(accountJson)];
    addTearDown(state.dispose);
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    try {
      for (final path in ['drafts', 'capabilities']) {
        final previousOpens = opens;
        await tester.tap(find.byTooltip('同步草稿'));
        expect(opens, previousOpens + 1);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(started.last, path);
        await tester.tap(find.widgetWithText(TextButton, '关闭'));
        await tester.pump(const Duration(milliseconds: 10));
        expect(find.byType(AlertDialog, skipOffstage: false), findsOneWidget);
        expect(aborted, contains(path));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
      expect(started, ['drafts', 'drafts', 'capabilities']);
    } finally {
      release.complete();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets(
    'reopening the draft list previews and revalidates saved summaries',
    (tester) async {
      const etag = 'W/"mailisle-drafts-fixture"';
      final checks = <String?>[];
      final release = Completer<void>();
      var status = 304;
      final state = testState(
        withAccount: true,
        onDraftRequest: (request) async {
          final validator = request.headers['if-none-match'];
          checks.add(validator);
          if (validator == etag) {
            await release.future;
            return status == 304
                ? http.Response('', 304)
                : jsonResponse(null, status);
          }
          final response = jsonResponse({
            'drafts': [
              {
                'id': 'fixture-draft',
                'slot': 'draft',
                'revision': 'fixture-revision',
                'accountId': 'account',
                'subject': '同步中的草稿',
                'recipient': '',
                'updatedAt': 1790000000000,
              },
            ],
          });
          return http.Response.bytes(
            response.bodyBytes,
            200,
            headers: {...response.headers, 'etag': etag},
          );
        },
      );
      addTearDown(state.dispose);
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.tap(find.byTooltip('同步草稿'));
      await tester.pumpAndSettle();
      final draft = find.widgetWithText(ListTile, '同步中的草稿');
      expect(draft, findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '关闭'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('同步草稿'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(checks, [null, etag]);
      expect(tester.widget<ListTile>(draft).onTap, isNotNull);
      expect(
        (tester.widget<ListTile>(draft).trailing as IconButton).onPressed,
        isNull,
      );
      expect(find.byType(LinearProgressIndicator), findsOneWidget);

      release.complete();
      await tester.pumpAndSettle();
      expect(tester.widget<ListTile>(draft).onTap, isNotNull);
      await tester.tap(find.widgetWithText(TextButton, '刷新'));
      await tester.pumpAndSettle();
      expect(checks, [null, etag, etag]);
      expect(tester.widget<ListTile>(draft).onTap, isNotNull);

      final refresh = find.widgetWithText(TextButton, '刷新');
      status = 503;
      await tester.tap(refresh);
      await tester.pumpAndSettle();
      expect(find.textContaining('正在显示上次的草稿列表'), findsOneWidget);
      expect(tester.widget<ListTile>(draft).onTap, isNotNull);
      expect(
        (tester.widget<ListTile>(draft).trailing as IconButton).onPressed,
        isNull,
      );

      status = 304;
      await tester.tap(refresh);
      await tester.pumpAndSettle();
      expect(find.textContaining('正在显示上次的草稿列表'), findsNothing);
      expect(
        (tester.widget<ListTile>(draft).trailing as IconButton).onPressed,
        isNotNull,
      );

      status = 403;
      await tester.tap(refresh);
      await tester.pumpAndSettle();
      expect(draft, findsNothing);
      expect(find.textContaining('正在显示上次的草稿列表'), findsNothing);

      status = 304;
      await tester.tap(refresh);
      await tester.pumpAndSettle();
      expect(checks.last, isNull);
      expect(draft, findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('confirmed deletion leaves other drafts usable during refresh', (
    tester,
  ) async {
    Json summary(String id, String subject) => {
      'id': id,
      'slot': 'draft',
      'revision': 'fixture-revision',
      'accountId': 'account',
      'subject': subject,
      'recipient': '',
      'updatedAt': 1790000000000,
    };
    final removed = summary('removed', '已放弃的草稿');
    final kept = summary('kept', '继续编辑的草稿');
    final release = Completer<void>();
    final validators = <String?>[];
    final deleted = <String>[];
    final state = testState(
      withAccount: true,
      onDraftRequest: (request) async {
        if (request.method == 'DELETE') {
          deleted.add(request.url.pathSegments.last);
          return jsonResponse(true);
        }
        validators.add(request.headers['if-none-match']);
        final first = validators.length == 1;
        if (!first) await release.future;
        final response = jsonResponse({'drafts': [if (first) removed, kept]});
        return http.Response.bytes(response.bodyBytes, 200, headers: {
          ...response.headers,
          'etag': 'W/"mailisle-drafts-${first ? 'initial' : 'updated'}"',
        });
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    DraftSummary? opened;
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => opened = await showDraftList(context),
              child: const Text('打开草稿列表'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开草稿列表'));
    await tester.pumpAndSettle();
    final oldRow = find.widgetWithText(ListTile, '已放弃的草稿');
    final remainingRow = find.widgetWithText(ListTile, '继续编辑的草稿');
    try {
      await tester.tap(find.descendant(
        of: oldRow,
        matching: find.byTooltip('放弃这版草稿'),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '放弃草稿'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(deleted, ['removed']);
      expect(validators, [null, null]);
      expect(oldRow, findsNothing);
      expect(tester.widget<ListTile>(remainingRow).onTap, isNotNull);
      await tester.tap(remainingRow);
      await tester.pumpAndSettle();
      expect(opened?.id, 'kept');
    } finally {
      release.complete();
      await tester.pumpAndSettle();
    }
  });

  testWidgets(
    'a desktop opens the autosaved phone draft and its attachment from the draft list',
    (tester) async {
      final endpoint = DraftEndpoint();
      final restoreRequested = Completer<void>();
      final releaseRestore = Completer<void>();
      final attachmentRequested = Completer<void>();
      final releaseAttachment = Completer<void>();
      final releaseList = Completer<void>();
      var holdDraftList = false;
      addTearDown(() {
        if (!releaseList.isCompleted) releaseList.complete();
        if (!releaseRestore.isCompleted) releaseRestore.complete();
        if (!releaseAttachment.isCompleted) releaseAttachment.complete();
      });
      final desktopReads = <String>[];
      final phoneStorage = CountingDraftStorage();
      final phone = testState(
        storage: phoneStorage,
        withAccount: true,
        onDraftRequest: endpoint.call,
      );
      final desktop = testState(
        withAccount: true,
        onDraftRequest: (request) async {
          if (request.method == 'GET') desktopReads.add(request.url.path);
          if (request.method == 'GET' &&
              request.url.path.endsWith('/drafts') &&
              holdDraftList) {
            await releaseList.future;
          }
          if (request.method == 'GET' &&
              request.url.pathSegments.length == 4 &&
              !restoreRequested.isCompleted) {
            restoreRequested.complete();
            await releaseRestore.future;
          }
          if (request.method == 'GET' &&
              request.url.pathSegments.contains('files')) {
            if (!attachmentRequested.isCompleted) attachmentRequested.complete();
            await releaseAttachment.future;
          }
          return endpoint.call(request);
        },
      );
      for (final state in [phone, desktop]) {
        await state.start();
        await state.authenticate('tester', 'test-password-long');
      }
      await phone.storage.cacheDraft(
        phone.scope,
        chatKey,
        {
          'accountId': 'account',
          'from': 'alice@example.test',
          'inReplyTo': '<draft-thread@example.test>',
        },
        [DraftAttachment('fixture', filename, fixtureBytes)],
      );
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpWidget(
        MailIsleApp(
          key: const ValueKey('phone'),
          state: phone,
          autoSync: false,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('测试发件人'));
      await tester.pumpAndSettle();
      final input = find.widgetWithText(TextField, '输入消息，将以邮件发送…');
      await tester.enterText(input, '手机写到一半');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(endpoint.drafts.values.single['content']['bodyText'], '手机写到一半');
      expect(endpoint.files.values.single, fixtureBytes);
      expect(endpoint.uploads, 1);

      final savedWrites = phoneStorage.draftWrites;
      tester.widget<TextField>(input).controller!.selection =
          const TextSelection.collapsed(offset: 1);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(phoneStorage.draftWrites, savedWrites);

      tester.view.physicalSize = const Size(1200, 900);
      await tester.pumpWidget(
        MailIsleApp(
          key: const ValueKey('desktop'),
          state: desktop,
          autoSync: false,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('同步草稿'));
      await tester.pumpAndSettle();
      holdDraftList = true;
      await tester.tap(find.widgetWithText(TextButton, '刷新'));
      await tester.pump();
      expect(find.textContaining('手机写到一半'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, '刷新'))
            .onPressed,
        isNull,
      );
      await tester.tap(find.textContaining('手机写到一半'));
      await tester.pumpAndSettle();
      expect(restoreRequested.isCompleted, isTrue);
      expect(releaseList.isCompleted, isFalse);
      releaseList.complete();
      expect(desktopReads, [
        '/api/v1/drafts',
        '/api/v1/drafts',
        '/api/v1/drafts/${endpoint.drafts.keys.single}',
      ]);
      expect(find.text('收到的聊天消息'), findsOneWidget);
      expect(tester.widget<TextField>(input).enabled, isFalse);

      releaseRestore.complete();
      await tester.pumpAndSettle();
      expect(attachmentRequested.isCompleted, isTrue);
      expect(tester.widget<TextField>(input).controller!.text, '手机写到一半');
      expect(tester.widget<TextField>(input).enabled, isFalse);
      expect(find.textContaining(filename), findsNothing);

      releaseAttachment.complete();
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(input).enabled, isTrue);
      expect(find.textContaining(filename), findsOneWidget);
      await tester.enterText(input, '在电脑上继续写');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(endpoint.drafts.values.single['content']['bodyText'], '在电脑上继续写');
      expect(
        endpoint.drafts.values.single['content']['inReplyTo'],
        '<draft-thread@example.test>',
      );
      expect(endpoint.uploads, 1);
      expect(endpoint.files.values.single, fixtureBytes);
    },
  );

  for (final preparing in [false, true]) {
    test(
      'draft edits store content and the pending revision together ($preparing)',
      () async {
        final endpoint = DraftEndpoint();
        final storage = CountingDraftStorage();
        final upload = Completer<Json>();
        final releaseUpload = Completer<void>();
        var holdUpdate = false;
        final state = testState(
          storage: storage,
          withAccount: true,
          onDraftRequest: (request) async {
            if (holdUpdate && request.method == 'PUT') {
              upload.complete(jsonDecode(request.body) as Json);
              await releaseUpload.future;
            }
            return endpoint.call(request);
          },
        );
        addTearDown(state.dispose);
        await state.start();
        await state.authenticate('tester', 'fixture-password');
        final sync = DraftSync(state, 'draft');
        final files = [DraftAttachment('fixture', filename, fixtureBytes)];
        const original = {'accountId': 'account', 'bodyText': '开始写信'};
        await sync.save(original, files, meaningful: true);
        final before = storage.draftWrites;

        holdUpdate = true;
        const body = '继续编辑正文';
        final edited = {...original, 'bodyText': body};
        final saving = preparing
            ? sync.prepare(edited, files)
            : sync.save(edited, files, meaningful: true);
        try {
          final request = await upload.future.timeout(const Duration(seconds: 2));
          final cached = await storage.cached(state.scope, sync.localKey) as Json;
          expect(cached['bodyText'], body);
          expect(cached['_draftSync']['pending'], request['revision']);
          expect(request['reuseFiles'], isTrue);
          final storedFiles = await storage.draftAttachments(
            state.scope,
            sync.localKey,
          );
          expect(storedFiles.single.bytes, fixtureBytes);
          expect(storage.draftWrites - before, 1);
        } finally {
          releaseUpload.complete();
          await saving;
        }
        final committed = await storage.cached(state.scope, sync.localKey) as Json;
        expect(committed['_draftSync']['pending'], isNull);
        expect(
          committed['_draftSync']['revision'],
          endpoint.drafts.values.single['summary']['revision'],
        );
        expect(storage.draftWrites - before, 2);
      },
    );
  }

  test('queued draft edits coalesce without passing send preparation', () async {
    final endpoint = DraftEndpoint();
    final storage = CountingDraftStorage();
    final firstUpload = Completer<void>();
    final releaseUpload = Completer<void>();
    final edits = <String>[];
    final state = testState(
      storage: storage,
      withAccount: true,
      onDraftRequest: (request) async {
        final response = endpoint.call(request);
        if (request.method == 'PUT') {
          edits.add(
            endpoint.drafts.values.single['content']['bodyText'] as String,
          );
          if (edits.length == 1) {
            firstUpload.complete();
            await releaseUpload.future;
          }
        }
        return response;
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final sync = DraftSync(state, 'draft');
    final files = [DraftAttachment('fixture', filename, fixtureBytes)];
    Json data(String body) => {'accountId': 'account', 'bodyText': body};
    Future<void> save(String body) =>
        sync.save(data(body), files, meaningful: true);

    final first = save('first');
    try {
      await firstUpload.future.timeout(const Duration(seconds: 2));
      final intermediate = save('intermediate');
      final latest = save('latest');
      final prepared = sync.prepare(data('latest'), files);
      final next = save('after prepare');
      releaseUpload.complete();
      final reference = await prepared;
      await Future.wait([first, intermediate, latest, next]);

      expect(reference, isNotNull);
      expect(edits, ['first', 'latest', 'after prepare']);
      expect(endpoint.uploads, 1);
      final cached =
          await state.storage.cached(state.scope, sync.localKey) as Json;
      expect(cached['bodyText'], 'after prepare');
      expect(endpoint.files.values.single, fixtureBytes);

      final writes = storage.draftWrites;
      final current = await sync.prepare(data('after prepare'), files);
      expect(current?.revision, cached['_draftSync']['revision']);
      expect(storage.draftWrites, writes);

      await sync.save({
        ...data('after prepare'),
        'requestId': current!.revision,
        'status': 'SENDING',
      }, files, meaningful: true);
      final sending = await storage.cached(state.scope, sync.localKey) as Json;
      expect(sending['status'], 'SENDING');
      expect(sending['requestId'], current.revision);
      expect(storage.draftWrites, writes + 1);
    } finally {
      if (!releaseUpload.isCompleted) releaseUpload.complete();
      await first;
    }
  });

  test(
    'an unconfirmed attachment upload retries with the same revision',
    () async {
      final endpoint = DraftEndpoint()..interruptNextWrite = true;
      final storage = CountingDraftStorage();
      final state = testState(
        storage: storage,
        withAccount: true,
        onDraftRequest: endpoint.call,
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final sync = DraftSync(state, 'draft');
      final data = {'accountId': 'account', 'bodyText': '等待附件上传'};
      final files = [DraftAttachment('fixture', filename, fixtureBytes)];

      await sync.save(data, files, meaningful: true);
      final pending = endpoint.multipartRevisions.single;
      expect(endpoint.drafts, isEmpty);
      expect(sync.needsSync, isTrue);
      final beforeRetry = storage.draftWrites;

      await sync.save(data, files, meaningful: true);
      expect(endpoint.multipartRevisions, [pending, pending]);
      expect(endpoint.drafts.values.single['summary']['revision'], pending);
      expect(endpoint.files.values.single, fixtureBytes);
      expect(sync.needsSync, isFalse);
      expect(storage.draftWrites - beforeRetry, 2);
    },
  );

  test(
    'an offline edit survives a restart and a conflicting remote edit',
    () async {
      final endpoint = DraftEndpoint();
      final a = testState(withAccount: true, onDraftRequest: endpoint.call);
      final b = testState(withAccount: true, onDraftRequest: endpoint.call);
      for (final state in [a, b]) {
        await state.start();
        await state.authenticate('tester', 'test-password-long');
      }
      final one = DraftSync(a, 'draft'), two = DraftSync(b, 'draft');
      final data = {
        'accountId': 'account',
        'subject': '冲突测试',
        'bodyText': '原文',
      };
      final files = [DraftAttachment('fixture', filename, fixtureBytes)];
      endpoint.loseNextWriteResponse = true;
      await one.save(data, files, meaningful: true);
      expect(one.needsSync, isTrue);
      // Retrying a write whose response was lost keeps the original draft ID.
      final lists = endpoint.draftLists;
      await one.save(data, files, meaningful: true);
      expect(endpoint.draftLists, lists + 1);
      expect(endpoint.detailReads, 0);
      expect(endpoint.drafts, hasLength(1));
      expect(endpoint.uploads, 1);
      expect(endpoint.multipartRevisions, hasLength(1));
      final restored = (await two.restore())!;
      expect(restored.files.single.bytes, fixtureBytes);
      endpoint.offline = true;
      await one.save({...data, 'bodyText': '手机离线改动'}, files, meaningful: true);
      endpoint.offline = false;
      await two.save(
        {...restored.data, 'bodyText': '电脑改动'},
        restored.files,
        meaningful: true,
      );
      final restarted = DraftSync(a, 'draft');
      expect((await restarted.restore())!.data['bodyText'], '手机离线改动');
      expect(restarted.forked, isTrue);
      expect(
        endpoint.drafts.values.map((row) => row['content']['bodyText']),
        unorderedEquals(['电脑改动', '手机离线改动']),
      );
      expect(
        endpoint.files.values.every(
          (bytes) => base64Encode(bytes) == base64Encode(fixtureBytes),
        ),
        isTrue,
      );
    },
  );

  test(
    'restoring a pending attachment uses the revision in the loaded list',
    () async {
      final endpoint = DraftEndpoint()..loseNextWriteResponse = true;
      final state = testState(withAccount: true, onDraftRequest: endpoint.call);
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final data = {'accountId': 'account', 'bodyText': '恢复待确认版本'};
      final files = [DraftAttachment('fixture', filename, fixtureBytes)];
      final original = DraftSync(state, 'draft');
      await original.save(data, files, meaningful: true);
      expect(original.needsSync, isTrue);
      final lists = endpoint.draftLists;

      final restarted = DraftSync(state, 'draft');
      final recovered = (await restarted.restore())!;
      expect(recovered.data['bodyText'], data['bodyText']);
      expect(recovered.files.single.bytes, fixtureBytes);
      expect(endpoint.draftLists, lists + 1);
      expect(endpoint.detailReads, 0);
      expect(endpoint.multipartRevisions, hasLength(1));
      expect(restarted.needsSync, isFalse);
    },
  );
}
