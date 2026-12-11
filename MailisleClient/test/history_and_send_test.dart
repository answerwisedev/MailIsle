import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/draft_attachment.dart';
import 'package:mailisle/mail_history.dart';
import 'package:mailisle/main.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/chat_bubble.dart';
import 'package:mailisle/ui/draft_attachments.dart';
import 'package:mailisle/ui/history_search.dart';

import 'support/fakes.dart';

class _LocalHttp extends HttpOverrides {}

class _SelectedFile extends XFile {
  _SelectedFile(super.path, this.size);
  final int size;
  int reads = 0;

  @override
  Future<int> length() async => size;

  @override
  Stream<Uint8List> openRead([int? start, int? end]) async* {
    reads++;
    yield Uint8List(size);
  }
}

class _CountingList<T> extends ListBase<T> {
  _CountingList(this.items);
  final List<T> items;
  int reads = 0;
  int mapCalls = 0;

  @override
  Iterable<R> map<R>(R Function(T) convert) {
    mapCalls++;
    return super.map(convert);
  }

  @override
  int get length => items.length;
  @override
  set length(int value) => throw UnsupportedError('read-only test list');
  @override
  T operator [](int index) {
    reads++;
    return items[index];
  }

  @override
  void operator []=(int index, T value) =>
      throw UnsupportedError('read-only test list');
}

