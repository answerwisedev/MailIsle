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
import 'package:mailisle/main.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/storage/client_storage.dart' show conversationCacheKey;
import 'package:mailisle/ui/conversation_pane.dart';
import 'package:mailisle/ui/mail_shell.dart';
import 'package:mailisle/ui/oauth_dialog.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

Future<void> saveFixtureSession(AppState state) async {
  final url = defaultServerUrl();
  await state.storage.setToken(url, 'test-session');
  await state.storage.setPreference(
    'owner:$url',
    jsonEncode({
      'id': 'owner',
      'username': 'tester',
      'expiresAt': DateTime.now()
          .add(const Duration(days: 1))
          .millisecondsSinceEpoch,
    }),
  );
}

class DelayedStartupStorage extends MemoryStorage {
  final readingCache = Completer<void>();
  final releaseCache = Completer<void>();
  final batches = <List<String>>[];
  Completer<void>? releaseAccountWrite;
  int accountWrites = 0;

  @override
  Future<void> cache(String scope, String key, dynamic value) async {
    if (key == 'accounts') {
      accountWrites++;
      await releaseAccountWrite?.future;
    }
    await super.cache(scope, key, value);
  }

  @override
  Future<Map<String, dynamic>> cachedEntries(
    String scope,
    List<String> keys,
  ) async {
    batches.add(keys);
    if (!readingCache.isCompleted) {
      readingCache.complete();
      await releaseCache.future;
    }
    return super.cachedEntries(scope, keys);
  }
}

class DelayedSessionStorage extends MemoryStorage {
  final readingOwner = Completer<void>();
  final releaseToken = Completer<void>();

  @override
  Future<String?> token(String server) async {
    await releaseToken.future;
    return super.token(server);
  }

  @override
  Future<String?> preference(String key) {
    if (key.startsWith('owner:') && !readingOwner.isCompleted) {
      readingOwner.complete();
    }
    return super.preference(key);
  }
}

class TrackingConversationStorage extends MemoryStorage {
  int conversationWrites = 0;
  bool failNextConversationWrite = false;
  Future<void> Function()? beforeConversationWrite;

  @override
  Future<void> cache(String scope, String key, dynamic value) async {
    if (key == 'contact-conversations-v1') {
      conversationWrites++;
      if (failNextConversationWrite) {
        failNextConversationWrite = false;
        throw StateError('fixture cache write failed');
      }
      final beforeWrite = beforeConversationWrite;
      if (beforeWrite != null) await beforeWrite();
    }
    await super.cache(scope, key, value);
  }
}

void main() {
  testWidgets('startup is visible while local storage is still opening', (
    tester,
  ) async {
    final startup = Completer<AppState>();
    final state = testState();
    addTearDown(state.dispose);
    await state.start();
    await tester.pumpWidget(MailIsleStartup(startup: startup.future));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byType(MailIsleApp), findsNothing);

    startup.complete(state);
    await tester.pumpAndSettle();
    expect(
      tester.widget<MailIsleApp>(find.byType(MailIsleApp)).state,
      same(state),
    );
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('startup shows local storage errors after the loading view', (
    tester,
  ) async {
    final startup = Completer<AppState>();
    await tester.pumpWidget(MailIsleStartup(startup: startup.future));
    startup.completeError(StateError('fixture storage error'));
    await tester.pumpAndSettle();
    expect(find.textContaining('无法初始化本地存储'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  test(
    'startup reads saved owner metadata while waiting for the secure token',
    () async {
      final storage = DelayedSessionStorage();
      var sessionRequests = 0;
      final state = testState(
        storage: storage,
        onAuthMe: () async {
          sessionRequests++;
          return jsonResponse({'id': 'owner', 'username': 'tester'});
        },
      );
      addTearDown(state.dispose);
      await saveFixtureSession(state);

      final startup = state.start();
      try {
        await storage.readingOwner.future.timeout(const Duration(seconds: 2));
        expect(sessionRequests, 0);
      } finally {
        storage.releaseToken.complete();
        await startup;
      }
      expect(sessionRequests, 1);
      expect(state.authenticated, isTrue);
    },
  );

  for (final (method, path, prompt, abortsRequest) in [
    ('GET', '/conversations', '请求超时，请稍后重试', true),
    ('POST', '/conversations/history', '请求超时，请稍后重试', true),
    ('GET', '/messages/fixture/attachments/1', '附件下载超时，请重试', true),
    ('POST', '/send', '发信请求超时，请先查询发送状态，勿重复提交', false),
  ]) {
    testWidgets('$path shares a timeout across headers and body', (
      tester,
    ) async {
      final headers = Completer<http.StreamedResponse>();
      var requests = 0;
      var aborted = false, bodyCancelled = false;
      final body = StreamController<List<int>>(
        onCancel: () => bodyCancelled = true,
      );
      final bodyDone = body.done;
      final client = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) {
          requests++;
          if (request case http.AbortableRequest(:final abortTrigger?)) {
            unawaited(abortTrigger.then((_) => aborted = true));
          }
          return headers.future;
        }),
      );
      addTearDown(client.close);
      ApiFailure? failure;
      final downloading = path.contains('/attachments/');
      final timeout = Duration(seconds: downloading ? 35 : 5);
      final response = downloading
          ? client.downloadFile(path)
          : client.request(
              method,
              path,
              timeout: timeout,
              abortTrigger: path.endsWith('/history')
                  ? Completer<void>().future
                  : null,
            );
      final request = response.then<void>(
        (_) {},
        onError: (Object error) {
          failure = error as ApiFailure;
        },
      );

      await tester.pump(timeout - const Duration(seconds: 1));
      headers.complete(http.StreamedResponse(body.stream, 200));
      await tester.pump();
      body.add(utf8.encode('{"code":0,"data":'));
      await tester.pump(const Duration(seconds: 1));
      try {
        expect(failure?.message, prompt);
        expect(requests, 1);
        expect(aborted, abortsRequest);
        expect(bodyCancelled, isTrue);
      } finally {
        unawaited(body.close());
        await bodyDone;
        await request;
      }
    });
  }

  test('cancelling a history request stops reading a partial body', () async {
    final abort = Completer<void>();
    final listening = Completer<void>();
    var cancelled = false;
    final body = StreamController<List<int>>(
      onListen: listening.complete,
      onCancel: () => cancelled = true,
    );
    final client = ApiClient(
      'https://mail.example.test',
      client: MockClient.streaming(
        (_, _) async => http.StreamedResponse(body.stream, 200),
      ),
    );
    addTearDown(client.close);
    addTearDown(body.close);
    final request = client.request(
      'POST',
      '/conversations/history',
      abortTrigger: abort.future,
    );
    final failure = expectLater(request, throwsA(isA<ApiFailure>()));
    await listening.future;
    body.add(utf8.encode('{"code":0,"data":['));
    abort.complete();
    await failure;
    expect(cancelled, isTrue);
  });

  test('a late cancellation does not reach completed downloads', () async {
    final abort = Completer<void>();
    var transportAborts = 0;
    final client = ApiClient(
      'https://mail.example.test',
      client: MockClient.streaming((request, _) async {
        final trigger = (request as http.AbortableRequest).abortTrigger!;
        unawaited(trigger.then((_) => transportAborts++));
        return http.StreamedResponse(Stream.value([1, 2, 3]), 200);
      }),
    );
    addTearDown(client.close);

    expect(
      await client.attachment('fixture', '1', abortTrigger: abort.future),
      [1, 2, 3],
    );
    abort.complete();
    await Future<void>.delayed(Duration.zero);
    expect(transportAborts, 0);
  });

  test(
    'HTML proxy errors retain the HTTP status and a retry message',
    () async {
      final client = ApiClient(
        'https://mail.example.test',
        client: MockClient(
          (_) async => http.Response('<html>Bad Gateway</html>', 502),
        ),
      );
      addTearDown(client.close);
      await expectLater(
        client.request('GET', '/conversations'),
        throwsA(
          isA<ApiFailure>()
              .having((e) => e.status, 'status', 502)
              .having((e) => e.connectionUnavailable, 'unavailable', isTrue)
              .having((e) => e.message, 'message', contains('请稍后刷新')),
        ),
      );
    },
  );

  for (final download in [false, true]) {
    testWidgets(
      'cancelled ${download ? 'attachment' : 'JSON'} requests discard late responses',
      (tester) async {
        final headers = Completer<http.StreamedResponse>();
        final abort = Completer<void>();
        var discarded = false;
        final body = StreamController<List<int>>.broadcast(
          onCancel: () => discarded = true,
        );
        final client = ApiClient(
          'https://mail.example.test',
          client: MockClient.streaming((_, _) => headers.future),
        );
        addTearDown(client.close);
        final response = download
            ? client.attachment('fixture', '1', abortTrigger: abort.future)
            : client.request(
                'GET',
                '/conversations',
                abortTrigger: abort.future,
              );
        Object? failure;
        final result = response.then<void>(
          (_) {},
          onError: (Object error) => failure = error,
        );
        try {
          await tester.pump();
          abort.complete();
          await tester.pump();
          expect(failure, isA<ApiFailure>());

          headers.complete(http.StreamedResponse(body.stream, 200));
          await tester.pump();
          expect(discarded, isTrue);
        } finally {
          if (!headers.isCompleted) {
            headers.complete(http.StreamedResponse(body.stream, 200));
            await tester.pump();
          }
          await body.close();
          await result;
        }
      },
    );
  }

  for (final cancel in [false, true]) {
    test(
      'large response decoding keeps cancellation responsive ($cancel)',
      () async {
        final abort = Completer<void>();
        final payload = '邮件🙂' * 75000;
        final response = jsonResponse({'bodyText': payload});
        var readTag = false;
        final client = ApiClient(
          'https://mail.example.test',
          client: MockClient.streaming((_, _) async {
            final body = Stream<List<int>>.multi((stream) {
              stream.addSync(const [0xef, 0xbb, 0xbf]);
              stream.addSync(response.bodyBytes);
              stream.closeSync();
              if (cancel) Timer.run(abort.complete);
            });
            return http.StreamedResponse(
              body,
              200,
              headers: {...response.headers, 'etag': 'W/"fixture"'},
            );
          }),
        );
        addTearDown(client.close);
        final request = client.request(
          'GET',
          '/messages/fixture',
          abortTrigger: abort.future,
          onETag: (tag) => readTag = tag == 'W/"fixture"',
        );
        if (cancel) {
          await expectLater(
            request.then((_) => true),
            throwsA(
              isA<ApiFailure>().having(
                (error) => error.message,
                'message',
                '请求已取消',
              ),
            ),
          );
          expect(readTag, isFalse);
        } else {
          final decoded = await request as Json;
          expect(decoded['bodyText'] == payload, isTrue);
          expect(readTag, isTrue);
        }
      },
    );
  }

  testWidgets('JSON requests reject slow proxy pages from their headers', (
    tester,
  ) async {
    for (final status in [200, 504]) {
      var closedStream = false, aborted = false;
      final body = StreamController<List<int>>.broadcast(
        onCancel: () => closedStream = true,
      );
      final client = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final abort = (request as http.AbortableRequest).abortTrigger!;
          unawaited(abort.then((_) => aborted = true));
          return http.StreamedResponse(
            body.stream,
            status,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }),
      );
      Object? failure;
      final response = client
          .request('GET', '/conversations')
          .then<void>((_) {}, onError: (Object error) => failure = error);
      try {
        await tester.pump();
        expect(
          failure,
          isA<ApiFailure>().having(
            (e) => e.message,
            'diagnostic',
            contains('HTTP $status'),
          ),
        );
        expect(closedStream, isTrue);
        expect(aborted, isTrue);
      } finally {
        await body.close();
        await response;
        client.close();
      }
    }
  });

  for (final status in [200, 504]) {
    testWidgets('attachment downloads reject HTTP $status proxy pages early', (
      tester,
    ) async {
      final file = utf8.encode('<html>真正的附件</html>');
      var proxyPage = true;
      var closedProxyStream = false;
      var aborted = false;
      final body = StreamController<List<int>>.broadcast(
        onCancel: () => closedProxyStream = true,
      );
      final client = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          if (!proxyPage) {
            return http.StreamedResponse(
              Stream.value(file),
              200,
              headers: {'content-type': 'application/octet-stream'},
            );
          }
          final abort = (request as http.AbortableRequest).abortTrigger!;
          unawaited(abort.then((_) => aborted = true));
          return http.StreamedResponse(
            body.stream,
            status,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }),
      );
      addTearDown(client.close);
      Object? failure;
      final download = client
          .attachment('fixture', '1')
          .then<void>((_) {}, onError: (Object error) => failure = error);
      try {
        await tester.pump();
        expect(
          failure,
          isA<ApiFailure>()
              .having((e) => e.status, 'status', status)
              .having(
                (e) => e.temporarilyUnavailable,
                'retryable',
                status == 504,
              ),
        );
        expect(closedProxyStream, isTrue);
        expect(aborted, isTrue);
      } finally {
        await body.close();
        await download;
      }

      proxyPage = false;
      expect(await client.attachment('fixture', '1'), file);
    });
  }

  test(
    'attachment buffering keeps streamed chunks and fits the stated length',
    () async {
      const chunkSize = 48 * 1024;
      const size = 3 * chunkSize;
      var declaredLength = size;
      late StreamController<List<int>> body;
      final client = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming(
          (_, _) async => http.StreamedResponse(
            body.stream,
            200,
            contentLength: declaredLength,
          ),
        ),
      );
      addTearDown(client.close);
      for (final length in [size, size - 1, size + 1]) {
        declaredLength = length;
        final listening = Completer<void>();
        body = StreamController<List<int>>(
          sync: true,
          onListen: listening.complete,
        );
        final download = client.attachment('fixture', '1');
        await listening.future;
        final chunk = Uint8List(chunkSize);
        for (var part = 1; part <= 3; part++) {
          chunk.fillRange(0, chunk.length, part);
          body.add(chunk);
        }
        await body.close();
        final bytes = await download;
        expect(bytes.length, size);
        for (var part = 0; part < 3; part++) {
          expect(
            Uint8List.sublistView(
              bytes,
              part * chunkSize,
              (part + 1) * chunkSize,
            ),
            everyElement(part + 1),
          );
        }
        if (length == size) expect(bytes.buffer.lengthInBytes, size);
      }
    },
  );

  test(
    'remote credentials require HTTPS while emulator loopback is allowed',
    () {
      expect(
        normalizeServerUrl(' https://mail.example.test/ '),
        'https://mail.example.test',
      );
      expect(
        normalizeServerUrl('http://10.0.2.2:8086'),
        'http://10.0.2.2:8086',
      );
      expect(
        () => normalizeServerUrl('http://mail.example.test'),
        throwsA(isA<ApiFailure>()),
      );
      expect(
        () => normalizeServerUrl('https://user:password@mail.example.test'),
        throwsA(isA<ApiFailure>()),
      );
    },
  );
  testWidgets(
    'desktop login and first mailbox onboarding use the real application state',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final state = testState();
      await state.start();
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      expect(find.text('欢迎回到信屿'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.enterText(
        find.widgetWithText(TextFormField, '用户名'),
        'tester',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, '密码'),
        'test-password-long',
      );
      await tester.tap(find.widgetWithText(FilledButton, '登录'));
      await tester.pumpAndSettle();
      expect(find.text('欢迎来到你的信屿'), findsOneWidget);
      expect(state.authenticated, isTrue);
      await tester.tap(find.widgetWithText(FilledButton, '连接邮箱'));
      await tester.pumpAndSettle();
      expect(find.text('连接一个邮箱'), findsOneWidget);
      expect(find.text('密码 / 授权码'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('mobile inbox and account navigation fit a narrow viewport', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final state = testState(withAccount: true);
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();
    expect(find.text('测试发件人'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byTooltip('邮箱设置'));
    await tester.pumpAndSettle();
    expect(find.text('你的信屿'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(Dialog),
        matching: find.textContaining('alice@example.test'),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
  testWidgets('settings keeps server capabilities across account editing', (
    tester,
  ) async {
    var requests = 0;
    final state = testState(
      withAccount: true,
      onCapabilities: () {
        requests++;
        return {'jmap': true, 'interactiveOAuth': true};
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.byTooltip('邮箱设置'));
    await tester.pumpAndSettle();
    expect(requests, 1);
    expect(find.text('JMAP 已启用'), findsOneWidget);
    final heading = find.text('你的信屿');
    final title = tester.widget<Text>(heading);
    state.setFilter('邮件列表的搜索条件');
    await tester.pump();
    expect(tester.widget<Text>(heading), same(title));

    await tester.tap(find.text('连接另一个邮箱'));
    await tester.pumpAndSettle();
    expect(find.text('连接一个邮箱'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭').last);
    await tester.pumpAndSettle();
    expect(find.text('你的信屿'), findsOneWidget);
    expect(find.text('JMAP 已启用'), findsOneWidget);
    expect(requests, 1);
  });

  testWidgets(
    'mobile startup loads conversation cache and defers classic mail',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final list = Completer<http.Response>();
      final session = Completer<http.Response>();
      final inbox = Completer<http.Response>();
      final storage = DelayedStartupStorage();
      var statusRequests = 0, sessionRequests = 0, syncRequests = 0;
      var accountRequests = 0;
      final state = testState(
        storage: storage,
        withAccount: true,
        onSystemStatus: () => statusRequests++,
        onAuthMe: () {
          sessionRequests++;
          return session.future;
        },
        onAccountList: () => accountRequests++,
        onConversationList: () => list.future,
        onInboxList: (_) => inbox.future,
        onSyncReport: () async {
          syncRequests++;
          return {'failures': [], 'warnings': []};
        },
      );
      final url = defaultServerUrl();
      await saveFixtureSession(state);
      await state.storage.cache('$url|owner', 'accounts', [
        {...accountJson, 'name': '旧的邮箱名称'},
      ]);
      await state.storage.cache('$url|owner', 'contact-conversations-v1', [
        conversationJson,
      ]);
      await state.storage.cache('$url|owner', 'inbox:all:INBOX', [
        {...messageJson, 'subject': '经典收件箱缓存'},
      ]);
      final accountWrite = storage.releaseAccountWrite = Completer<void>();

      final startup = state.start();
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pump();
      expect(storage.readingCache.isCompleted, isTrue);
      expect(storage.batches, [
        ['accounts', 'contact-conversations-v1'],
      ]);
      expect(sessionRequests, 1);
      expect(accountRequests, 1);
      expect(syncRequests, 0);
      expect(state.starting, isTrue);
      expect(find.text('测试发件人'), findsNothing);

      session.complete(jsonResponse({'id': 'owner', 'username': 'tester'}));
      await tester.pump();
      expect(accountRequests, 1);
      expect(syncRequests, 1);
      expect(state.accounts.single.name, accountJson['name']);
      expect(find.text('测试发件人'), findsNothing);
      storage.releaseCache.complete();
      await tester.pump();
      final syncsDuringAccountWrite = syncRequests;
      expect(state.accounts.single.name, accountJson['name']);
      expect(find.text('测试发件人'), findsOneWidget);
      expect(statusRequests, 0);

      list.complete(jsonResponse([conversationJson]));
      accountWrite.complete();
      await startup;
      await tester.pumpAndSettle();
      expect(syncsDuringAccountWrite, 1);
      expect(storage.accountWrites, 2);
      expect(state.accounts.single.name, accountJson['name']);
      expect(state.messages, isEmpty);

      await tester.tap(find.byTooltip('邮件视图'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('经典收件箱缓存'), findsOneWidget);
      inbox.complete(
        jsonResponse({
          'messages': [
            {...messageJson, 'subject': '经典收件箱最新结果'},
          ],
          'failures': [],
        }),
      );
      await tester.pumpAndSettle();
      expect(find.text('经典收件箱最新结果'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    },
  );
  for (final manualLogin in [false, true]) {
    test('a late cache cannot replace live accounts or conversations after '
        '${manualLogin ? 'manual login' : 'startup'}', () async {
      final storage = DelayedStartupStorage();
      final state = testState(storage: storage, withAccount: true);
      addTearDown(state.dispose);
      if (manualLogin) {
        await state.start();
      } else {
        await saveFixtureSession(state);
      }
      final scope = '${defaultServerUrl()}|owner';
      await storage.cache(scope, 'accounts', [accountJson]);
      await storage.cache(scope, 'contact-conversations-v1', [
        conversationJson,
      ]);

      final loading = manualLogin
          ? state.authenticate('tester', 'fixture-password')
          : state.start();
      await storage.readingCache.future;
      try {
        await loading.timeout(const Duration(seconds: 2));
        final accounts = state.accounts, conversations = state.conversations;
        expect(accounts.single.name, accountJson['name']);
        expect(conversations.single.title, conversationJson['title']);
        await storage.cache(scope, 'accounts', [
          {...accountJson, 'name': '旧邮箱名称'},
        ]);
        await storage.cache(scope, 'contact-conversations-v1', [
          {...conversationJson, 'title': '旧联系人名称'},
        ]);
        storage.releaseCache.complete();
        await Future<void>.delayed(Duration.zero);
        expect(state.accounts, same(accounts));
        expect(state.conversations, same(conversations));
      } finally {
        if (!storage.releaseCache.isCompleted) storage.releaseCache.complete();
        await loading;
      }
    });
  }

  test(
    'offline startup keeps accounts when the conversation cache is malformed',
    () async {
      final state = testState(
        onAuthMe: () async => throw http.ClientException('fixture offline'),
      );
      addTearDown(state.dispose);
      await saveFixtureSession(state);
      final scope = '${defaultServerUrl()}|owner';
      await state.storage.cache(scope, 'accounts', [accountJson]);
      await state.storage.cache(scope, 'contact-conversations-v1', {
        'items': ['invalid conversation'],
        'etag': 'W/"mailisle-conversations-fixture"',
      });

      await state.start();

      expect(state.authenticated, isTrue);
      expect(state.offline, isTrue);
      expect(state.accounts.single.id, accountJson['id']);
      expect(state.conversations, isEmpty);
    },
  );

  test(
    'startup keeps the cached account list when its client fields match',
    () async {
      final storage = DelayedStartupStorage()..releaseCache.complete();
      final state = testState(storage: storage, withAccount: true);
      addTearDown(state.dispose);
      await saveFixtureSession(state);
      await storage.cache('${defaultServerUrl()}|owner', 'accounts', [
        MailAccount.fromJson(accountJson).toJson(),
      ]);
      List<MailAccount>? firstDisplayed;
      state.addListener(() {
        if (!state.starting && state.accounts.isNotEmpty) {
          firstDisplayed ??= state.accounts;
        }
      });

      await state.start();
      await state.refresh(sync: false);

      expect(state.accounts, same(firstDisplayed));
      expect(storage.accountWrites, 1);
    },
  );

  const conversationTag = 'W/"mailisle-conversations-startup"';
  for (final tagged in [false, true]) {
    test(
      'startup reuses unchanged conversation cache (tagged: $tagged)',
      () async {
        final storage = TrackingConversationStorage();
        final requested = Completer<void>();
        final reply = Completer<http.Response>();
        final state = testState(
          storage: storage,
          withAccount: true,
          onConversationList: () {
            if (!requested.isCompleted) requested.complete();
            return reply.future;
          },
        );
        addTearDown(state.dispose);
        await saveFixtureSession(state);
        final scope = '${defaultServerUrl()}|owner';
        final items = [ChatConversation.fromJson(conversationJson).toJson()];
        await storage.cache(scope, 'accounts', [accountJson]);
        await storage.cache(
          scope,
          conversationCacheKey,
          tagged ? {'items': items, 'etag': conversationTag} : items,
        );

        final startup = state.start();
        late List<ChatConversation> displayed;
        try {
          await requested.future.timeout(const Duration(seconds: 2));
          displayed = state.conversations;
          expect(displayed.single.id, 'chat');
        } finally {
          final response = jsonResponse(items);
          reply.complete(
            http.Response.bytes(
              response.bodyBytes,
              200,
              headers: {...response.headers, 'etag': conversationTag},
            ),
          );
          await startup;
        }
        expect(state.conversations, same(displayed));
        expect(storage.conversationWrites, tagged ? 1 : 2);
        expect(await storage.cached(scope, conversationCacheKey), {
          'items': items,
          'etag': conversationTag,
        });
      },
    );
  }

  test(
    'account validation skips the list payload while sync continues',
    () async {
      final storage = DelayedStartupStorage();
      final validators = <String?>[];
      var syncs = 0, revision = 1;
      final state = AppState(storage)
        ..authenticated = true
        ..api = ApiClient(
          'https://mail.example.test',
          client: MockClient((request) async {
            if (request.url.path.endsWith('/accounts')) {
              final validator = request.headers['if-none-match'];
              validators.add(validator);
              final tag = 'W/"mailisle-accounts-$revision"';
              if (validator == tag) return http.Response('', 304);
              final response = jsonResponse([
                {...accountJson, 'name': '邮箱 $revision'},
              ]);
              return http.Response.bytes(
                response.bodyBytes,
                200,
                headers: {...response.headers, 'etag': tag},
              );
            }
            if (request.url.path.endsWith('/sync')) {
              syncs++;
              return jsonResponse({'failures': [], 'warnings': []});
            }
            return jsonResponse([]);
          }),
        );
      addTearDown(state.dispose);
      await state.refresh(sync: false);
      final original = state.accounts;

      await state.refresh();
      expect(validators, [null, 'W/"mailisle-accounts-1"']);
      expect(state.accounts, same(original));
      expect(storage.accountWrites, 1);
      expect(syncs, 1);

      revision = 2;
      await state.refresh(sync: false);
      expect(state.accounts.single.name, '邮箱 2');
      expect(storage.accountWrites, 2);
      await state.refresh(sync: false);
      expect(validators.last, 'W/"mailisle-accounts-2"');
      expect(storage.accountWrites, 2);
    },
  );

  for (final unreadable in [false, true]) {
    test(
      unreadable
          ? 'a rejected session checks for setup even when its cache cannot be read'
          : 'a rejected session does not publish a late startup cache',
      () async {
        final requests = <String>[];
        final storage = DelayedStartupStorage();
        final state = testState(
          storage: storage,
          initialized: false,
          onSystemStatus: () => requests.add('status'),
          onAuthMe: () async {
            requests.add('session');
            return jsonResponse(null, 401);
          },
        );
        addTearDown(state.dispose);
        await saveFixtureSession(state);
        final scope = '${defaultServerUrl()}|owner';
        await storage.cache(scope, 'accounts', [accountJson]);
        await storage.cache(scope, 'contact-conversations-v1', [
          conversationJson,
        ]);

        final startup = state.start();
        await storage.readingCache.future;
        try {
          await startup.timeout(const Duration(seconds: 2));
        } finally {
          if (unreadable) {
            storage.releaseCache.completeError(StateError('unreadable cache'));
          } else {
            storage.releaseCache.complete();
          }
          await startup;
          await Future<void>.delayed(Duration.zero);
        }

        expect(requests, ['session', 'status']);
        expect(state.authenticated, isFalse);
        expect(state.initialized, isFalse);
        expect(state.accounts, isEmpty);
        expect(state.conversations, isEmpty);
        expect(await state.storage.token(defaultServerUrl()), isNull);
      },
    );
  }
  testWidgets('refresh in the mail view reloads the current list', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var inboxLoads = 0, syncs = 0;
    final firstInbox = Completer<void>();
    final state = testState(
      withAccount: true,
      onInboxList: (_) async {
        final revision = ++inboxLoads;
        if (revision == 1) await firstInbox.future;
        return jsonResponse({
          'messages': [
            {...messageJson, 'subject': '邮件列表版本 $revision'},
          ],
          'failures': [],
        });
      },
      onSyncReport: () async {
        syncs++;
        return {'failures': [], 'warnings': []};
      },
    );
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.byTooltip('邮件视图'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('正在加载邮件…'), findsOneWidget);
    expect(find.text('这里很安静'), findsNothing);
    firstInbox.complete();
    await tester.pumpAndSettle();
    expect(find.text('邮件列表版本 1'), findsOneWidget);

    await tester.tap(find.byTooltip('刷新邮箱'));
    await tester.pumpAndSettle();
    expect(find.text('邮件列表版本 2'), findsOneWidget);
    expect(syncs, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });
  testWidgets('leaving the mail view cancels loads before the exit animation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final release = Completer<void>();
    final aborted = <String>[];
    var inboxLoads = 0, folderLoads = 0;
    final api = ApiClient(
      'https://mail.example.test',
      client: MockClient.streaming((request, _) async {
        final path = request.url.pathSegments.last;
        final isFolderList = path == 'folders';
        final isAccountInbox =
            request.url.queryParameters['accountId'] == 'account';
        final delay = isFolderList
            ? ++folderLoads == 1
            : isAccountInbox && ++inboxLoads == 1;
        if (delay) {
          final abort = (request as http.AbortableRequest).abortTrigger!;
          await Future.any<void>([
            abort.then((_) => aborted.add(path)),
            release.future,
          ]);
          throw http.RequestAbortedException(request.url);
        }
        final response = jsonResponse(
          isFolderList
              ? [
                  {'path': 'Archive', 'name': '已恢复的归档'},
                ]
              : {
                  'messages': [
                    if (isAccountInbox) {...messageJson, 'subject': '已恢复的邮件'},
                  ],
                  'failures': [],
                },
        );
        return http.StreamedResponse(Stream.value(response.bodyBytes), 200);
      }),
    );
    final state = AppState(MemoryStorage())
      ..homeMode = 'chat'
      ..api = api
      ..authenticated = true
      ..starting = false
      ..accounts = [MailAccount.fromJson(accountJson)];
    addTearDown(state.dispose);
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.byTooltip('邮件视图'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('个人邮箱'));
    await tester.pump();
    expect(state.refreshing, isTrue);
    expect((inboxLoads, folderLoads), (1, 1));

    try {
      await tester.pageBack();
      await tester.pump();
      expect(find.byType(MailShell, skipOffstage: false), findsOneWidget);
      expect(aborted, unorderedEquals(['messages', 'folders']));
      expect(state.refreshing, isFalse);
      expect(state.error, isNull);
      expect(find.text('正在加载邮件…', skipOffstage: false), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('邮件视图'));
      await tester.pumpAndSettle();
      expect((inboxLoads, folderLoads), (2, 2));
      expect(find.text('已恢复的归档'), findsOneWidget);
      expect(find.text('已恢复的邮件'), findsOneWidget);
    } finally {
      release.complete();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('replacing or closing a timeline aborts its previous request', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final requests = <Completer<http.StreamedResponse>>[];
    final aborted = <int>[];
    var bodyStarted = false, bodyAborted = false;
    var draftStarted = false, draftAborted = false;
    final api = ApiClient(
      'https://mail.example.test',
      client: MockClient.streaming((request, _) async {
        if (request.url.path.endsWith('/conversations/chat')) {
          final index = requests.length;
          final response = Completer<http.StreamedResponse>();
          requests.add(response);
          if (request case http.AbortableRequest(:final abortTrigger?)) {
            unawaited(
              abortTrigger.then((_) {
                aborted.add(index);
                response.completeError(
                  http.RequestAbortedException(request.url),
                );
              }),
            );
          }
          return response.future;
        }
        if (request.url.path.endsWith('/messages/incoming')) {
          bodyStarted = true;
          await (request as http.AbortableRequest).abortTrigger;
          bodyAborted = true;
          throw http.RequestAbortedException(request.url);
        }
        if (request.url.path.endsWith('/drafts')) {
          draftStarted = true;
          await (request as http.AbortableRequest).abortTrigger;
          draftAborted = true;
          throw http.RequestAbortedException(request.url);
        }
        final response = jsonResponse({'drafts': []});
        return http.StreamedResponse(
          Stream.value(response.bodyBytes),
          response.statusCode,
        );
      }),
    );
    final state = AppState(MemoryStorage())
      ..homeMode = 'chat'
      ..api = api
      ..authenticated = true
      ..starting = false
      ..accounts = [MailAccount.fromJson(accountJson)]
      ..conversations = [ChatConversation.fromJson(conversationJson)];
    addTearDown(state.dispose);
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人'));
    await tester.pump();
    expect(requests, hasLength(1));

    state.conversations = [
      ChatConversation.fromJson({
        ...conversationJson,
        'lastAt': (conversationJson['lastAt'] as int) + 1,
      }),
    ];
    state.syncRevision++;
    state.clearError();
    await tester.pump();
    expect(requests, hasLength(2));
    expect(aborted, [0]);

    final timeline = jsonResponse([
      {...incomingEntryJson, 'detail': null},
    ]);
    requests.last.complete(
      http.StreamedResponse(Stream.value(timeline.bodyBytes), 200),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(bodyStarted, isTrue);
    expect(draftStarted, isTrue);
    state.syncRevision++;
    state.clearError();
    await tester.pump();
    expect(requests, hasLength(3));

    await tester.tap(find.byTooltip('返回对话'));
    await tester.pump();
    expect(find.byType(ChatPane, skipOffstage: false), findsOneWidget);
    expect(aborted, [0, 2]);
    expect(bodyAborted, isTrue);
    expect(draftAborted, isTrue);
    await tester.pump(const Duration(milliseconds: 10));
    expect(find.text('请求已取消', skipOffstage: false), findsNothing);
    await tester.pumpAndSettle();
    expect(find.byType(ChatPane), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('returning to the mail view shows a recent body during refresh', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final pending = Completer<http.Response>();
    final summary = {...messageJson, 'unread': false};
    http.Response detail(String text) => jsonResponse({
      ...incomingDetailJson,
      'summary': summary,
      'bodyText': text,
      'bodyHtml': null,
    });
    var reads = 0;
    final state = testState(
      withAccount: true,
      onInboxList: (_) async => jsonResponse({
        'messages': [summary],
        'failures': [],
      }),
      onInboxMessage: (_) async =>
          ++reads == 1 ? detail('上次读取的正文') : pending.future,
    );
    addTearDown(state.dispose);
    addTearDown(() {
      if (!pending.isCompleted) pending.complete(detail('刚刷新的正文'));
    });
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));

    Future<void> openMail() async {
      await tester.tap(find.byTooltip('邮件视图'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(summary['subject'] as String));
      await tester.pump();
    }

    await openMail();
    await tester.pumpAndSettle();
    expect(find.text('上次读取的正文'), findsOneWidget);
    final mail = MailSummary.fromJson(summary);
    final cachedBody = state.messagePreview(mail)!;
    final media = state.mediaSession(cachedBody);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('上次读取的正文'), findsNothing);
    expect(state.messagePreview(mail), same(cachedBody));
    expect(state.mediaSession(cachedBody), isNot(same(media)));

    await openMail();
    expect(reads, 2);
    expect(find.text('上次读取的正文'), findsOneWidget);
    pending.complete(detail('刚刷新的正文'));
    await tester.pumpAndSettle();
    expect(find.text('刚刷新的正文'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());

    await state.logout(remote: false);
    await state.authenticate('tester', 'fixture-password');
    expect(state.messagePreview(mail), isNull);
  });

  testWidgets('one completed sync reloads the open conversation once', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var lastAt = conversationJson['lastAt'] as int;
    var timelineLoads = 0;
    var serverBusy = false;
    Completer<void>? delayedSync;
    final state = testState(
      withAccount: true,
      onConversationList: () async => jsonResponse([
        {...conversationJson, 'lastAt': lastAt},
      ]),
      onConversationMessages: (_) async {
        timelineLoads++;
        return jsonResponse([incomingEntryJson]);
      },
      onSyncReport: () async {
        await delayedSync?.future;
        if (!serverBusy) lastAt++;
        return {'syncing': serverBusy, 'failures': [], 'warnings': []};
      },
    );
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人'));
    await tester.pumpAndSettle();
    expect(timelineLoads, 1);

    delayedSync = Completer<void>();
    final syncing = state.loadConversations(sync: true);
    await tester.pump();
    await tester.tap(find.byTooltip('刷新对话'));
    await tester.pump();
    final timelineLoadsDuringSync = timelineLoads;
    delayedSync.complete();
    await syncing;
    await tester.pumpAndSettle();
    expect(timelineLoadsDuringSync, 1);
    expect(timelineLoads, 2);

    await tester.tap(find.byTooltip('刷新对话'));
    await tester.pumpAndSettle();
    expect(timelineLoads, 3);

    serverBusy = true;
    await tester.tap(find.byTooltip('刷新对话'));
    await tester.pumpAndSettle();
    expect(timelineLoads, 4);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });
  testWidgets(
    'mail sync finishes before a slow initial conversation snapshot',
    (tester) async {
      final preview = Completer<http.Response>();
      var delayNextList = false;
      var syncRequests = 0;
      final state = testState(
        withAccount: true,
        onConversationList: () async {
          if (delayNextList) {
            delayNextList = false;
            return preview.future;
          }
          return jsonResponse([
            {...conversationJson, 'lastSubject': 'sync-$syncRequests'},
          ]);
        },
        onSyncReport: () async {
          syncRequests++;
          return {'failures': [], 'warnings': []};
        },
      );
      addTearDown(state.dispose);
      addTearDown(() {
        if (!preview.isCompleted) preview.complete(jsonResponse([]));
      });
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final beforeSync = syncRequests, beforeRevision = state.syncRevision;

      state.conversations = [];
      delayNextList = true;
      final refreshing = state.loadConversations(sync: true);
      await tester.pump();
      expect(delayNextList, isFalse);
      expect(syncRequests, beforeSync + 1);
      expect(state.syncingChats, isFalse);
      expect(state.syncRevision, beforeRevision + 1);
      await refreshing;
      final latestSubject = 'sync-$syncRequests';
      expect(state.conversations.single.lastSubject, latestSubject);

      preview.complete(jsonResponse([conversationJson]));
      await tester.pump();
      expect(state.conversations.single.lastSubject, latestSubject);
      final cached = await state.storage.cached(
        state.scope,
        'contact-conversations-v1',
      ) as List;
      expect(cached.single['lastSubject'], latestSubject);
    },
  );
  testWidgets('the final conversation list cancels its in-flight preview', (
    tester,
  ) async {
    final releaseSync = Completer<void>();
    final releasePreview = Completer<void>();
    var listRequests = 0;
    var previewAborted = false;
    final state = AppState(MemoryStorage())
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          http.Response response;
          if (request.url.path.endsWith('/sync')) {
            await releaseSync.future;
            response = jsonResponse({'failures': [], 'warnings': []});
          } else {
            if (++listRequests == 1) {
              final abort = (request as http.AbortableRequest).abortTrigger!;
              await Future.any<void>([
                abort.then((_) {
                  previewAborted = true;
                }),
                releasePreview.future,
              ]);
              throw http.RequestAbortedException(request.url);
            }
            response = jsonResponse([
              {...conversationJson, 'lastSubject': '最终同步结果'},
            ]);
          }
          return http.StreamedResponse(Stream.value(response.bodyBytes), 200);
        }),
      )
      ..authenticated = true
      ..accounts = [MailAccount.fromJson(accountJson)]
      ..conversations = [ChatConversation.fromJson(conversationJson)];
    addTearDown(state.dispose);
    final syncing = state.loadConversations(sync: true);
    try {
      await tester.pump(const Duration(seconds: 3));
      expect(listRequests, 1);
      releaseSync.complete();
      await syncing;
      expect(previewAborted, isTrue);
      expect(listRequests, 2);
      expect(state.conversations.single.lastSubject, '最终同步结果');
      expect(state.error, isNull);
    } finally {
      if (!releaseSync.isCompleted) releaseSync.complete();
      releasePreview.complete();
      await tester.pump();
      await syncing;
    }
  });

  testWidgets('a busy sync reuses the conversation list request in flight', (
    tester,
  ) async {
    final releaseSync = Completer<Json>();
    final releasePreview = Completer<http.Response>();
    final releaseCache = Completer<void>();
    final storage = TrackingConversationStorage();
    const report = {'failures': [], 'warnings': []};
    var busy = false, reads = 0;
    final state = testState(
      storage: storage,
      withAccount: true,
      onSyncReport: () async => busy ? releaseSync.future : report,
      onConversationList: () async {
        if (busy && ++reads == 1) return releasePreview.future;
        return jsonResponse([conversationJson]);
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final revision = state.syncRevision;
    busy = true;
    var refreshCompleted = false, writingCache = false;
    storage.beforeConversationWrite = () {
      writingCache = true;
      return releaseCache.future;
    };
    final refreshing = state.loadConversations(sync: true).then((_) {
      refreshCompleted = true;
    });
    try {
      await tester.pump(const Duration(seconds: 3));
      expect(reads, 1);
      releaseSync.complete({...report, 'syncing': true});
      await tester.pump();
      expect(reads, 1);
      releasePreview.complete(
        jsonResponse([
          {...conversationJson, 'lastSubject': '其他设备同步的邮件'},
        ]),
      );
      await tester.pump();
      expect(state.conversations.single.lastSubject, '其他设备同步的邮件');
      expect(writingCache, isTrue);
      expect(state.syncingChats, isFalse);
      expect(refreshCompleted, isTrue);
    } finally {
      if (!releaseSync.isCompleted) releaseSync.complete(report);
      if (!releasePreview.isCompleted) releasePreview.complete(jsonResponse([]));
      releaseCache.complete();
      await tester.pump();
      await refreshing;
    }
    expect(reads, 1);
    expect(state.conversations.single.lastSubject, '其他设备同步的邮件');
    expect(state.syncRevision, revision);
    expect(state.syncingChats, isFalse);
    final saved =
        await storage.cached(state.scope, 'contact-conversations-v1') as List;
    expect(saved.single['lastSubject'], '其他设备同步的邮件');
  });

  testWidgets(
    'background sync publishes progress before the slow mailbox finishes',
    (tester) async {
      final storage = MemoryStorage();
      var running = false, completed = false, checks = 0, reads = 0;
      var subject = '原来的邮件';
      Json report() => {
        'failures': [],
        'warnings': [],
        'syncing': running && !completed,
        'revision': completed
            ? 3
            : checks > 0
            ? 2
            : 1,
      };
      final state = testState(
        withAccount: true,
        storage: storage,
        onConversationList: () async {
          reads++;
          return jsonResponse([
            {...conversationJson, 'lastSubject': subject},
          ]);
        },
        onSyncReport: () async => report(),
        onSyncStatus: () async {
          checks++;
          subject = completed ? '所有邮箱完成' : '先收到的新邮件';
          return report();
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      running = true;
      final pending = state.loadConversations(sync: true);
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(state.conversations.single.lastSubject, '先收到的新邮件');
      expect(state.syncingChats, isTrue);
      final published = reads;
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(reads, published);
      completed = true;
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      await pending;
      expect(state.syncingChats, isFalse);
      expect(state.conversations.single.lastSubject, '所有邮箱完成');
      expect(
        (await storage.cached(
          state.scope,
          conversationCacheKey,
        ) as List).single['lastSubject'],
        '所有邮箱完成',
      );
    },
  );

  testWidgets('slow initial conversation preview continues while syncing', (
    tester,
  ) async {
    final releasePreview = Completer<http.Response>();
    final releaseSync = Completer<Json>();
    final report = <String, dynamic>{'failures': [], 'warnings': []};
    var waiting = false;
    var listRequests = 0;
    http.Response list(String subject) => jsonResponse([
      {...conversationJson, 'lastSubject': subject},
    ]);
    final state = testState(
      withAccount: true,
      accountFixtures: [
        accountJson,
        {...accountJson, 'id': 'second', 'email': 'second@example.test'},
      ],
      onConversationList: () async {
        if (waiting && ++listRequests == 1) return releasePreview.future;
        return list('最终同步结果');
      },
      onSyncReport: () async => waiting ? releaseSync.future : report,
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    state.conversations = [];
    waiting = true;

    final syncing = state.loadConversations(sync: true);
    try {
      await tester.pump();
      expect(listRequests, 1);
      await tester.pump(const Duration(seconds: 3));
      expect(listRequests, 1);

      releasePreview.complete(list('已缓存的会话'));
      await tester.pump();
      expect(state.conversations.single.lastSubject, '已缓存的会话');
      expect(state.syncingChats, isTrue);

      releaseSync.complete(report);
      await syncing;
      expect(listRequests, 2);
      expect(state.conversations.single.lastSubject, '最终同步结果');
    } finally {
      if (!releasePreview.isCompleted) releasePreview.complete(list('已缓存的会话'));
      if (!releaseSync.isCompleted) releaseSync.complete(report);
      await syncing;
    }
  });

  final changedFirstPreview = ValueVariant<bool>({false, true});
  testWidgets('slow multi-mailbox sync checks for newer results once', (
    tester,
  ) async {
    final releaseSync = Completer<Json>();
    final releaseCache = Completer<void>();
    final storage = TrackingConversationStorage();
    const report = {'failures': [], 'warnings': []};
    var syncing = false;
    var reads = 0;
    var subject = '已有会话';
    final firstChanged = changedFirstPreview.currentValue!;
    final state = testState(
      storage: storage,
      withAccount: true,
      accountFixtures: [
        accountJson,
        {...accountJson, 'id': 'second', 'email': 'second@example.test'},
        if (firstChanged)
          {...accountJson, 'id': 'third', 'email': 'third@example.test'},
      ],
      onConversationList: () async {
        if (syncing) reads++;
        return jsonResponse([
          {...conversationJson, 'lastSubject': subject},
        ]);
      },
      onSyncReport: () async => syncing ? releaseSync.future : report,
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final writes = storage.conversationWrites;
    if (firstChanged) {
      storage.beforeConversationWrite = () => releaseCache.future;
    }

    syncing = true;
    final refresh = state.loadConversations(sync: true);
    try {
      if (firstChanged) subject = '第一个邮箱的新邮件';
      await tester.pump(const Duration(seconds: 3));
      expect(reads, 1);
      expect(state.conversations.single.lastSubject, subject);

      subject = '另一个邮箱的新邮件';
      await tester.pump(const Duration(seconds: 6));
      expect(reads, 2);
      expect(state.conversations.single.lastSubject, subject);
      expect(state.syncingChats, isTrue);
      if (firstChanged) expect(storage.conversationWrites, writes + 1);

      await tester.pump(const Duration(seconds: 12));
      expect(reads, 2);
    } finally {
      releaseCache.complete();
      releaseSync.complete(report);
      await refresh;
    }
    expect(reads, 3);
    expect(state.syncingChats, isFalse);
  }, variant: changedFirstPreview);

  test('sync revalidates the visible list during its cache write', () async {
    const tag = 'W/"mailisle-conversations-preview"';
    final releaseSync = Completer<void>();
    final releaseCache = Completer<void>();
    final writeStarted = Completer<void>();
    final finalRequest = Completer<void>();
    final storage = TrackingConversationStorage()
      ..beforeConversationWrite = () {
        if (!writeStarted.isCompleted) writeStarted.complete();
        return releaseCache.future;
      };
    final validators = <String?>[];
    final state = AppState(storage)
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient((request) async {
          if (request.url.path.endsWith('/sync')) {
            await releaseSync.future;
            return jsonResponse({'failures': [], 'warnings': []});
          }
          expect(request.url.path, '/api/v1/conversations');
          final validator = request.headers['if-none-match'];
          validators.add(validator);
          if (validators.length == 2) finalRequest.complete();
          if (validator == tag) return http.Response('', 304);
          final response = jsonResponse([conversationJson]);
          return http.Response.bytes(
            response.bodyBytes,
            200,
            headers: {...response.headers, 'etag': tag},
          );
        }),
      )
      ..authenticated = true
      ..accounts = [MailAccount.fromJson(accountJson)];
    addTearDown(state.dispose);

    final syncing = state.loadConversations(sync: true);
    const timeout = Duration(seconds: 2);
    try {
      await writeStarted.future.timeout(timeout);
      expect(storage.conversationWrites, 1);
      final preview = state.conversations;
      expect(preview, hasLength(1));

      releaseSync.complete();
      await finalRequest.future.timeout(timeout);
      expect(validators, [null, tag]);
      await syncing.timeout(timeout);
      expect(state.conversations, same(preview));
      expect(state.syncingChats, isFalse);
      expect(storage.conversationWrites, 1);
    } finally {
      if (!releaseSync.isCompleted) releaseSync.complete();
      releaseCache.complete();
      await syncing;
    }
  });

  test('newer syncs skip obsolete queued conversation cache writes', () async {
    final storage = TrackingConversationStorage();
    final writeStarted = Completer<void>();
    final releaseWrite = Completer<void>();
    var latestPublished = Completer<void>();
    var subject = '原有会话';
    final state = testState(
      storage: storage,
      withAccount: true,
      onConversationList: () async => jsonResponse([
        {...conversationJson, 'lastSubject': subject},
      ]),
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final writes = storage.conversationWrites;
    storage.beforeConversationWrite = () async {
      if (writeStarted.isCompleted) return;
      writeStarted.complete();
      await releaseWrite.future;
    };
    state.addListener(() {
      if (!latestPublished.isCompleted &&
          !state.syncingChats &&
          state.conversations.single.lastSubject == subject) {
        latestPublished.complete();
      }
    });

    subject = '第一封新邮件';
    final refreshes = [state.loadConversations(sync: true)];
    const timeout = Duration(seconds: 2);
    try {
      await writeStarted.future.timeout(timeout);
      expect(state.conversations.single.lastSubject, subject);
      expect(state.syncingChats, isFalse);
      for (final next in ['第二封新邮件', '第三封新邮件']) {
        subject = next;
        latestPublished = Completer<void>();
        refreshes.add(state.loadConversations(sync: true));
        await latestPublished.future.timeout(timeout);
      }
      expect(storage.conversationWrites, writes + 1);
    } finally {
      releaseWrite.complete();
      await Future.wait(refreshes);
    }
    final saved =
        await storage.cached(state.scope, 'contact-conversations-v1') as List;
    expect(saved.single['lastSubject'], '第三封新邮件');
    expect(storage.conversationWrites, writes + 2);
  });

  for (final (name, remote) in [
    ('removing a mailbox clears older pending conversation cache data', false),
    (
      'refresh hides a remotely removed mailbox while cache cleanup waits',
      true,
    ),
  ]) {
    test(name, () async {
      final storage = TrackingConversationStorage();
      final writeStarted = Completer<void>();
      final releaseWrite = Completer<void>();
      final serverAccounts = <Json>[accountJson];
      var subject = '已有会话';
      final state = testState(
        storage: storage,
        withAccount: true,
        accountFixtures: serverAccounts,
        onConversationList: () async => serverAccounts.isEmpty
            ? jsonResponse(null, 503)
            : jsonResponse([
                {...conversationJson, 'lastSubject': subject},
              ]),
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      storage.beforeConversationWrite = () {
        writeStarted.complete();
        return releaseWrite.future;
      };

      subject = '移除前的会话';
      final refresh = state.loadConversations();
      Future<void>? removing;
      try {
        await writeStarted.future.timeout(const Duration(seconds: 2));
        serverAccounts.clear();
        removing = remote
            ? state.refresh(sync: false)
            : state.removeAccount('account');
        await Future<void>.delayed(Duration.zero);
        expect(state.accounts, isEmpty);
        expect(state.conversations, isEmpty);
      } finally {
        releaseWrite.complete();
        await refresh;
        await removing;
      }
      expect(
        await storage.cached(state.scope, 'contact-conversations-v1'),
        isEmpty,
      );
    });
  }

  test('another read updates unread counts during a cache write', () async {
    final storage = TrackingConversationStorage();
    final writeStarted = Completer<void>();
    final releaseWrite = Completer<void>();
    var unread = 3;
    final state = testState(
      storage: storage,
      withAccount: true,
      onConversationList: () async => jsonResponse([
        {...conversationJson, 'unreadCount': unread},
      ]),
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final writes = storage.conversationWrites;
    storage.beforeConversationWrite = () async {
      if (writeStarted.isCompleted) return;
      writeStarted.complete();
      await releaseWrite.future;
      throw StateError('fixture older unread count cache write failed');
    };
    try {
      unread = 2;
      await state.conversationBody(ChatEntry.fromJson(incomingEntryJson));
      await writeStarted.future.timeout(const Duration(seconds: 2));
      expect(state.conversations.single.unreadCount, 2);

      unread = 1;
      await state.conversationBody(
        ChatEntry.fromJson({...incomingEntryJson, 'id': 'second-incoming'}),
      );
      await Future<void>.delayed(Duration.zero);
      expect(state.conversations.single.unreadCount, 1);
      expect(storage.conversationWrites, writes + 1);
    } finally {
      releaseWrite.complete();
      await Future<void>.delayed(Duration.zero);
    }
    final saved =
        await storage.cached(state.scope, 'contact-conversations-v1') as List;
    expect(saved.single['unreadCount'], 1);
    expect(state.error, isNull);
  });

  test(
    'an unchanged server conversation list reuses the published snapshot',
    () async {
      final storage = TrackingConversationStorage();
      var unreadCount = 1;
      final state = testState(
        storage: storage,
        withAccount: true,
        onConversationList: () async => jsonResponse([
          {...conversationJson, 'unreadCount': unreadCount},
        ]),
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final published = state.conversations;
      final writes = storage.conversationWrites;
      final revision = state.syncRevision;

      await state.loadConversations(sync: true);
      expect(state.conversations, same(published));
      expect(storage.conversationWrites, writes);
      expect(state.syncRevision, revision + 1);

      unreadCount = 2;
      storage.failNextConversationWrite = true;
      await state.loadConversations();
      expect(state.conversations.single.unreadCount, 2);
      expect(state.error, contains('fixture cache write failed'));
      expect(storage.conversationWrites, writes + 1);

      await state.loadConversations();
      expect(storage.conversationWrites, writes + 2);
      final persisted = await storage.cached(
        state.scope,
        'contact-conversations-v1',
      );
      expect(persisted.single['unreadCount'], 2);
      expect(state.error, isNull);
    },
  );

  test(
    'conversation revalidation preserves the list and accepts updates',
    () async {
      final storage = TrackingConversationStorage();
      var unreadCount = 1;
      var supportsRevalidation = true;
      final validators = <String?>[];
      final state = AppState(storage)
        ..api = ApiClient(
          'https://mail.example.test',
          client: MockClient((request) async {
            if (request.url.path.endsWith('/conversations/sync')) {
              return jsonResponse({'failures': [], 'warnings': []});
            }
            expect(request.url.path, '/api/v1/conversations');
            final validator = request.headers['if-none-match'];
            validators.add(validator);
            final tag = 'W/"mailisle-conversations-$unreadCount"';
            if (supportsRevalidation && validator == tag) {
              return http.Response('', 304);
            }
            final response = jsonResponse([
              {...conversationJson, 'unreadCount': unreadCount},
            ]);
            return http.Response(
              response.body,
              200,
              headers: {
                ...response.headers,
                if (supportsRevalidation) 'etag': tag,
              },
            );
          }),
        )
        ..authenticated = true
        ..accounts = [MailAccount.fromJson(accountJson)];
      addTearDown(state.dispose);

      await state.loadConversations();
      final published = state.conversations;
      final writes = storage.conversationWrites;
      final revision = state.syncRevision;

      await state.loadConversations(sync: true);
      expect(validators, [null, 'W/"mailisle-conversations-1"']);
      expect(state.conversations, same(published));
      expect(storage.conversationWrites, writes);
      expect(state.syncRevision, revision + 1);
      expect(state.error, isNull);

      unreadCount = 2;
      await state.loadConversations();
      expect(validators.last, 'W/"mailisle-conversations-1"');
      expect(state.conversations.single.unreadCount, 2);
      expect(storage.conversationWrites, writes + 1);

      supportsRevalidation = false;
      await state.loadConversations();
      expect(validators.last, 'W/"mailisle-conversations-2"');
      await state.loadConversations();
      expect(validators.last, isNull);
      expect(storage.conversationWrites, writes + 1);
    },
  );

  test('conversation refresh reuses unchanged rows after reordering', () async {
    final original = {...conversationJson};
    final second = {...conversationJson, 'id': 'other-chat'};
    var rows = [original, second];
    final state = testState(
      withAccount: true,
      onConversationList: () async => jsonResponse(rows),
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final initial = state.conversations;

    rows = [
      {...second, 'unreadCount': 2},
      original,
    ];
    await state.loadConversations();

    expect(state.conversations.first.id, 'other-chat');
    expect(state.conversations.first.unreadCount, 2);
    expect(state.conversations.first, isNot(same(initial.last)));
    expect(state.conversations.last, same(initial.first));
  });

  test(
    'conversation validation reuses the saved list after a restart',
    () async {
      const tag = 'W/"mailisle-conversations-restart"';
      final storage = TrackingConversationStorage();
      final validators = <String?>[];
      AppState launch() => AppState(
        storage,
        apiFactory: (url) => ApiClient(
          url,
          client: MockClient((request) async {
            switch (request.url.path) {
              case '/api/v1/auth/me':
                return jsonResponse({'id': 'owner', 'username': 'tester'});
              case '/api/v1/accounts':
                return jsonResponse([accountJson]);
              case '/api/v1/conversations/sync':
                return jsonResponse({'failures': [], 'warnings': []});
              case '/api/v1/conversations':
                final validator = request.headers['if-none-match'];
                validators.add(validator);
                if (validator == tag) return http.Response('', 304);
                final response = jsonResponse([conversationJson]);
                return http.Response.bytes(
                  response.bodyBytes,
                  200,
                  headers: {...response.headers, 'etag': tag},
                );
              default:
                return jsonResponse([]);
            }
          }),
        ),
      );

      final first = launch();
      addTearDown(first.dispose);
      await saveFixtureSession(first);
      await storage.cache(
        '${defaultServerUrl()}|owner',
        'contact-conversations-v1',
        [conversationJson],
      );
      await first.start();
      expect(validators, [null]);
      final writes = storage.conversationWrites;

      final restarted = launch();
      addTearDown(restarted.dispose);
      await restarted.start();
      expect(validators, [null, tag]);
      expect(restarted.conversations.single.unreadCount, 1);
      expect(storage.conversationWrites, writes);
    },
  );

  for (final (name, request, expected)
      in <(String, Future<void> Function(AppState), Set<String>)>[
        (
          'logout aborts account refresh',
          (state) => state.refresh(),
          {'/accounts'},
        ),
        (
          'logout aborts sync and its preview',
          (state) => state.loadConversations(sync: true),
          {'/conversations', '/conversations/sync'},
        ),
        (
          'logout aborts an open conversation timeline',
          (state) => expectLater(
            state.conversationMessages('chat'),
            throwsA(isA<ApiFailure>()),
          ),
          {'/conversations/chat'},
        ),
      ]) {
    test(name, () async {
      final started = <String>{}, aborted = <String>{};
      final allStarted = Completer<void>(), allAborted = Completer<void>();
      final release = Completer<void>();
      final state = AppState(MemoryStorage())
        ..authenticated = true
        ..accounts = [MailAccount.fromJson(accountJson)]
        ..api = ApiClient(
          'https://mail.example.test',
          client: MockClient.streaming((request, _) async {
            final path = request.url.path.substring('/api/v1'.length);
            started.add(path);
            if (started.containsAll(expected) && !allStarted.isCompleted) {
              allStarted.complete();
            }
            final abort = request is http.AbortableRequest
                ? request.abortTrigger
                : null;
            await Future.any<void>([
              release.future,
              if (abort != null)
                abort.then((_) {
                  aborted.add(path);
                  if (aborted.containsAll(expected) &&
                      !allAborted.isCompleted) {
                    allAborted.complete();
                  }
                }),
            ]);
            throw http.RequestAbortedException(request.url);
          }),
        );
      addTearDown(state.dispose);
      final running = request(state);
      const timeout = Duration(seconds: 2);
      try {
        await allStarted.future.timeout(timeout);
        await state.logout(remote: false);
        await allAborted.future.timeout(timeout);
        await running.timeout(timeout);
        expect(started, expected);
        expect(aborted, expected);
        expect(state.error, isNull);
        expect(state.conversations, isEmpty);
      } finally {
        release.complete();
        await running;
      }
    });
  }

  testWidgets('foreground sync waits until automatic refresh is due', (
    tester,
  ) async {
    var syncs = 0;
    final state = testState(
      withAccount: true,
      onSyncReport: () async {
        syncs++;
        return {'failures': [], 'warnings': []};
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final initial = syncs;
    final lifecycle = tester.binding.handleAppLifecycleStateChanged;
    final previous = tester.binding.lifecycleState;
    lifecycle(AppLifecycleState.resumed);
    await tester.pumpWidget(MailIsleApp(state: state));
    try {
      await tester.pump(const Duration(seconds: 10));
      lifecycle(AppLifecycleState.inactive);
      await tester.pump(const Duration(seconds: 1));
      lifecycle(AppLifecycleState.resumed);
      await tester.pump();
      expect(syncs, initial);
      await tester.pump(const Duration(seconds: 4));
      expect(syncs, initial + 1);

      await tester.pump(const Duration(seconds: 14));
      lifecycle(AppLifecycleState.inactive);
      await tester.pump(const Duration(seconds: 15));
      expect(syncs, initial + 1);

      lifecycle(AppLifecycleState.resumed);
      await tester.pump();
      expect(syncs, initial + 2);
      await tester.pump(const Duration(seconds: 2));
      expect(syncs, initial + 2);

      await tester.pump(const Duration(seconds: 13));
      expect(syncs, initial + 3);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      lifecycle(previous ?? AppLifecycleState.resumed);
    }
  });

  testWidgets('a pushed change re-reads lists without a mailbox sync', (
    tester,
  ) async {
    var syncs = 0, listLoads = 0;
    final polls = <String?>[];
    final held = Completer<http.Response>();
    final state = testState(
      withAccount: true,
      onSyncReport: () async {
        syncs++;
        return {'failures': [], 'warnings': []};
      },
      onConversationList: () async {
        listLoads++;
        return jsonResponse([conversationJson]);
      },
      onChanges: (request) {
        final after = request.url.queryParameters['after'];
        polls.add(after);
        if (after == null) {
          return Future.value(jsonResponse({'revision': 7, 'live': true}));
        }
        if (after == '7') {
          return Future.delayed(
            const Duration(seconds: 3),
            () => jsonResponse({'revision': 8, 'live': true}),
          );
        }
        // Later polls wait like the server until the shell goes away.
        return held.future;
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final lifecycle = tester.binding.handleAppLifecycleStateChanged;
    final previous = tester.binding.lifecycleState;
    lifecycle(AppLifecycleState.resumed);
    await tester.pumpWidget(MailIsleApp(state: state));
    try {
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('新邮件实时推送'), findsOneWidget);
      final syncsBefore = syncs, loadsBefore = listLoads;

      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      expect(polls, [null, '7', '8']);
      expect(listLoads, greaterThan(loadsBefore));
      expect(syncs, syncsBefore);

      // With push live, the periodic sync waits 60 seconds instead of 15.
      await tester.pump(const Duration(seconds: 20));
      expect(syncs, syncsBefore);
      await tester.pump(const Duration(seconds: 40));
      expect(syncs, syncsBefore + 1);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      lifecycle(previous ?? AppLifecycleState.resumed);
    }
  });

  testWidgets('fast Gmail polling keeps full sync as a fallback', (
    tester,
  ) async {
    var syncs = 0, listLoads = 0;
    final change = Completer<http.Response>();
    final held = Completer<http.Response>();
    final state = testState(
      withAccount: true,
      onSyncReport: () async {
        syncs++;
        return {'failures': [], 'warnings': []};
      },
      onConversationList: () async {
        listLoads++;
        return jsonResponse([conversationJson]);
      },
      onChanges: (request) => switch (request.url.queryParameters['after']) {
        null => Future.value(
          jsonResponse({'revision': 7, 'live': false, 'fastPolling': true}),
        ),
        '7' => change.future,
        _ => held.future,
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final lifecycle = tester.binding.handleAppLifecycleStateChanged;
    final previous = tester.binding.lifecycleState;
    lifecycle(AppLifecycleState.resumed);
    await tester.pumpWidget(MailIsleApp(state: state));
    try {
      await tester.pump();
      expect(find.textContaining('服务端快速检查新邮件'), findsOneWidget);
      final initialSyncs = syncs;
      final initialLoads = listLoads;
      await tester.pump(const Duration(seconds: 16));
      expect(syncs, initialSyncs);

      change.complete(
        jsonResponse({'revision': 8, 'live': false, 'fastPolling': false}),
      );
      await tester.pump();
      await tester.pump();
      expect(listLoads, greaterThan(initialLoads));
      expect(find.textContaining('前台每 15 秒同步'), findsOneWidget);
      await tester.pump(const Duration(seconds: 16));
      expect(syncs, initialSyncs + 1);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      lifecycle(previous ?? AppLifecycleState.resumed);
    }
  });

  testWidgets('changes received during a list request trigger one follow-up', (
    tester,
  ) async {
    final stale = Completer<http.Response>();
    final firstChange = Completer<http.Response>();
    final secondChange = Completer<http.Response>();
    final held = Completer<http.Response>();
    var listLoads = 0;
    var holdList = false;
    var newMail = false;
    final state = testState(
      withAccount: true,
      onConversationList: () async {
        listLoads++;
        if (holdList) {
          holdList = false;
          return stale.future;
        }
        return jsonResponse([
          {...conversationJson, if (newMail) 'lastSubject': '两封新邮件'},
        ]);
      },
      onChanges: (request) => switch (request.url.queryParameters['after']) {
        null => Future.value(jsonResponse({'revision': 7, 'live': true})),
        '7' => firstChange.future,
        '8' => secondChange.future,
        _ => held.future,
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final lifecycle = tester.binding.handleAppLifecycleStateChanged;
    final previous = tester.binding.lifecycleState;
    lifecycle(AppLifecycleState.resumed);
    await tester.pumpWidget(MailIsleApp(state: state));
    try {
      await tester.pump();
      final initialLoads = listLoads;
      holdList = true;
      final refresh = state.refresh(sync: false);
      await tester.pump();
      expect(listLoads, initialLoads + 1);

      newMail = true;
      firstChange.complete(jsonResponse({'revision': 8, 'live': true}));
      await tester.pump();
      secondChange.complete(jsonResponse({'revision': 9, 'live': true}));
      await tester.pump();
      expect(listLoads, initialLoads + 1);

      stale.complete(jsonResponse([conversationJson]));
      await refresh;
      await tester.pump();
      expect(listLoads, initialLoads + 2);
      expect(state.conversations.single.lastSubject, '两封新邮件');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      lifecycle(previous ?? AppLifecycleState.resumed);
    }
  });

  testWidgets('a failed change snapshot retries even without another event', (
    tester,
  ) async {
    final changed = Completer<http.Response>();
    final held = Completer<http.Response>();
    var failOnce = false;
    var recovered = false;
    final state = testState(
      withAccount: true,
      onConversationList: () async {
        if (failOnce) {
          failOnce = false;
          return jsonResponse(null, 503);
        }
        return jsonResponse([
          {...conversationJson, if (recovered) 'lastSubject': '重连后更新'},
        ]);
      },
      onChanges: (request) => switch (request.url.queryParameters['after']) {
        null => Future.value(jsonResponse({'revision': 7, 'live': true})),
        '7' => changed.future,
        _ => held.future,
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final lifecycle = tester.binding.handleAppLifecycleStateChanged;
    final previous = tester.binding.lifecycleState;
    lifecycle(AppLifecycleState.resumed);
    await tester.pumpWidget(MailIsleApp(state: state));
    try {
      await tester.pump();
      failOnce = true;
      changed.complete(jsonResponse({'revision': 8, 'live': true, 'reset': true}));
      await tester.pump();
      expect(failOnce, isFalse);
      recovered = true;
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(state.conversations.single.lastSubject, '重连后更新');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      lifecycle(previous ?? AppLifecycleState.resumed);
    }
  });

  testWidgets('a warm sync reads a preview only when the sync is slow', (
    tester,
  ) async {
    final slow = Completer<Json>();
    var listLoads = 0;
    var waitForSync = false;
    var hasNewMail = false;
    var failSync = false;
    final state = testState(
      withAccount: true,
      accountFixtures: [
        accountJson,
        {...accountJson, 'id': 'second', 'email': 'second@example.test'},
      ],
      onConversationList: () async {
        listLoads++;
        return jsonResponse([
          {
            ...conversationJson,
            'lastSubject': hasNewMail ? '已同步邮箱的新邮件' : '已有的会话',
          },
        ]);
      },
      onSyncReport: () async {
        if (failSync) throw const ApiFailure.gateway('同步服务暂时不可用', 503);
        return waitForSync ? slow.future : {'failures': [], 'warnings': []};
      },
    );
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pump(const Duration(seconds: 4));
    expect(listLoads, 2);

    await state.loadConversations(sync: true);
    await tester.pump(const Duration(seconds: 4));
    expect(listLoads, 3);

    waitForSync = true;
    final syncing = state.loadConversations(sync: true);
    await tester.pump();
    // A background sync over a visible list shows no progress bar.
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.text('已有的会话'), findsOneWidget);
    expect(listLoads, 3);
    hasNewMail = true;
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(find.text('已同步邮箱的新邮件'), findsOneWidget);
    expect(state.syncingChats, isTrue);
    expect(listLoads, 4);

    await tester.pump(const Duration(seconds: 10));
    expect(listLoads, 4);
    slow.complete({'failures': [], 'warnings': []});
    await syncing;
    await tester.pumpAndSettle();
    expect(state.syncingChats, isFalse);
    expect(listLoads, 5);

    failSync = true;
    hasNewMail = false;
    await state.loadConversations(sync: true);
    await tester.pumpAndSettle();
    expect(listLoads, 6);
    expect(find.text('已有的会话'), findsOneWidget);
    expect(state.error, '同步服务暂时不可用');
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });
  testWidgets(
    'desktop inbox uses a reader pane and filters the loaded messages',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final state = testState(withAccount: true);
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      expect(find.text('从一封信，开始一段对话'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '不存在的主题');
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的对话'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  for (final resetServer in [false, true]) {
    testWidgets(
      'login uses one status check before submitting (reset: $resetServer)',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final authRequests = <String>[];
        final state = AppState(
          MemoryStorage(),
          apiFactory: (url) => ApiClient(
            url,
            client: MockClient((request) async {
              final path = request.url.path;
              if (path.endsWith('/system/status')) {
                authRequests.add('status');
                return jsonResponse({
                  'initialized': !resetServer || authRequests.length == 1,
                });
              }
              if (path.endsWith('/auth/login')) {
                authRequests.add('login');
                if (resetServer) return jsonResponse(null, 401);
                return jsonResponse({
                  'token': 'fixture-session',
                  'expiresAt': DateTime.now()
                      .add(const Duration(days: 1))
                      .millisecondsSinceEpoch,
                  'owner': {'id': 'owner', 'username': 'tester'},
                });
              }
              return jsonResponse([]);
            }),
          ),
        );
        addTearDown(state.dispose);
        await state.start();
        expect(
          state.canReuseLoginServer('https://another.example.test'),
          isFalse,
        );
        await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(TextFormField, '用户名'),
          'tester',
        );
        await tester.enterText(
          find.widgetWithText(TextFormField, '密码'),
          'fixture-password',
        );
        await tester.tap(find.widgetWithText(FilledButton, '登录'));
        await tester.pumpAndSettle();

        expect(authRequests, ['status', 'login', if (resetServer) 'status']);
        expect(state.authenticated, !resetServer);
        if (resetServer) {
          expect(find.widgetWithText(TextFormField, '初始化口令'), findsOneWidget);
        }
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('first setup asks for the server generated bootstrap token', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final state = testState(initialized: false);
    await state.start();
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();
    expect(find.text('建立你的信屿'), findsOneWidget);
    expect(find.widgetWithText(TextFormField, '初始化口令'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextFormField, '用户名'), 'tester');
    await tester.enterText(
      find.widgetWithText(TextFormField, '初始化口令'),
      'test-setup-token',
    );
    final password = find.widgetWithText(TextFormField, '密码（至少 6 个字符）');
    await tester.enterText(password, 'abcde');
    await tester.tap(find.widgetWithText(FilledButton, '创建并登录'));
    await tester.pumpAndSettle();
    expect(find.text('密码至少 6 个字符'), findsOneWidget);
    expect(state.authenticated, isFalse);
    await tester.enterText(password, 'abcdef');
    await tester.tap(find.widgetWithText(FilledButton, '创建并登录'));
    await tester.pumpAndSettle();
    expect(state.authenticated, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('mobile composer saves a local draft across a session logout', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final state = testState(withAccount: true);
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    final scope = state.scope;
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试发件人'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, '输入消息，将以邮件发送…'),
      '保留我的聊天草稿',
    );
    await tester.pump(const Duration(milliseconds: 400));
    await state.logout(remote: false);
    await tester.pumpAndSettle();
    final draft = await state.storage.cached(
      scope,
      'chat-draft:${sha256.convert(utf8.encode('account|sender@example.test'))}',
    );
    expect(draft['bodyText'], '保留我的聊天草稿');
    expect(find.text('欢迎回到信屿'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'chat shows both directions and submits a threaded email inline',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final sent = <Json>[];
      final state = testState(withAccount: true, onSend: sent.add);
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      await tester.tap(find.text('测试发件人'));
      await tester.pumpAndSettle();
      expect(find.text('收到的聊天消息'), findsOneWidget);
      expect(find.text('发出的聊天消息'), findsOneWidget);
      await tester.enterText(
        find.widgetWithText(TextField, '输入消息，将以邮件发送…'),
        '直接在对话里回复',
      );
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '发送'));
      await tester.pumpAndSettle();
      expect(sent, hasLength(1));
      expect(sent.single['bodyText'], '直接在对话里回复');
      expect(sent.single['to'], ['sender@example.test']);
      expect(sent.single['inReplyTo'], '<outgoing@example.test>');
      expect(find.text('直接在对话里回复'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'an ambiguous chat submission locks its payload and queries without resending',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final sent = <Json>[];
      final state = testState(
        withAccount: true,
        sendStatus: 'UNKNOWN',
        onSend: sent.add,
      );
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      await tester.tap(find.text('测试发件人'));
      await tester.pumpAndSettle();
      final input = find.widgetWithText(TextField, '输入消息，将以邮件发送…');
      await tester.enterText(input, '不要自动重发');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '发送'));
      await tester.pumpAndSettle();
      expect(sent, hasLength(1));
      expect(tester.widget<TextField>(input).enabled, isFalse);
      await tester.tap(find.text('查询发送状态'));
      await tester.pumpAndSettle();
      expect(sent, hasLength(1));
      final draft = await state.storage.cached(
        state.scope,
        'chat-draft:${sha256.convert(utf8.encode('account|sender@example.test'))}',
      );
      expect(draft['requestId'], sent.single['requestId']);
      expect(draft['submitted']['bodyText'], '不要自动重发');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the real-mail probe is explicitly self-addressed and reopening never resends',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final sent = <Json>[];
      final state = testState(withAccount: true, onSend: sent.add);
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('邮箱设置'));
      await tester.pumpAndSettle();
      Future<void> openProbe() async {
        await tester.tap(find.byTooltip('管理邮箱'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('验证真实收发（发给自己）'));
        await tester.pumpAndSettle();
      }

      await openProbe();
      expect(sent, isEmpty);
      await tester.tap(find.widgetWithText(FilledButton, '发送给自己并验证'));
      await tester.pumpAndSettle();
      expect(sent, hasLength(1));
      expect(sent.single['to'], ['alice@example.test']);
      expect(sent.single['bodyText'], contains(sent.single['requestId']));
      await tester.tap(find.widgetWithText(TextButton, '关闭'));
      await tester.pumpAndSettle();
      await openProbe();
      expect(sent, hasLength(1));
      expect(find.text('继续检查原请求'), findsOneWidget);
      expect(find.text('发送给自己并验证'), findsNothing);
      await tester.tap(find.widgetWithText(TextButton, '关闭'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'OAuth setup truthfully disables providers without registered client credentials',
    (tester) async {
      tester.view.physicalSize = const Size(1000, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final state = testState();
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '连接邮箱'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, '邮箱地址'),
        'person@outlook.com',
      );
      await tester.tap(find.text('Gmail / Outlook：浏览器安全授权'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, '要连接的邮箱地址'))
            .controller!
            .text,
        'person@outlook.com',
      );
      expect(find.text('Microsoft / Outlook'), findsOneWidget);
      expect(find.textContaining('此服务尚未配置 OAuth 应用'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '在浏览器中授权'))
            .onPressed,
        isNull,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('returning from the browser checks authorization immediately', (
    tester,
  ) async {
    var statusChecks = 0;
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient((request) async {
          switch (request.url.pathSegments.last) {
            case 'providers':
              return jsonResponse([
                {'id': 'google', 'name': 'Google', 'configured': true},
              ]);
            case 'flows':
              return jsonResponse({
                'id': 'fixture-flow',
                'authorizationUrl': 'https://auth.example.test/',
              });
            case 'fixture-flow':
              statusChecks++;
              return jsonResponse({'status': 'SUCCEEDED'});
            default:
              return jsonResponse([]);
          }
        }),
      );
    addTearDown(state.dispose);
    final lifecycle = tester.binding.handleAppLifecycleStateChanged;
    final previous = tester.binding.lifecycleState;
    lifecycle(AppLifecycleState.resumed);
    bool? connected;
    try {
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () async {
                    connected = await showOAuthConnect(
                      context,
                      email: 'person@gmail.com',
                    );
                  },
                  child: const Text('连接邮箱'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('连接邮箱'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('在浏览器中授权'));
      await tester.pumpAndSettle();
      expect(statusChecks, 0);

      lifecycle(AppLifecycleState.inactive);
      lifecycle(AppLifecycleState.resumed);
      await tester.pump();
      expect(statusChecks, 1);
      await tester.pumpAndSettle();
      expect(connected, isTrue);

      await tester.pump(const Duration(seconds: 3));
      expect(statusChecks, 1);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      lifecycle(previous ?? AppLifecycleState.resumed);
    }
  });
}