void main() {
  test(
    'oversized attachment selections are rejected before reading files',
    () async {
      final first = _SelectedFile('first.bin', 6 * 1024 * 1024);
      final second = _SelectedFile('second.bin', 5 * 1024 * 1024);
      await expectLater(
        pickDraftAttachments([], chooseFiles: () async => [first, second]),
        throwsA(
          isA<ApiFailure>().having(
            (error) => error.message,
            'message',
            contains('10 MB'),
          ),
        ),
      );
      expect((first.reads, second.reads), (0, 0));
    },
  );

  test('a valid selection appends files in picker order', () async {
    final existing = DraftAttachment('existing', 'existing.bin', Uint8List(1));
    final first = _SelectedFile('first.bin', 3);
    final second = _SelectedFile('second.bin', 2);
    final files = await pickDraftAttachments([
      existing,
    ], chooseFiles: () async => [first, second]);
    expect(files.first, same(existing));
    expect(files.map((file) => file.name), [
      'existing.bin',
      'first.bin',
      'second.bin',
    ]);
    expect(files.map((file) => file.bytes.length), [1, 3, 2]);
    expect((first.reads, second.reads), (1, 1));
  });

  test(
    'cancelling a history search stops its in-flight HTTP request',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final started = Completer<void>();
      server.listen((request) async {
        await request.drain<void>();
        started.complete();
        // Keep the response open so the client has to abort it.
      });

      final state = testState(withAccount: true);
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      state.api.close();
      state.api = HttpOverrides.runWithHttpOverrides(
        () => ApiClient('http://127.0.0.1:${server.port}'),
        _LocalHttp(),
      );

      final history = MailHistory(state, state.accounts, {
        'keyword': 'fixture',
      });
      final running = history.next();
      await started.future.timeout(const Duration(seconds: 3));
      history.cancel();
      expect(await running.timeout(const Duration(seconds: 3)), isEmpty);
      expect(history.errors, isEmpty);
    },
  );

  test('removing a mailbox cancels only its history request', () async {
    final started = Completer<void>(), removedAborted = Completer<void>();
    final releaseRemoved = Completer<void>(),
        releaseRemaining = Completer<void>();
    final aborted = <String>[];
    final other = {
      ...accountJson,
      'id': 'second',
      'email': 'second@example.test',
      'imap': {'host': 'imap.second.test', 'port': 993, 'security': 'TLS'},
    };
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..accounts = [
        MailAccount.fromJson(accountJson),
        MailAccount.fromJson(other),
      ]
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final http.Response response;
          switch (request.url.pathSegments.last) {
            case 'history':
              final history = request as http.AbortableRequest;
              final id =
                  (jsonDecode(history.body) as Json)['accountId'] as String;
              final removed = id == 'account';
              if (removed) started.complete();
              await Future.any<void>([
                history.abortTrigger!.then((_) {
                  aborted.add(id);
                  if (removed) removedAborted.complete();
                }),
                removed ? releaseRemoved.future : releaseRemaining.future,
              ]);
              if (aborted.contains(id)) throw http.RequestAbortedException(request.url);
              response = jsonResponse({
                'messages': [
                  {
                    ...incomingEntryJson,
                    'summary': {...messageJson, 'accountId': id},
                  },
                ],
                'more': false,
              });
            case 'accounts':
              response = jsonResponse([other]);
            case 'sync':
              response = jsonResponse({'failures': [], 'warnings': []});
            case 'conversations':
              response = jsonResponse([]);
            default:
              response = jsonResponse(true);
          }
          return http.StreamedResponse(
            Stream.value(response.bodyBytes),
            response.statusCode,
            headers: response.headers,
          );
        }),
      );
    addTearDown(state.dispose);
    final history = MailHistory(state, state.accounts, {'keyword': '发票'});
    final running = history.next();
    const timeout = Duration(seconds: 2);
    try {
      await started.future.timeout(timeout);
      await state.removeAccount('account');
      await removedAborted.future.timeout(timeout);
      releaseRemaining.complete();
      final results = await running.timeout(timeout);
      expect(aborted, ['account']);
      expect(results.single.summary.accountId, 'second');
      expect(history.errors, isEmpty);
      expect(history.more, isFalse);
    } finally {
      releaseRemoved.complete();
      if (!releaseRemaining.isCompleted) releaseRemaining.complete();
      await running;
    }
  });

  testWidgets('back cancels history before the exit animation finishes', (
    tester,
  ) async {
    final release = Completer<void>();
    var requests = 0;
    var aborted = false;
    final state = AppState(MemoryStorage())
      ..homeMode = 'chat'
      ..starting = false
      ..authenticated = true
      ..accounts = [MailAccount.fromJson(accountJson)]
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          expect(request.url.path, '/api/v1/conversations/history');
          requests++;
          final abort = (request as http.AbortableRequest).abortTrigger!;
          await Future.any<void>([
            abort.then((_) => aborted = true),
            release.future,
          ]);
          throw http.RequestAbortedException(request.url);
        }),
      );
    addTearDown(state.dispose);
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    try {
      await tester.tap(find.byTooltip('搜索历史邮件'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '发票');
      await tester.tap(find.text('搜索邮件'));
      await tester.pump();
      expect(requests, 1);

      await tester.tap(find.byType(BackButton));
      await tester.pump(const Duration(milliseconds: 10));
      expect(
        find.byType(HistorySearchScreen, skipOffstage: false),
        findsOneWidget,
      );
      expect(aborted, isTrue);
      await tester.pumpAndSettle();
      expect(find.byType(HistorySearchScreen), findsNothing);
    } finally {
      release.complete();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('history uses the visible scope after mailbox removal', (
    tester,
  ) async {
    final serverAccounts = <Json>[
      accountJson,
      {...accountJson, 'id': 'second', 'email': 'second@example.test'},
    ];
    final requested = <Object?>[];
    final state = testState(
      withAccount: true,
      accountFixtures: serverAccounts,
      onHistory: (query) async {
        requested.add(query['accountId']);
        return {
          'messages': [
            {
              ...incomingEntryJson,
              'summary': {
                ...messageJson,
                'accountId': query['accountId'],
                'subject': '剩余邮箱的发票',
              },
            },
          ],
          'more': false,
        };
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.byTooltip('搜索历史邮件'));
    await tester.pumpAndSettle();
    final mailbox = find.byType(DropdownButton<String>);
    await tester.tap(mailbox);
    await tester.pumpAndSettle();
    await tester.tap(find.text(accountJson['email'] as String).last);
    await tester.pumpAndSettle();
    expect(tester.widget<DropdownButton<String>>(mailbox).value, 'account');

    serverAccounts.removeAt(0);
    await state.refresh(sync: false);
    await tester.pumpAndSettle();
    expect(tester.widget<DropdownButton<String>>(mailbox).value, '');
    await tester.enterText(find.byType(TextField), '发票');
    await tester.tap(find.text('搜索邮件'));
    await tester.pumpAndSettle();
    expect(requested, ['second']);
    expect(find.text('剩余邮箱的发票'), findsOneWidget);
  });

  testWidgets('a late mailbox cannot change the search result being tapped', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    final state = testState(
      withAccount: true,
      accountFixtures: [
        accountJson,
        {
          ...accountJson,
          'id': 'second',
          'imap': {'host': 'imap.second.test', 'port': 993, 'security': 'TLS'},
        },
      ],
      onHistory: (query) async {
        final slow = query['accountId'] == 'second';
        if (slow) await release.future;
        final subject = slow ? '晚返回的新邮件' : '先显示的旧邮件';
        final summary = {
          ...messageJson,
          'id': slow ? 'late-locator' : 'early-locator',
          'accountId': query['accountId'],
          'subject': subject,
          'receivedAt': slow ? 1793745600000 : 1793745500000,
          'unread': false,
        };
        return {
          'more': false,
          'warnings': [if (slow) '已发送文件夹不可用'],
          'messages': [
            {
              ...incomingEntryJson,
              'id': slow ? 'late-result' : 'early-result',
              'summary': summary,
              'participants': conversationJson['participants'],
              'detail': {
                ...incomingDetailJson,
                'summary': summary,
                'bodyText': '$subject的正文',
              },
            },
          ],
        };
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.byTooltip('搜索历史邮件'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '邮件');
    await tester.tap(find.text('搜索邮件'));
    await tester.pump();

    final touch = await tester.startGesture(
      tester.getCenter(find.text('先显示的旧邮件')),
    );
    release.complete();
    await tester.pump();
    expect(find.text('晚返回的新邮件'), findsOneWidget);
    await touch.up();
    await tester.pumpAndSettle();
    expect(find.text('先显示的旧邮件的正文'), findsOneWidget);
    expect(find.text('晚返回的新邮件的正文'), findsNothing);
  });

  test(
    'history lets a waiting host run before the next mailbox on a busy host',
    () async {
      final gates = {
        for (final id in ['first', 'same-host', 'slow', 'third'])
          id: Completer<void>(),
      };
      final requests = <String>[];
      final state = testState(
        withAccount: true,
        accountFixtures: [
          for (final id in gates.keys)
            {
              ...accountJson,
              'id': id,
              'email': '$id@example.test',
              'imap': {
                'host': id == 'same-host'
                    ? 'FIRST.example.test'
                    : '$id.example.test',
                'port': 993,
                'security': 'TLS',
              },
            },
        ],
        onHistory: (query) async {
          final id = query['accountId'] as String;
          requests.add(id);
          await gates[id]!.future;
          return {'messages': [], 'more': false};
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final history = MailHistory(state, state.accounts, {'keyword': '发票'});
      final running = history.next();
      try {
        await Future<void>.delayed(Duration.zero);
        expect(requests, ['first', 'slow']);
        gates['first']!.complete();
        await Future<void>.delayed(Duration.zero);
        expect(requests, ['first', 'slow', 'third']);
        gates['third']!.complete();
        await Future<void>.delayed(Duration.zero);
        expect(requests, ['first', 'slow', 'third', 'same-host']);
      } finally {
        for (final gate in gates.values) {
          if (!gate.isCompleted) gate.complete();
        }
        await running;
      }
      expect(history.more, isFalse);
    },
  );

  test(
    'history loads available mailboxes before retrying failed ones',
    () async {
      const ids = ['slow-first', 'slow-second', 'ready', 'ready-same-host'];
      final releaseRetries = Completer<void>();
      final requests = <String>[];
      var firstPage = true;
      final state = testState(
        withAccount: true,
        accountFixtures: [
          for (final id in ids)
            {
              ...accountJson,
              'id': id,
              'imap': {
                'host': id == 'ready-same-host'
                    ? 'ready.example.test'
                    : '$id.example.test',
                'port': 993,
                'security': 'TLS',
              },
            },
        ],
        onHistory: (query) async {
          final id = query['accountId'] as String;
          requests.add(id);
          final ready = id.startsWith('ready');
          if (firstPage) {
            if (!ready) throw const ApiFailure('请求超时', 504);
            return {
              'messages': [],
              'cursor': {'inbox': 'anchor'},
              'more': true,
            };
          }
          if (!ready) await releaseRetries.future;
          return {
            'messages': [
              if (ready)
                {
                  ...incomingEntryJson,
                  'id': id,
                  'summary': {...messageJson, 'accountId': id},
                },
            ],
            'more': false,
          };
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final history = MailHistory(state, state.accounts, {'keyword': '发票'});
      await history.next();
      expect(history.errors.keys, unorderedEquals(ids.take(2)));

      firstPage = false;
      requests.clear();
      final visible = <ChatEntry>[];
      final loading = history.next(onPage: visible.addAll);
      try {
        await Future<void>.delayed(Duration.zero);
        expect(visible.map((entry) => entry.summary.accountId), [
          'ready',
          'ready-same-host',
        ]);
        expect(requests, [
          'ready',
          'slow-first',
          'ready-same-host',
          'slow-second',
        ]);
      } finally {
        releaseRetries.complete();
        await loading;
      }
      expect(history.errors, isEmpty);
      expect(history.more, isFalse);
    },
  );

  test('a malformed history page leaves other mailboxes searchable', () async {
    const ids = ['account', 'same-host', 'other-host'];
    final queries = <(String, Json)>[];
    var malformed = true;
    final state = testState(
      withAccount: true,
      accountFixtures: [
        for (final id in ids)
          {
            ...accountJson,
            'id': id,
            'email': '$id@example.test',
            if (id == 'other-host')
              'imap': {'host': 'other.test', 'port': 993, 'security': 'TLS'},
          },
      ],
      onHistory: (query) async {
        final id = query['accountId'] as String;
        queries.add((id, query['cursor'] as Json));
        final invalid = id == 'account' && malformed;
        return {
          'messages': [
            {
              ...incomingEntryJson,
              'summary': {...messageJson, 'accountId': id},
            },
          ],
          if (invalid) 'warnings': ['不完整的搜索结果'],
          if (invalid) 'cursor': 'invalid cursor',
          'more': invalid,
        };
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final history = MailHistory(state, state.accounts, {'keyword': '发票'});
    final visible = <ChatEntry>[];
    final results = await history.next(onPage: visible.addAll);
    expect(visible, results);
    expect(
      results.map((entry) => entry.summary.accountId),
      unorderedEquals(ids.skip(1)),
    );
    expect(history.errors.keys, ['account']);
    expect(history.warnings, isEmpty);
    expect(history.more, isTrue);

    malformed = false;
    queries.clear();
    final retried = await history.next(failedOnly: true);
    expect(retried.single.summary.accountId, 'account');
    expect(queries.single.$1, 'account');
    expect(queries.single.$2, isEmpty);
    expect(history.errors, isEmpty);
    expect(history.more, isFalse);
  });

  testWidgets('retrying a failed history mailbox keeps results and cursors', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final queries = <(String, Json)>[];
    var fail = true;
    final state = testState(
      withAccount: true,
      accountFixtures: [
        accountJson,
        {
          ...accountJson,
          'id': 'second',
          'email': 'second@example.test',
          'imap': {'host': 'imap.second.test', 'port': 993, 'security': 'TLS'},
        },
      ],
      onHistory: (query) async {
        final id = query['accountId'] as String;
        final cursor = query['cursor'] as Json;
        queries.add((id, cursor));
        if (id == 'second' && fail) throw const ApiFailure('请求超时', 504);
        final first = id == 'account' && cursor.isEmpty;
        return {
          'more': first,
          'cursor': first ? {'inbox': 'anchor'} : {},
          'messages': [
            {
              ...incomingEntryJson,
              'id': first ? 'first' : id,
              'summary': {
                ...messageJson,
                'accountId': id,
                'subject': first
                    ? '已有搜索结果'
                    : id == 'second'
                    ? '重试取回的结果'
                    : '下一页搜索结果',
              },
            },
          ],
        };
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.byTooltip('搜索历史邮件'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '邮件');
    await tester.tap(find.text('搜索邮件'));
    await tester.pumpAndSettle();
    expect(queries.map((entry) => entry.$1), ['account', 'second']);
    final firstResult = find.text('已有搜索结果');
    final firstText = tester.widget<Text>(firstResult);
    final retry = find.widgetWithText(FilledButton, '重试失败邮箱');
    expect(retry, findsOneWidget);

    fail = false;
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(queries.map((entry) => entry.$1), ['account', 'second', 'second']);
    expect(tester.widget<Text>(firstResult), same(firstText));
    expect(find.text('重试取回的结果'), findsOneWidget);

    await tester.tap(find.text('继续搜索更早邮件'));
    await tester.pumpAndSettle();
    expect(queries, hasLength(4));
    expect(queries.last.$1, 'account');
    expect(queries.last.$2, {'inbox': 'anchor'});
    expect(find.text('下一页搜索结果'), findsOneWidget);
  });

  for (final changeAttachmentMode in [false, true]) {
    testWidgets(
      changeAttachmentMode
          ? 'changing the attachment filter replaces a pending history search'
          : 'editing a pending history search replaces it without showing stale results',
      (tester) async {
        final oldSearch = Completer<void>();
        final newSearch = Completer<void>();
        addTearDown(() {
          if (!oldSearch.isCompleted) oldSearch.complete();
          if (!newSearch.isCompleted) newSearch.complete();
        });
        final requests = <({String keyword, bool attachmentName})>[];
        final state = testState(
          withAccount: true,
          onHistory: (query) async {
            requests.add((
              keyword: query['keyword'] as String,
              attachmentName: query['attachmentName'] as bool,
            ));
            final old = requests.length == 1;
            await (old ? oldSearch.future : newSearch.future);
            return {
              'messages': [
                {
                  ...incomingEntryJson,
                  'summary': {
                    ...messageJson,
                    'subject': old ? '旧搜索结果' : '新搜索结果',
                  },
                },
              ],
              'more': false,
            };
          },
        );
        addTearDown(state.dispose);
        await state.start();
        await state.authenticate('tester', 'fixture-password');
        await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
        await tester.tap(find.byTooltip('搜索历史邮件'));
        await tester.pumpAndSettle();
        final input = find.byType(TextField);
        final search = find.text('搜索邮件');
        await tester.enterText(input, '旧关键词');
        await tester.tap(search);
        await tester.pump();
        expect(requests, [(keyword: '旧关键词', attachmentName: false)]);
        expect(tester.widget<TextField>(input).enabled, isNot(false));

        if (changeAttachmentMode) {
          await tester.tap(find.widgetWithText(FilterChip, '按附件名'));
        } else {
          await tester.enterText(input, '新关键词');
        }
        await tester.pump();
        await tester.tap(search);
        await tester.pump();
        expect(requests, [
          (keyword: '旧关键词', attachmentName: false),
          (
            keyword: changeAttachmentMode ? '旧关键词' : '新关键词',
            attachmentName: changeAttachmentMode,
          ),
        ]);
        oldSearch.complete();
        await tester.pump();
        expect(find.text('旧搜索结果'), findsNothing);
        expect(find.byType(LinearProgressIndicator), findsOneWidget);

        newSearch.complete();
        await tester.pumpAndSettle();
        expect(find.text('新搜索结果'), findsOneWidget);
        expect(find.byType(LinearProgressIndicator), findsNothing);
      },
    );
  }

  testWidgets('whitespace edits keep the current history search', (
    tester,
  ) async {
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    final requests = <String>[];
    final state = testState(
      withAccount: true,
      onHistory: (query) async {
        requests.add(query['keyword'] as String);
        await release.future;
        return {
          'messages': [
            {
              ...incomingEntryJson,
              'summary': {...messageJson, 'subject': '发票搜索结果'},
            },
          ],
          'more': false,
        };
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.byTooltip('搜索历史邮件'));
    await tester.pumpAndSettle();
    final input = find.byType(TextField);
    final search = find.widgetWithText(FilledButton, '搜索邮件');
    await tester.enterText(input, '发票');
    await tester.tap(search);
    await tester.pump();
    expect(requests, ['发票']);

    await tester.enterText(input, ' 发票 ');
    await tester.pump();
    expect(tester.widget<FilledButton>(search).onPressed, isNull);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);

    release.complete();
    await tester.pumpAndSettle();
    expect(find.text('发票搜索结果'), findsOneWidget);
    await tester.enterText(input, '发票');
    await tester.pump();
    expect(find.text('发票搜索结果'), findsOneWidget);
    expect(requests, ['发票']);
  });

  testWidgets('history appends, interleaves and replaces search results', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Json entry(String id, String subject, int time) => {
      ...incomingEntryJson,
      'id': id,
      'summary': {...messageJson, 'subject': subject, 'receivedAt': time},
    };
    final pages = [
      [entry('latest', '最新结果', 4), entry('repeat', '旧结果', 3)],
      [entry('older', '更早结果', 2)],
      [entry('tie-middle', '中间结果二', 3), entry('middle', '中间结果一', 4)],
      [entry('repeat', '更正后的结果', 1)],
    ];
    var page = 0;
    final state = testState(
      withAccount: true,
      onHistory: (_) => {
        'messages': pages[page++],
        'more': page < pages.length,
        'cursor': {'inbox': '$page'},
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.byTooltip('搜索历史邮件'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '发票');
    await tester.tap(find.text('搜索邮件'));
    await tester.pumpAndSettle();

    SliverChildBuilderDelegate delegate() =>
        tester.widget<ListView>(find.byType(ListView)).childrenDelegate
            as SliverChildBuilderDelegate;
    Future<void> earlier() async {
      await tester.tap(find.text('继续搜索更早邮件'));
      await tester.pumpAndSettle();
    }

    const repeat = ValueKey('repeat'), older = ValueKey('older');
    final first = delegate();
    final latest = find.text('最新结果');
    final latestRow = tester.widget<Text>(latest);
    await earlier();
    expect(first.findIndexByKey(older), isNull);
    expect(delegate().findIndexByKey(older), first.findIndexByKey(repeat)! + 1);
    expect(tester.widget<Text>(latest), same(latestRow));

    const middle = ValueKey('middle'), tie = ValueKey('tie-middle');
    final beforeInterleave = delegate();
    await earlier();
    final interleaved = delegate();
    expect(beforeInterleave.findIndexByKey(middle), isNull);
    expect(
      interleaved.findIndexByKey(middle),
      interleaved.findIndexByKey(const ValueKey('latest'))! + 1,
    );
    expect(
      interleaved.findIndexByKey(repeat),
      interleaved.findIndexByKey(middle)! + 1,
    );
    expect(
      interleaved.findIndexByKey(tie),
      interleaved.findIndexByKey(repeat)! + 1,
    );
    expect(
      interleaved.findIndexByKey(older),
      interleaved.findIndexByKey(tie)! + 1,
    );

    await earlier();
    expect(find.text('旧结果'), findsNothing);
    expect(find.text('更正后的结果'), findsOneWidget);
    expect(tester.widget<Text>(latest), same(latestRow));
    final merged = delegate();
    expect(merged.findIndexByKey(repeat), merged.findIndexByKey(older)! + 1);
  });

  testWidgets(
    'history shows completed mailboxes early and opens the exact later result',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final requests = <Json>[];
      final slowMailbox = Completer<void>();
      final olderPage = Completer<void>();
      final latestReady = Completer<void>();
      addTearDown(() {
        if (!olderPage.isCompleted) olderPage.complete();
        if (!latestReady.isCompleted) latestReady.complete();
      });
      var timelineLoads = 0, bodyLoads = 0;
      String? timelineValidator;
      final secondSummary = {
        ...messageJson,
        'accountId': 'second',
        'accountEmail': 'second@example.test',
      };
      final recentEntry = {
        ...incomingEntryJson,
        'summary': {...secondSummary, 'subject': '本月发票'},
      };
      final oldSummary = {
        ...secondSummary,
        'subject': '上月发票',
        'receivedAt': 1700000000000,
        'unread': false,
        'messageId': '<old@example.test>',
      };
      final oldEntry = {
        ...incomingEntryJson,
        'id': 'old',
        'summary': oldSummary,
        'participants': conversationJson['participants'],
        'detail': null,
      };
      final oldBody = {
        ...incomingDetailJson,
        'summary': oldSummary,
        'messageId': oldSummary['messageId'],
        'bodyText': '这封旧邮件的正文',
      };
      final state = testState(
        withAccount: true,
        accountFixtures: [
          accountJson,
          {
            ...accountJson,
            'id': 'second',
            'email': 'second@example.test',
            'imap': {
              'host': 'imap.second.test',
              'port': 993,
              'security': 'TLS',
            },
          },
        ],
        onConversationMessages: (request) async {
          timelineLoads++;
          timelineValidator = request.headers['if-none-match'];
          await latestReady.future;
          return jsonResponse([incomingEntryJson, outgoingEntryJson]);
        },
        onConversationBody: (_) async {
          bodyLoads++;
          return jsonResponse(oldBody);
        },
        onHistory: (query) async {
          requests.add(query);
          final second = query['accountId'] == 'second';
          final firstPage = (query['cursor'] as Json).isEmpty;
          if (!second) await slowMailbox.future;
          if (second && !firstPage) await olderPage.future;
          return {
            'more': second && firstPage,
            'cursor': second && firstPage ? {'inbox': 'anchor'} : {},
            'messages': [
              if (second && firstPage) ...[
                recentEntry,
                for (var i = 1; i < 25; i++)
                  {
                    ...recentEntry,
                    'id': 'invoice-$i',
                    'summary': {
                      ...secondSummary,
                      'subject': '发票 $i',
                      'receivedAt': (messageJson['receivedAt'] as int) - i,
                    },
                  },
              ],
              if (second && !firstPage) ...[
                oldEntry,
                {
                  ...recentEntry,
                  'id': 'invoice-2',
                  'summary': {
                    ...secondSummary,
                    'subject': '更新后的发票',
                    'receivedAt': (messageJson['receivedAt'] as int) - 5,
                  },
                },
              ],
            ],
          };
        },
      );
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      state.rememberConversation('chat', [
        ChatEntry.fromJson({...oldEntry, 'detail': oldBody}),
      ], null);
      final relocated = ChatEntry.fromJson({
        ...oldEntry,
        'summary': {...oldSummary, 'id': 'new-locator'},
      });
      expect(state.withCachedHistoryBody(relocated), same(relocated));
      final accounts = _CountingList(state.accounts);
      state.accounts = accounts;
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('搜索历史邮件'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '发票');
      Future<int> accountReadsOnRebuild() async {
        final before = accounts.reads;
        state.clearError();
        await tester.pump();
        return accounts.reads - before;
      }

      final emptyReads = await accountReadsOnRebuild();
      await tester.tap(find.text('搜索邮件'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(requests.map((q) => q['accountId']), ['account', 'second']);
      expect(find.text('本月发票'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      final list = find.byType(ListView);
      expect(
        tester.widget<ListView>(list).childrenDelegate,
        isA<SliverChildBuilderDelegate>(),
      );

      slowMailbox.complete();
      await tester.pumpAndSettle();
      final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
      final firstResult = tester.widget<Text>(find.text('本月发票'));
      expect(await accountReadsOnRebuild(), emptyReads);
      expect(tester.widget<MaterialApp>(find.byType(MaterialApp)), same(app));
      expect(tester.widget<Text>(find.text('本月发票')), same(firstResult));
      final scrollable = find
          .descendant(of: list, matching: find.byType(Scrollable))
          .first;
      final loadMore = find.text('继续搜索更早邮件');
      await tester.scrollUntilVisible(loadMore, 300, scrollable: scrollable);
      await tester.pumpAndSettle();
      final position = tester.state<ScrollableState>(scrollable).position;
      final offset = position.pixels;
      await tester.tap(loadMore);
      await tester.pump();
      final loadingMore = find.widgetWithText(OutlinedButton, '正在搜索更早邮件…');
      expect(loadingMore, findsOneWidget);
      expect(
        tester.getRect(list).contains(tester.getCenter(loadingMore)),
        isTrue,
      );
      expect(tester.widget<OutlinedButton>(loadingMore).onPressed, isNull);
      expect(position.pixels, closeTo(offset, 0.1));
      olderPage.complete();
      await tester.pumpAndSettle();
      expect(requests.last['cursor'], {'inbox': 'anchor'});
      expect(requests.length, 3);
      final delegate =
          tester.widget<ListView>(list).childrenDelegate
              as SliverChildBuilderDelegate;
      int resultIndex(String id) => delegate.findIndexByKey(ValueKey(id))!;
      expect(resultIndex('invoice-4'), resultIndex('invoice-1') + 2);
      expect(resultIndex('invoice-2'), resultIndex('invoice-4') + 1);
      expect(resultIndex('invoice-5'), resultIndex('invoice-2') + 1);
      expect(resultIndex('old'), resultIndex('invoice-24') + 1);
      final oldResult = find.text('上月发票');
      await tester.scrollUntilVisible(oldResult, 300, scrollable: scrollable);
      await tester.tap(oldResult);
      await tester.pumpAndSettle();
      expect(find.text('这封旧邮件的正文'), findsOneWidget);
      expect(bodyLoads, 0);
      expect(find.text('发出的聊天消息'), findsNothing);
      await state.loadConversations(sync: true);
      await tester.pumpAndSettle();
      expect(timelineLoads, 0);
      final composer = find.byWidgetPredicate(
        (widget) =>
            widget is TextField &&
            widget.decoration?.hintText == '输入消息，将以邮件发送…',
      );
      await tester.enterText(composer, '历史邮件回复草稿');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      final draftKey =
          'chat-draft:${sha256.convert(utf8.encode('second|sender@example.test'))}';
      final draft = await state.storage.cached(state.scope, draftKey) as Json;
      expect(draft['inReplyTo'], '<old@example.test>');

      const tag = 'W/"mailisle-conversations-recent"';
      final newest = {...oldSummary, 'messageId': '<latest@example.test>'};
      state.rememberConversation('chat', [
        ChatEntry.fromJson({
          ...oldEntry,
          'id': 'cached-latest',
          'summary': newest,
          'detail': {
            ...incomingDetailJson,
            'summary': newest,
            'bodyText': '缓存的最新正文',
          },
        }),
      ], tag);
      await tester.tap(find.text('已定位历史邮件 · 返回最新邮件'));
      await tester.pump();
      expect(timelineLoads, 1);
      expect(timelineValidator, tag);
      expect(find.text('缓存的最新正文'), findsOneWidget);
      expect(find.text('这封旧邮件的正文'), findsNothing);
      await tester.enterText(composer, '最新邮件回复草稿');
      await tester.pump(const Duration(milliseconds: 350));
      final latestDraft =
          await state.storage.cached(state.scope, draftKey) as Json;
      expect(latestDraft['inReplyTo'], '<latest@example.test>');
      latestReady.complete();
      await tester.pumpAndSettle();
      expect(find.text('发出的聊天消息'), findsOneWidget);
    },
  );

  test('history rows share one scan of the timeline preview', () async {
    final state = testState(withAccount: true);
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');

    Json row(int index) {
      final summary = {...messageJson, 'id': 'locator-$index'};
      return {...incomingEntryJson, 'id': 'row-$index', 'summary': summary};
    }

    final entries = _CountingList([
      for (var i = 0; i < 100; i++)
        ChatEntry.fromJson({
          ...row(i),
          'detail': {...incomingDetailJson, 'summary': row(i)['summary']},
        }),
    ]);
    state.rememberConversation('chat', entries, null);
    entries.reads = 0;
    for (var i = 50; i < 75; i++) {
      final result = ChatEntry.fromJson({...row(i), 'detail': null});
      expect(
        state.withCachedHistoryBody(result).cachedDetail?.summary.id,
        'locator-$i',
      );
    }
    final moved = ChatEntry.fromJson({
      ...row(74),
      'summary': {...messageJson, 'id': 'new-locator'},
      'detail': null,
    });
    expect(state.withCachedHistoryBody(moved), same(moved));
    expect(entries.reads, entries.length);
  });

  test('history bodies are reusable in the current timeline', () async {
    final summary = {...messageJson, 'unread': false};
    final row = {...incomingEntryJson, 'summary': summary, 'detail': null};
    final latest = ChatEntry.fromJson(row);
    final history = ChatEntry.fromJson({
      ...row,
      'participants': conversationJson['participants'],
    });
    var bodyLoads = 0;
    final state = testState(
      withAccount: true,
      onConversationBody: (_) async {
        bodyLoads++;
        return jsonResponse({...incomingDetailJson, 'summary': summary});
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    state.rememberConversation('chat', [latest], null);

    final loaded = await state.conversationBody(history);
    expect(state.conversationBodyPreview(latest), same(loaded));
    expect(await state.conversationBody(latest), same(loaded));
    expect(state.withCachedHistoryBody(history).cachedDetail, same(loaded));

    // A later snapshot can include this message again after omitting it.
    state.rememberConversation('chat', [
      ChatEntry.fromJson(outgoingEntryJson),
    ], null);
    final returned = ChatEntry.fromJson(row);
    state.rememberConversation('chat', [returned], null);
    expect(state.conversationBodyPreview(returned), same(loaded));
    expect(bodyLoads, 1);
  });

  testWidgets('an overlapping history page keeps the visible timeline', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var showRecent = true;
    final historyEntry = {
      ...outgoingEntryJson,
      'summary': {...outgoingSummaryJson, 'subject': '历史中的主题'},
    };
    final state = testState(
      withAccount: true,
      onConversationMessages: (_) async =>
          jsonResponse([if (showRecent) outgoingEntryJson]),
      onHistory: (_) => {'messages': [historyEntry], 'more': false},
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final accounts = _CountingList(state.accounts);
    state.accounts = accounts;
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人').first);
    await tester.pumpAndSettle();
    final bubble = find.byType(ChatBubble);
    final original = tester.widget<ChatBubble>(bubble).entry;
    final mapped = accounts.mapCalls;

    await tester.tap(find.text('加载更早邮件'));
    await tester.pumpAndSettle();
    expect(tester.widget<ChatBubble>(bubble).entry, same(original));
    expect(accounts.mapCalls, mapped);
    expect(find.text('已到收件箱和已发送邮件的起点'), findsOneWidget);

    showRecent = false;
    await state.loadConversations(sync: true);
    await tester.pumpAndSettle();
    expect(tester.widget<ChatBubble>(bubble).entry.summary.subject, '历史中的主题');
  });

  final prefetchedHistory = ValueVariant<bool>({false, true});
  testWidgets(
    'reopening history reuses the body and image at the same locator',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var locator = 'old-locator', body = '历史邮件正文';
      var unread = true;
      var bodyLoads = 0;
      final attachmentLoads = <String>[];
      Json summary() => {
        ...messageJson,
        'id': locator,
        'subject': '旧发票',
        'unread': unread,
      };
      Json detail() => {
        ...incomingDetailJson,
        'summary': summary(),
        'bodyText': body,
        'attachments': [
          {
            'part': '1',
            'name': '发票.png',
            'contentType': 'image/png',
            'size': 69,
          },
        ],
      };
      Json entry({bool includeDetail = false}) => {
        ...incomingEntryJson,
        'id': 'old-entry',
        'summary': summary(),
        'participants': conversationJson['participants'],
        'detail': includeDetail ? detail() : null,
      };
      final state = testState(
        withAccount: true,
        attachmentBytes: base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPwywsCAAIcAQ9JQx6gAAAAAElFTkSuQmCC',
        ),
        onAttachmentRequest: (request) =>
            attachmentLoads.add(request.url.pathSegments[3]),
        onHistory: (_) async => {
          'more': false,
          'messages': [entry()],
        },
        onConversationMessages: (_) async => jsonResponse([outgoingEntryJson]),
        onConversationBody: (_) async {
          bodyLoads++;
          return jsonResponse(detail());
        },
        onConversationSeen: () async {
          unread = false;
          return jsonResponse(true);
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final prefetched = prefetchedHistory.currentValue!;
      if (prefetched) {
        state.rememberConversation('chat', [
          ChatEntry.fromJson(entry(includeDetail: true)),
        ], null);
      }
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));

      Future<void> openResult() async {
        await tester.tap(find.byTooltip('搜索历史邮件'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '发票');
        await tester.tap(find.text('搜索邮件'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('旧发票'));
        await tester.pumpAndSettle();
        expect(find.text(body), findsOneWidget);
        expect(find.byType(Image), findsWidgets);
      }

      final initialBodyLoads = prefetched ? 0 : 1;
      await openResult();
      expect(bodyLoads, initialBodyLoads);
      expect(attachmentLoads, ['old-locator']);
      expect(unread, isFalse);
      await tester.tap(find.byTooltip('返回对话'));
      await tester.pumpAndSettle();
      if (!prefetched) {
        await tester.tap(find.text('测试发件人'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('加载更早邮件'));
        await tester.pumpAndSettle();
        expect(find.text(body), findsOneWidget);
        expect(bodyLoads, initialBodyLoads);
        expect(attachmentLoads, ['old-locator']);
        await tester.tap(find.byTooltip('返回对话'));
        await tester.pumpAndSettle();
      }
      await openResult();
      expect(bodyLoads, initialBodyLoads);
      expect(attachmentLoads, ['old-locator']);
      final readBody = tester
          .widget<ChatBubble>(find.byType(ChatBubble))
          .initialDetail;
      expect(readBody?.summary.unread, isFalse);

      await tester.tap(find.byTooltip('返回对话'));
      await tester.pumpAndSettle();
      await openResult();
      expect(
        tester.widget<ChatBubble>(find.byType(ChatBubble)).initialDetail,
        same(readBody),
      );
      expect(bodyLoads, initialBodyLoads);
      expect(attachmentLoads, ['old-locator']);

      await tester.tap(find.byTooltip('返回对话'));
      await tester.pumpAndSettle();
      locator = 'relocated';
      body = '邮件移动后的正文';
      await openResult();
      expect(bodyLoads, initialBodyLoads + 1);
      expect(attachmentLoads, ['old-locator', 'relocated']);
    },
    variant: prefetchedHistory,
  );

  testWidgets(
    'attachment-only chat draft submits one multipart request and keeps its original ID after UNKNOWN',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const requestId = '01ba777b-80e2-4ffa-a62b-f89cb9cf85aa';
      final bytes = Uint8List.fromList([0, 1, 2, 127, 255]);
      var submissions = 0;
      final state = testState(
        withAccount: true,
        sendStatus: 'UNKNOWN',
        onMultipartSend: (request) {
          submissions++;
          expect(request.headers['authorization'], 'Bearer test-session');
          final body = utf8.decode(request.bodyBytes, allowMalformed: true);
          expect(body, contains('name="message"'));
          expect(body, contains('"requestId":"$requestId"'));
          expect(body, contains('"bodyText":""'));
          expect(body, contains('name="attachments"; filename="账单.bin"'));
          expect(request.bodyBytes.join(','), contains('0,1,2,127,255'));
          return jsonResponse({
            'requestId': requestId,
            'status': 'UNKNOWN',
          }, 202);
        },
      );
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      final draftKey =
          'chat-draft:${sha256.convert(utf8.encode('account|sender@example.test'))}';
      await state.storage.cacheDraft(
        state.scope,
        draftKey,
        {'accountId': 'account', 'requestId': requestId, 'bodyText': ''},
        [DraftAttachment('file', '账单.bin', bytes)],
      );
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      await tester.tap(find.text('测试发件人'));
      await tester.pumpAndSettle();
      expect(find.textContaining('账单.bin'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '发送'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('查询发送状态'));
      await tester.pumpAndSettle();
      expect(submissions, 1);
      final draft = await state.storage.cached(state.scope, draftKey) as Json;
      expect(draft['requestId'], requestId);
      expect(draft['status'], 'UNKNOWN');
      expect(
        (await state.storage.draftAttachments(
          state.scope,
          draftKey,
        )).single.bytes,
        bytes,
      );
    },
  );
}
