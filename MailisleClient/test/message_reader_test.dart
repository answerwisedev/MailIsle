import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/mail_html_body.dart';
import 'package:mailisle/ui/mail_shell.dart';
import 'package:mailisle/ui/message_reader.dart';
import 'package:mailisle/ui/chat_text.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

class CountingInboxMessages extends ListBase<MailSummary> {
  CountingInboxMessages(this.entries);
  final List<MailSummary> entries;
  int reads = 0;

  @override
  int get length => entries.length;

  @override
  set length(int value) => throw UnsupportedError('read-only test list');

  @override
  MailSummary operator [](int index) {
    reads++;
    return entries[index];
  }

  @override
  void operator []=(int index, MailSummary value) =>
      throw UnsupportedError('read-only test list');
}

class SlowInboxStorage extends MemoryStorage {
  final writing = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> cache(String scope, String key, dynamic value) async {
    if (key.startsWith('inbox:') && !writing.isCompleted) {
      writing.complete();
      await release.future;
    }
    await super.cache(scope, key, value);
  }
}

class DelayedInboxRead extends MemoryStorage {
  DelayedInboxRead([this.delayedKey = 'inbox:account:INBOX']);

  final String delayedKey;
  var inbox = Completer<List<Json>>();

  @override
  Future<dynamic> cached(String scope, String key) {
    if (key == delayedKey && !inbox.isCompleted) {
      return inbox.future;
    }
    return super.cached(scope, key);
  }
}

class TrackingInboxStorage extends MemoryStorage {
  int reads = 0, writes = 0;
  bool failNextWrite = false;

  @override
  Future<dynamic> cached(String scope, String key) {
    if (key.startsWith('inbox:')) reads++;
    return super.cached(scope, key);
  }

  @override
  Future<void> cache(String scope, String key, dynamic value) async {
    if (key.startsWith('inbox:')) {
      writes++;
      if (failNextWrite) {
        failNextWrite = false;
        throw StateError('fixture inbox write failed');
      }
    }
    await super.cache(scope, key, value);
  }
}

void main() {
  testWidgets('a long attachment list builds rows as the reader scrolls', (
    tester,
  ) async {
    final mail = MailDetail.fromJson({
      ...incomingDetailJson,
      'attachments': [
        for (var index = 0; index < 80; index++)
          {
            'part': '$index',
            'name': '文件 $index.txt',
            'contentType': 'text/plain',
            'size': 64,
          },
      ],
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageReader(future: Future.value(mail), initialDetail: mail),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('附件 · 80'), findsOneWidget);
    expect(find.text('文件 0.txt'), findsOneWidget);
    expect(find.byTooltip('下载或保存附件').evaluate().length, lessThan(20));
    expect(find.text('文件 79.txt', skipOffstage: false), findsNothing);

    await tester.scrollUntilVisible(
      find.text('文件 79.txt'),
      500,
      scrollable: find.byType(Scrollable),
    );
    expect(find.text('文件 79.txt').hitTestable(), findsOneWidget);
  });
  testWidgets('an inbox refresh cannot change the mail being tapped', (
    tester,
  ) async {
    final first = {...messageJson, 'subject': '准备打开的邮件', 'unread': false};
    final arriving = {...first, 'id': 'just-arrived', 'subject': '刚收到的邮件'};
    var inbox = [first];
    final opened = <String>[];
    final state = testState(
      withAccount: true,
      onInboxList: (_) async =>
          jsonResponse({'messages': inbox, 'failures': []}),
      onInboxMessage: (request) async {
        opened.add(request.url.pathSegments.last);
        return jsonResponse({...incomingDetailJson, 'summary': first});
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await state.loadInbox();
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: const MaterialApp(home: MailShell()),
      ),
    );

    final touch = await tester.startGesture(
      tester.getCenter(find.text('准备打开的邮件')),
    );
    inbox = [arriving, first];
    await state.loadInbox();
    await tester.pump();
    expect(find.text('刚收到的邮件'), findsOneWidget);
    await touch.up();
    await tester.pumpAndSettle();
    expect(opened, [first['id']]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'permanent deletion confirms one trash message and only removes it after success',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final target = {
        ...messageJson,
        'folder': 'Trash',
        'subject': '待删除测试邮件',
        'inTrash': true,
        'unread': false,
      };
      final other = {...target, 'id': 'keep', 'subject': '保留测试邮件'};
      final storage = MemoryStorage();
      final deleted = <String>[];
      var failDelete = true;
      final state = testState(
        storage: storage,
        withAccount: true,
        onFolderList: (_) async => jsonResponse([
          {'path': 'Trash', 'name': '垃圾箱', 'inTrash': true},
        ]),
        onInboxList: (request) async => jsonResponse({
          'messages': request.url.queryParameters['folder'] == 'Trash'
              ? [if (failDelete) target, other]
              : [],
          'failures': [],
        }),
        onInboxMessage: (request) async {
          if (request.method == 'DELETE') {
            deleted.add(request.url.pathSegments.last);
            return failDelete ? jsonResponse(null, 502) : jsonResponse(true);
          }
          return jsonResponse({...incomingDetailJson, 'summary': target});
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await state.selectMailbox('account', 'Trash');
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: const MaterialApp(home: MailShell()),
        ),
      );
      await tester.tap(find.text('待删除测试邮件'));
      await tester.pumpAndSettle();
      for (final key in [
        LogicalKeyboardKey.delete,
        LogicalKeyboardKey.backspace,
      ]) {
        await tester.sendKeyEvent(key);
        await tester.pumpAndSettle();
        expect(find.text('永久删除这封邮件？'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(deleted, isEmpty);
        expect(state.messages, hasLength(2));
      }
      Future<void> openConfirmation() async {
        await tester.tap(find.byTooltip('永久删除'));
        await tester.pumpAndSettle();
        expect(find.text('永久删除这封邮件？'), findsOneWidget);
        expect(find.textContaining('待删除测试邮件').last, findsOneWidget);
      }

      await openConfirmation();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(deleted, isEmpty);
      await openConfirmation();
      await tester.tap(find.widgetWithText(FilledButton, '永久删除'));
      await tester.pumpAndSettle();
      expect(find.text('永久删除结果待确认，请刷新并检查原邮箱'), findsOneWidget);
      expect(state.messages, hasLength(2));

      failDelete = false;
      await openConfirmation();
      await tester.tap(find.widgetWithText(FilledButton, '永久删除'));
      await tester.pumpAndSettle();
      expect(deleted, [target['id'], target['id']]);
      expect(find.text('待删除测试邮件'), findsNothing);
      expect(find.text('保留测试邮件'), findsOneWidget);
      final saved = await storage.cached(state.scope, state.inboxKey) as List;
      expect(saved.map((item) => item['id']), [other['id']]);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test(
    'reopening mail view and returning to a recent folder shows it immediately',
    () async {
      final storage = TrackingInboxStorage();
      final refreshedInbox = Completer<http.Response>();
      const tag = 'W/"mailisle-inbox-inbox"';
      String? inboxValidator;
      var inboxRequests = 0;
      http.Response response(String folder) => jsonResponse({
        'messages': [
          {...messageJson, 'folder': folder},
        ],
        'failures': [],
      });
      final state = testState(
        storage: storage,
        withAccount: true,
        onInboxList: (request) async {
          final folder = request.url.queryParameters['folder']!;
          if (folder == 'INBOX' && ++inboxRequests == 2) {
            inboxValidator = request.headers['if-none-match'];
            return refreshedInbox.future;
          }
          final list = response(folder);
          return http.Response.bytes(
            list.bodyBytes,
            200,
            headers: {...list.headers, if (folder == 'INBOX') 'etag': tag},
          );
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await state.selectMailbox('account');
      final original = state.messages;
      await state.selectMailbox('account', 'Sent');
      expect(state.messages.single.folder, 'Sent');
      await state.selectMailbox('account', 'Archive');
      expect(state.messages.single.folder, 'Archive');
      expect(storage.reads, 3);
      expect(storage.writes, 3);

      state.closeMailView();
      await state.loadInbox(showCached: true);
      expect(state.messages.single.folder, 'Archive');
      final returning = state.selectMailbox('account');
      try {
        expect(state.messages, same(original));
        expect(state.refreshing, isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(inboxRequests, 2);
        expect(inboxValidator, tag);
        expect(storage.reads, 3);
      } finally {
        refreshedInbox.complete(http.Response('', 304));
        await returning;
      }
      expect(state.messages, same(original));
      expect(storage.writes, 3);
    },
  );

  test(
    'a read status change keeps the folder preview but drops its old ETag',
    () async {
      final storage = TrackingInboxStorage();
      final validators = <String?>[];
      final revalidate = Completer<http.Response>();
      final state = testState(
        storage: storage,
        withAccount: true,
        onInboxMessage: (_) async => jsonResponse(true),
        onInboxList: (request) async {
          final folder = request.url.queryParameters['folder'];
          final response = jsonResponse({
            'messages': [
              {...messageJson, 'folder': folder},
            ],
            'failures': [],
          });
          if (folder != 'INBOX') return response;
          validators.add(request.headers['if-none-match']);
          if (validators.length == 2) return revalidate.future;
          return http.Response.bytes(
            response.bodyBytes,
            200,
            headers: {
              ...response.headers,
              'etag': 'W/"mailisle-inbox-before-read"',
            },
          );
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await state.selectMailbox('account');
      await state.markSeen(state.messages.single, true);
      final edited = state.messages;
      expect(edited.single.unread, isFalse);
      await state.selectMailbox('account', 'Archive');
      final returning = state.selectMailbox('account');
      try {
        expect(state.messages, same(edited));
        await Future<void>.delayed(Duration.zero);
        expect(validators, [null, null]);
        expect(storage.reads, 2);
      } finally {
        revalidate.complete(
          jsonResponse({
            'messages': [
              {...messageJson, 'unread': false},
            ],
            'failures': [],
          }),
        );
        await returning;
      }
      expect(state.messages.single.unread, isFalse);
    },
  );

  test(
    'the unified inbox preview includes read changes from a mailbox',
    () async {
      final checks = <String?>[];
      final revalidate = Completer<http.Response>();
      final state = testState(
        withAccount: true,
        onInboxMessage: (_) async => jsonResponse(true),
        onInboxList: (request) async {
          final list = jsonResponse({
            'messages': [messageJson],
            'failures': [],
          });
          if (request.url.queryParameters.containsKey('accountId')) return list;
          checks.add(request.headers['if-none-match']);
          if (checks.length > 1) return revalidate.future;
          return http.Response.bytes(
            list.bodyBytes,
            200,
            headers: {...list.headers, 'etag': 'W/"mailisle-inbox-unread"'},
          );
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await state.loadInbox();
      expect(state.messages.single.unread, isTrue);
      await state.selectMailbox('account');
      await state.markSeen(state.messages.single, true);

      final returning = state.selectMailbox(null);
      try {
        expect(state.messages.single.unread, isFalse);
        await Future<void>.delayed(Duration.zero);
        expect(checks, [null, null]);
      } finally {
        revalidate.complete(
          jsonResponse({
            'messages': [
              {...messageJson, 'unread': false},
            ],
            'failures': [],
          }),
        );
        await returning;
      }
    },
  );

  test('a delayed inbox refresh keeps a newer confirmed read status', () async {
    final refresh = Completer<http.Response>();
    final checks = <String?>[];
    final fresh = {
      ...messageJson,
      'id': 'new-mail',
      'receivedAt': 1793745601000,
    };
    http.Response inbox(List<Json> rows, String tag) {
      final response = jsonResponse({'messages': rows, 'failures': []});
      return http.Response.bytes(
        response.bodyBytes,
        200,
        headers: {...response.headers, 'etag': 'W/"mailisle-inbox-$tag"'},
      );
    }

    final state = testState(
      withAccount: true,
      onInboxMessage: (_) async => jsonResponse(true),
      onInboxList: (request) async {
        checks.add(request.headers['if-none-match']);
        if (checks.length == 1) return inbox([messageJson], 'before');
        if (checks.length == 2) return refresh.future;
        return inbox([
          fresh,
          {...messageJson, 'unread': false},
        ], 'current');
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await state.loadInbox();
    final pending = state.loadInbox();
    try {
      await Future<void>.delayed(Duration.zero);
      expect(checks, [null, 'W/"mailisle-inbox-before"']);
      await state.markSeen(state.messages.single, true);
      expect(state.messages.single.unread, isFalse);
    } finally {
      refresh.complete(inbox([fresh, messageJson], 'stale'));
      await pending;
    }
    expect(state.messages.map((mail) => mail.id), [
      fresh['id'],
      messageJson['id'],
    ]);
    expect(state.messages.last.unread, isFalse);
    final saved =
        await state.storage.cached(state.scope, state.inboxKey) as List;
    expect(saved.last['unread'], isFalse);
    await state.loadInbox();
    expect(checks.last, isNull);
  });

  test('repeated selection shares the pending inbox and cache read', () async {
    var response = Completer<http.Response>();
    http.Response inbox() => jsonResponse({
      'messages': [messageJson],
      'failures': [],
    });
    final storage = TrackingInboxStorage();
    var requests = 0;
    final state = testState(
      storage: storage,
      withAccount: true,
      onInboxList: (_) {
        requests++;
        return response.future;
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');

    final loads = [state.selectMailbox('account')];
    try {
      await Future<void>.delayed(Duration.zero);
      loads.add(state.selectMailbox('account'));
      loads.add(state.loadInbox());
      await Future<void>.delayed(Duration.zero);
      expect(requests, 1);
      expect(storage.reads, 1);
      expect(state.refreshing, isTrue);
    } finally {
      response.complete(inbox());
      await Future.wait(loads);
    }

    expect(state.messages.single.id, messageJson['id']);
    expect(state.refreshing, isFalse);

    response = Completer<http.Response>();
    final refresh = state.loadInbox();
    final reselect = state.selectMailbox('account');
    try {
      await Future<void>.delayed(Duration.zero);
      expect(requests, 2);
      expect(storage.reads, 1);
      expect(state.refreshing, isTrue);
    } finally {
      response.complete(inbox());
      await Future.wait([refresh, reselect]);
    }
  });

  test(
    'replacing a folder or signing out aborts its pending inbox request',
    () async {
      final started = <String>[];
      final aborted = <String>[];
      final api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          http.Response response;
          if (request.url.path.endsWith('/folders')) {
            response = jsonResponse([]);
          } else {
            final folder = request.url.queryParameters['folder']!;
            started.add(folder);
            if (folder != 'Archive') {
              final pending = Completer<http.StreamedResponse>();
              if (request case http.AbortableRequest(:final abortTrigger?)) {
                unawaited(
                  abortTrigger.then((_) {
                    aborted.add(folder);
                    pending.completeError(
                      http.RequestAbortedException(request.url),
                    );
                  }),
                );
              }
              return pending.future;
            }
            response = jsonResponse({
              'messages': [
                {...messageJson, 'folder': folder},
              ],
              'failures': [],
            });
          }
          return http.StreamedResponse(
            Stream.value(response.bodyBytes),
            response.statusCode,
          );
        }),
      );
      final state = AppState(MemoryStorage())
        ..api = api
        ..authenticated = true
        ..accounts = [MailAccount.fromJson(accountJson)];
      addTearDown(state.dispose);

      final inbox = state.loadInbox();
      await Future<void>.delayed(Duration.zero);
      await state.selectMailbox('account', 'Archive');
      expect(started, ['INBOX', 'Archive']);
      expect(aborted, ['INBOX']);
      await inbox;
      expect(state.messages.single.folder, 'Archive');
      expect(state.error, isNull);

      final sent = state.selectMailbox('account', 'Sent');
      await Future<void>.delayed(Duration.zero);
      await state.logout(remote: false);
      expect(aborted, ['INBOX', 'Sent']);
      await sent;
      expect(state.messages, isEmpty);
    },
  );

  for (final selected in ['account', null]) {
    test(
      'mailbox removal cancels the affected inbox load ($selected)',
      () async {
        final stale = Completer<http.StreamedResponse>();
        final started = Completer<void>();
        var aborted = false;
        final other = {...accountJson, 'id': 'second'};
        final state = AppState(MemoryStorage())
          ..authenticated = true
          ..accounts = [
            MailAccount.fromJson(accountJson),
            MailAccount.fromJson(other),
          ]
          ..messages = [
            MailSummary.fromJson(messageJson),
            if (selected == null)
              MailSummary.fromJson({...messageJson, 'accountId': 'second'}),
          ]
          ..selectedAccountId = selected
          ..folder = selected == null ? 'INBOX' : 'Archive'
          ..folders = selected == null
              ? []
              : [
                  {'name': 'Archive'},
                ]
          ..api = ApiClient(
            'https://mail.example.test',
            client: MockClient.streaming((request, _) async {
              http.Response response;
              switch (request.url.pathSegments.last) {
                case 'accounts':
                  response = jsonResponse([other]);
                case 'conversations':
                case 'folders':
                  response = jsonResponse([]);
                default:
                  if (!started.isCompleted) {
                    started.complete();
                    final abort =
                        (request as http.AbortableRequest).abortTrigger!;
                    unawaited(
                      abort.then((_) {
                        aborted = true;
                        if (!stale.isCompleted) {
                          stale.completeError(
                            http.RequestAbortedException(request.url),
                          );
                        }
                      }),
                    );
                    return stale.future;
                  }
                  response = jsonResponse({
                    'messages': [
                      {...messageJson, 'accountId': 'second'},
                    ],
                    'failures': [],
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
        final pending = state.loadInbox();
        try {
          await started.future;
          await state.refresh(sync: false);
          expect(aborted, isTrue);
          expect(state.refreshing, isFalse);
          expect(state.selectedAccountId, isNull);
          expect(state.folder, 'INBOX');
          expect(state.folders, isEmpty);
          expect(state.messages.map((mail) => mail.accountId), [
            if (selected == null) 'second',
          ]);
          await state.selectMailbox('second');
          expect(state.messages.single.accountId, 'second');
          expect(state.error, isNull);
        } finally {
          if (!stale.isCompleted) {
            stale.complete(http.StreamedResponse(const Stream.empty(), 503));
          }
          await pending;
        }
      },
    );
  }

  test(
    'fresh inbox is published and revalidated during its cache write',
    () async {
      final storage = SlowInboxStorage();
      const etag = 'W/"mailisle-inbox-fresh"';
      final validators = <String?>[];
      final state = testState(
        storage: storage,
        withAccount: true,
        onInboxList: (request) async {
          final validator = request.headers['if-none-match'];
          validators.add(validator);
          if (validator == etag) return http.Response('', 304);
          final response = jsonResponse({
            'messages': [messageJson],
            'failures': [],
          });
          return http.Response.bytes(
            response.bodyBytes,
            200,
            headers: {...response.headers, 'etag': etag},
          );
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final observed = <(bool, List<String>)>[];
      state.addListener(() {
        observed.add((
          state.refreshing,
          state.messages.map((mail) => mail.id).toList(),
        ));
      });

      final refresh = state.loadInbox();
      await storage.writing.future;
      try {
        expect(observed.last.$1, isFalse);
        expect(observed.last.$2, [messageJson['id']]);
        expect(await storage.cached(state.scope, state.inboxKey), isNull);

        final published = state.messages;
        await state.loadInbox(showCached: true);
        expect(validators, [null, etag]);
        expect(state.messages, same(published));
        expect(await storage.cached(state.scope, state.inboxKey), isNull);
      } finally {
        storage.release.complete();
        await refresh;
      }
      expect(
        (await storage.cached(
          state.scope,
          state.inboxKey,
        ) as List).single['id'],
        messageJson['id'],
      );
    },
  );

  test(
    'inbox refresh reuses a validated list without writing it again',
    () async {
      final storage = TrackingInboxStorage();
      final validators = <String?>[];
      var unread = true;
      final state = testState(
        storage: storage,
        withAccount: true,
        onInboxList: (request) async {
          final validator = request.headers['if-none-match'];
          validators.add(validator);
          final etag = 'W/"mailisle-inbox-$unread"';
          if (validator == etag) return http.Response('', 304);
          final response = jsonResponse({
            'messages': [
              {...messageJson, 'unread': unread},
            ],
            'failures': [],
          });
          return http.Response.bytes(
            response.bodyBytes,
            200,
            headers: {...response.headers, 'etag': etag},
          );
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await state.loadInbox();
      final original = state.messages;

      state.offline = true;
      await state.loadInbox(showCached: true);
      expect(validators, [null, 'W/"mailisle-inbox-true"']);
      expect(state.messages, same(original));
      expect(state.offline, isFalse);
      expect(state.refreshing, isFalse);
      expect(storage.reads, 0);
      expect(storage.writes, 1);

      unread = false;
      await state.loadInbox();
      expect(state.messages.single.unread, isFalse);
      expect(storage.writes, 2);
      await state.loadInbox();
      expect(validators.last, 'W/"mailisle-inbox-false"');
      expect(storage.writes, 2);
    },
  );

  test(
    'an unchanged inbox reuses its list and skips local cache work',
    () async {
      final storage = TrackingInboxStorage();
      final unchanged = {...messageJson, 'id': 'unchanged-mail'};
      final arrived = {
        ...messageJson,
        'id': 'new-mail',
        'receivedAt': 1793745601000,
      };
      var unread = true;
      var requests = 0;
      final state = testState(
        storage: storage,
        withAccount: true,
        onInboxList: (_) async {
          requests++;
          return jsonResponse({
            'messages': [
              if (!unread) arrived,
              {...messageJson, 'unread': unread},
              unchanged,
            ],
            'failures': [],
          });
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await state.loadInbox();
      final original = state.messages;
      expect(storage.writes, 1);

      await state.loadInbox(showCached: true);
      expect(requests, 2);
      expect(state.messages, same(original));
      expect(state.visibleMessages, same(original));
      expect(storage.reads, 0);
      expect(storage.writes, 1);
      expect(state.refreshing, isFalse);

      unread = false;
      storage.failNextWrite = true;
      await state.loadInbox();
      expect(state.messages.first.id, 'new-mail');
      expect(state.messages[1].unread, isFalse);
      expect(state.messages.last, same(original.last));
      expect(storage.writes, 2);
      expect(state.error, contains('fixture inbox write failed'));

      await state.loadInbox();
      expect(storage.writes, 3);
      final saved = await storage.cached(state.scope, state.inboxKey) as List;
      expect(saved[1]['unread'], isFalse);
      expect(state.error, isNull);
    },
  );

  test('an inbox refresh reuses rows after saving a read status', () async {
    final storage = TrackingInboxStorage();
    final validators = <String?>[];
    final other = {...messageJson, 'id': 'other-mail'};
    var unread = true;
    final state = testState(
      storage: storage,
      withAccount: true,
      onInboxMessage: (_) async => jsonResponse(true),
      onInboxList: (request) async {
        validators.add(request.headers['if-none-match']);
        final response = jsonResponse({
          'messages': [
            {...messageJson, 'unread': unread},
            other,
          ],
          'failures': [],
        });
        return http.Response.bytes(
          response.bodyBytes,
          200,
          headers: {...response.headers, 'etag': 'W/"mailisle-inbox-$unread"'},
        );
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await state.loadInbox();

    unread = false;
    await state.markSeen(state.messages.first, true);
    final marked = state.messages;
    expect(marked.first.unread, isFalse);
    expect(storage.writes, 2);

    await state.loadInbox();
    expect(validators, [null, null]);
    expect(state.messages, same(marked));
    expect(storage.writes, 2);
    await state.loadInbox();
    expect(validators.last, 'W/"mailisle-inbox-false"');

    unread = true;
    storage.failNextWrite = true;
    await expectLater(
      state.markSeen(state.messages.first, false),
      throwsStateError,
    );
    expect(
      (await storage.cached(
        state.scope,
        state.inboxKey,
      ) as List).first['unread'],
      isFalse,
    );
    await state.loadInbox();
    expect(
      (await storage.cached(
        state.scope,
        state.inboxKey,
      ) as List).first['unread'],
      isTrue,
    );
    expect(state.messages.first.unread, isTrue);
  });

  test('quick mailbox switches reuse the folder list', () async {
    const first = [
      {'path': 'Archive', 'name': '归档'},
    ];
    const second = [
      {'path': 'Work', 'name': '工作'},
    ];
    const updated = [
      ...first,
      {'path': 'New', 'name': '新文件夹'},
    ];
    final refreshed = Completer<http.Response>();
    final requests = <String>[];
    final state = testState(
      withAccount: true,
      accountFixtures: [
        accountJson,
        {...accountJson, 'id': 'other'},
      ],
      onFolderList: (request) async {
        final id = request.url.pathSegments[3];
        requests.add(id);
        if (id == 'other') return jsonResponse(second);
        if (requests.length == 1) return jsonResponse(first);
        return refreshed.future;
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await state.selectMailbox('account');
    await state.selectMailbox('other');
    expect(state.folders, second);

    final returning = state.selectMailbox('account');
    Future<void>? reloading;
    try {
      expect(state.folders, first);
      await Future<void>.delayed(Duration.zero);
      expect(requests, ['account', 'other']);
      await returning;

      reloading = state.selectMailbox('account');
      await Future<void>.delayed(Duration.zero);
      expect(requests, ['account', 'other', 'account']);
      expect(state.folders, first);
    } finally {
      refreshed.complete(jsonResponse(updated));
      await returning;
      await reloading;
    }
    expect(state.folders, updated);
  });

  test(
    'folder requests are shared within a mailbox and cancelled on exit',
    () async {
      final started = <String>[], aborted = <String>[];
      final release = Completer<void>();
      const otherFolders = [
        {'path': 'OtherArchive', 'name': '第二个邮箱的归档'},
      ];
      final api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          http.Response response;
          if (request.url.path.endsWith('/folders')) {
            final id = request.url.pathSegments[3];
            started.add(id);
            if (id == 'account') {
              final abort = (request as http.AbortableRequest).abortTrigger!;
              await Future.any<void>([
                abort.then((_) => aborted.add(id)),
                release.future,
              ]);
              throw http.RequestAbortedException(request.url);
            }
            response = jsonResponse(otherFolders);
          } else {
            response = jsonResponse({'messages': [], 'failures': []});
          }
          return http.StreamedResponse(Stream.value(response.bodyBytes), 200);
        }),
      );
      final state = AppState(MemoryStorage())
        ..api = api
        ..authenticated = true
        ..accounts = [
          MailAccount.fromJson(accountJson),
          MailAccount.fromJson({...accountJson, 'id': 'other'}),
        ];
      addTearDown(state.dispose);
      final selections = [state.selectMailbox('account')];
      try {
        await Future<void>.delayed(Duration.zero);
        selections.add(state.selectMailbox('account', 'Archive'));
        await Future<void>.delayed(Duration.zero);
        expect(started, ['account']);
        expect(aborted, isEmpty);

        await state.selectMailbox('other');
        expect(started, ['account', 'other']);
        expect(aborted, ['account']);
        expect(state.folders, otherFolders);
        expect(state.error, isNull);

        selections.add(state.selectMailbox('account'));
        await Future<void>.delayed(Duration.zero);
        await state.logout(remote: false);
        expect(aborted, ['account', 'account']);
      } finally {
        release.complete();
        await Future.wait(selections);
      }
    },
  );

  test(
    'inbox keeps cached mail only for accounts that fail to refresh',
    () async {
      final unavailable = {
        ...messageJson,
        'id': 'cached-unavailable',
        'accountId': 'slow',
        'accountName': '慢邮箱',
        'accountEmail': 'slow@example.test',
      };
      final newMail = {
        ...messageJson,
        'id': 'new-healthy',
        'receivedAt': 1793745601000,
      };
      var attempt = 0;
      final storage = DelayedInboxRead('inbox:all:INBOX');
      final state = testState(
        storage: storage,
        withAccount: true,
        accountFixtures: [
          accountJson,
          {...accountJson, 'id': 'slow', 'email': 'slow@example.test'},
        ],
        onInboxMessage: (_) async => jsonResponse(true),
        onInboxList: (_) async {
          attempt++;
          return jsonResponse({
            'messages': attempt == 1 ? [messageJson, unavailable] : [newMail],
            'failures': [
              if (attempt == 2)
                {'accountId': 'slow', 'accountName': '慢邮箱', 'message': '连接超时'},
            ],
          });
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await state.loadInbox();
      // Model a list previously shown from disk without a server validator.
      state.messages = List.of(state.messages);
      final refreshing = state.loadInbox();
      await Future<void>.delayed(Duration.zero);
      final earlyMail = state.messages.map((m) => m.id).toList();
      final earlyWarnings = state.mailboxWarnings;
      final earlyRefreshing = state.refreshing;
      await state.markSeen(MailSummary.fromJson(newMail), true);
      storage.inbox.complete([messageJson, unavailable]);
      await refreshing;

      expect(earlyMail, ['new-healthy', 'cached-unavailable']);
      expect(earlyWarnings, ['慢邮箱：连接超时']);
      expect(earlyRefreshing, isFalse);
      expect(state.messages.map((m) => m.id), [
        'new-healthy',
        'cached-unavailable',
      ]);
      expect(state.messages.first.unread, isFalse);
      expect(state.mailboxWarnings, ['慢邮箱：连接超时']);
      final cached =
          await state.storage.cached(state.scope, state.inboxKey) as List;
      expect(cached.map((m) => m['id']), ['new-healthy', 'cached-unavailable']);

      await state.loadInbox();
      expect(state.messages.single.id, 'new-healthy');
      expect(state.mailboxWarnings, isEmpty);
    },
  );

  test(
    'a partial inbox can retry while fallback cache is still loading',
    () async {
      final storage = DelayedInboxRead('inbox:all:INBOX');
      final cached = {...messageJson, 'id': 'old-cache', 'accountId': 'slow'};
      var requests = 0;
      final state = testState(
        storage: storage,
        withAccount: true,
        accountFixtures: [
          accountJson,
          {...accountJson, 'id': 'slow'},
        ],
        onInboxList: (_) async {
          final partial = ++requests == 1;
          return jsonResponse({
            'messages': [
              {...messageJson, 'id': partial ? 'partial' : 'retried'},
            ],
            'failures': [
              if (partial)
                {'accountId': 'slow', 'accountName': '慢邮箱', 'message': '连接超时'},
            ],
          });
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final first = state.loadInbox();
      Future<void>? retry;
      try {
        await Future<void>.delayed(Duration.zero);
        expect(state.messages.single.id, 'partial');
        retry = state.loadInbox();
        await Future<void>.delayed(Duration.zero);
        expect(requests, 2);
        expect(state.messages.single.id, 'retried');
      } finally {
        storage.inbox.complete([cached]);
        await first;
        await retry;
      }
      expect(state.messages.single.id, 'retried');
      expect(state.mailboxWarnings, isEmpty);
    },
  );

  test(
    'repeated partial inbox refreshes reuse the list without extra disk work',
    () async {
      final storage = TrackingInboxStorage();
      final cached = {...messageJson, 'id': 'cached-mail', 'accountId': 'slow'};
      final fresh = {
        ...messageJson,
        'id': 'fresh-mail',
        'receivedAt': 1793745601000,
      };
      var partial = false;
      final validators = <String?>[];
      final state = testState(
        storage: storage,
        withAccount: true,
        accountFixtures: [
          accountJson,
          {...accountJson, 'id': 'slow'},
        ],
        onInboxList: (request) async {
          validators.add(request.headers['if-none-match']);
          final response = jsonResponse({
            'messages': partial ? [fresh] : [cached],
            'failures': [
              if (partial)
                {'accountId': 'slow', 'accountName': '慢邮箱', 'message': '连接超时'},
            ],
          });
          return http.Response.bytes(
            response.bodyBytes,
            200,
            headers: {
              ...response.headers,
              'etag': 'W/"mailisle-inbox-$partial"',
            },
          );
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await state.loadInbox();
      partial = true;
      await state.loadInbox();
      final merged = state.messages;
      expect(merged.map((mail) => mail.id), ['fresh-mail', 'cached-mail']);
      expect(state.mailboxWarnings, ['慢邮箱：连接超时']);
      expect(storage.reads, 0);
      expect(storage.writes, 2);

      await state.loadInbox(showCached: true);
      expect(validators, [null, 'W/"mailisle-inbox-false"', null]);
      expect(state.messages, same(merged));
      expect(state.refreshing, isFalse);
      expect(state.mailboxWarnings, ['慢邮箱：连接超时']);
      expect(storage.reads, 0);
      expect(storage.writes, 2);
    },
  );

  for (final showCached in [false, true]) {
    test(
      'partial inbox preserves mail when cache reading fails ($showCached)',
      () async {
        final storage = DelayedInboxRead('inbox:all:INBOX');
        final stored = {...messageJson, 'id': 'on-disk', 'accountId': 'slow'};
        final displayed = {...stored, 'id': 'on-screen'};
        final fresh = {
          ...messageJson,
          'id': 'new-mail',
          'receivedAt': 1793745601000,
        };
        final state = testState(
          storage: storage,
          withAccount: true,
          accountFixtures: [
            accountJson,
            {...accountJson, 'id': 'slow'},
          ],
          onInboxList: (_) async => jsonResponse({
            'messages': [fresh],
            'failures': [
              {'accountId': 'slow', 'accountName': '慢邮箱', 'message': '连接超时'},
            ],
          }),
        );
        addTearDown(state.dispose);
        await state.start();
        await state.authenticate('tester', 'fixture-password');
        await storage.cache(state.scope, state.inboxKey, [stored]);
        state.messages = [MailSummary.fromJson(displayed)];

        final refreshing = state.loadInbox(showCached: showCached);
        await Future<void>.delayed(Duration.zero);
        storage.inbox.completeError(StateError('fixture cache read failed'));
        await refreshing;

        expect(state.refreshing, isFalse);
        expect(state.offline, isFalse);
        expect(state.error, isNull);
        expect(state.messages.map((m) => m.id), ['new-mail', 'on-screen']);
        expect(state.mailboxWarnings, ['慢邮箱：连接超时', '本机缓存暂不可读']);
        expect(await storage.cached(state.scope, state.inboxKey), [stored]);
      },
    );
  }

  test(
    'folder navigation starts alongside the cache read and ignores old lists',
    () async {
      final sentRequested = Completer<void>();
      final sent = Completer<http.Response>();
      final firstInbox = Completer<http.Response>();
      var delayInbox = true;
      final folderRequests = <String>[];
      final storage = DelayedInboxRead();
      const directories = [
        {'path': 'INBOX', 'name': '收件箱'},
        {'path': 'Sent', 'name': '已发送'},
        {'path': 'Archive', 'name': '归档'},
      ];
      http.Response inbox(String folder) => jsonResponse({
        'messages': [
          {...messageJson, 'folder': folder},
        ],
        'failures': [],
      });
      final state = testState(
        storage: storage,
        withAccount: true,
        onInboxList: (request) async {
          final folder = request.url.queryParameters['folder']!;
          if (folder == 'INBOX' && delayInbox) {
            delayInbox = false;
            return firstInbox.future;
          }
          if (folder != 'Sent') return inbox(folder);
          sentRequested.complete();
          return sent.future;
        },
        onFolderList: (request) async {
          folderRequests.add(request.url.path);
          return jsonResponse(directories);
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final openingInbox = state.selectMailbox('account');
      await Future<void>.delayed(Duration.zero);
      expect(delayInbox, isFalse);
      expect(state.folders, directories);
      expect(state.refreshing, isTrue);
      expect(state.messages, isEmpty);
      storage.inbox.complete([
        {...messageJson, 'id': 'cached-inbox'},
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(state.messages.single.id, 'cached-inbox');

      final openingSent = state.selectMailbox('account', 'Sent');
      await sentRequested.future;
      expect(state.folders, directories);
      await state.selectMailbox('account', 'Archive');
      firstInbox.complete(inbox('INBOX'));
      sent.complete(inbox('Sent'));
      await Future.wait([openingInbox, openingSent]);

      expect(state.messages.single.folder, 'Archive');
      expect(state.folders, directories);
      expect(folderRequests, ['/api/v1/accounts/account/folders']);

      storage.inbox = Completer<List<Json>>();
      await state.selectMailbox('account');
      expect(state.messages.single.folder, 'INBOX');
      storage.inbox.complete([
        {...messageJson, 'id': 'late-cache'},
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(state.messages.single.id, messageJson['id']);
      expect(folderRequests, hasLength(1));

      // An explicit reselection can still refresh the folder directory.
      await state.selectMailbox('account');
      expect(folderRequests, hasLength(2));
    },
  );

  test(
    'classic reader shows the body before marking the mail as read',
    () async {
      final body = Completer<http.Response>();
      final read = Completer<http.Response>();
      final requests = <bool>[];
      var bodyRequests = 0;
      final state = testState(
        withAccount: true,
        onInboxMessage: (request) async {
          if (request.method == 'GET') {
            bodyRequests++;
            return body.future;
          }
          final seen = (jsonDecode(request.body) as Json)['seen'] as bool;
          requests.add(seen);
          return seen ? read.future : jsonResponse(true);
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await state.loadInbox();
      final summary = state.messages.single;

      final opening = state.openMessage(summary);
      final duplicate = state.openMessage(summary);
      await Future<void>.delayed(Duration.zero);
      expect(bodyRequests, 1);
      body.complete(jsonResponse(incomingDetailJson));
      final mail = await opening.timeout(const Duration(seconds: 2));
      expect(await duplicate, same(mail));
      expect(mail.bodyText, isNotEmpty);
      expect(state.messages.single.unread, isTrue);
      final unread = state.markSeen(summary, false);
      await Future<void>.delayed(Duration.zero);
      expect(requests, [true]);

      read.complete(jsonResponse(true));
      await unread;
      expect(requests, [true, false]);
      expect(state.messages.single.unread, isTrue);
      await state.openMessage(summary.withUnread(false));
      expect(bodyRequests, 2);
    },
  );

  test(
    'classic reader reuses the read status returned with the body',
    () async {
      final storage = SlowInboxStorage();
      final methods = <String>[];
      final state = testState(
        storage: storage,
        withAccount: true,
        onInboxMessage: (request) async {
          methods.add(request.method);
          if (request.method == 'GET') {
            return jsonResponse({
              ...incomingDetailJson,
              'summary': {...messageJson, 'unread': false},
            });
          }
          return jsonResponse(true);
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final summary = MailSummary.fromJson(messageJson);
      state.messages = [summary];

      Future<void>? markUnread;
      try {
        final detail = await state.openMessage(summary);
        await storage.writing.future.timeout(const Duration(seconds: 2));
        expect(detail.summary.unread, isFalse);
        expect(state.messages.single.unread, isFalse);
        markUnread = state.markSeen(summary, false);
        await Future<void>.delayed(Duration.zero);
        expect(methods, ['GET']);
      } finally {
        storage.release.complete();
        await markUnread;
      }
      expect(methods, ['GET', 'PATCH']);
      expect(state.messages.single.unread, isTrue);
    },
  );

  test(
    'the inbox publishes confirmed read status during a slow cache write',
    () async {
      final storage = SlowInboxStorage();
      final state = testState(
        storage: storage,
        withAccount: true,
        onInboxMessage: (_) async => jsonResponse(true),
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final summary = MailSummary.fromJson(messageJson);
      state.messages = [summary];
      final displayed = <bool>[];
      state.addListener(() => displayed.add(state.messages.single.unread));

      final marked = state.markSeen(summary, true);
      await storage.writing.future;
      try {
        expect(displayed, [false]);
        expect(await storage.cached(state.scope, state.inboxKey), isNull);
      } finally {
        storage.release.complete();
        await marked;
      }
      final saved = await storage.cached(state.scope, state.inboxKey) as List;
      expect(saved.single['unread'], isFalse);
      expect(displayed, [false]);
    },
  );

  test('changing the classic reader selection aborts the old body', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final requests = <String>[];
    var aborted = false;
    final api = ApiClient(
      'https://mail.example.test',
      client: MockClient.streaming((request, _) async {
        final id = request.url.pathSegments.last;
        requests.add(id);
        if (id == 'slow') {
          started.complete();
          final abort = (request as http.AbortableRequest).abortTrigger!;
          await Future.any<void>([
            abort.then((_) => aborted = true),
            release.future,
          ]);
          throw http.RequestAbortedException(request.url);
        }
        final response = jsonResponse(incomingDetailJson);
        return http.StreamedResponse(Stream.value(response.bodyBytes), 200);
      }),
    );
    final state = AppState(MemoryStorage())
      ..api = api
      ..authenticated = true;
    addTearDown(state.dispose);
    final first = expectLater(
      state.openMessage(MailSummary.fromJson({...messageJson, 'id': 'slow'})),
      throwsA(isA<ApiFailure>()),
    );
    try {
      await started.future;
      final body = await state.openMessage(
        MailSummary.fromJson({...messageJson, 'id': 'next', 'unread': false}),
      );
      expect(body.bodyText, '收到的聊天消息');
      expect(aborted, isTrue);
      expect(requests, ['slow', 'next']);
    } finally {
      release.complete();
      await first;
    }
  });

  test('inbox search reuses narrower and recent broader matches', () async {
    final state = testState(withAccount: true);
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    MailSummary mail(String subject) =>
        MailSummary.fromJson({...messageJson, 'subject': subject});
    final messages = CountingInboxMessages([
      for (var i = 0; i < 48; i++) mail('其他邮件 $i'),
      mail('发票归档'),
      mail('发票报销'),
    ]);
    state.messages = messages;
    state.setFilter('发票');
    final invoices = state.visibleMessages;
    expect(invoices.map((m) => m.subject), ['发票归档', '发票报销']);
    final reads = messages.reads;

    state.setFilter('发票归');
    expect(state.visibleMessages.single.subject, '发票归档');
    expect(messages.reads, reads);

    state.setFilter('发票');
    expect(state.visibleMessages, same(invoices));
    expect(messages.reads, reads);

    state.setFilter('其他');
    expect(state.visibleMessages, hasLength(48));
    expect(messages.reads, greaterThan(reads));

    state.messages = [...messages.entries, mail('发票归集')];
    state.setFilter('发票归');
    expect(state.visibleMessages.map((m) => m.subject), ['发票归档', '发票归集']);
  });

  testWidgets('the classic inbox reuses a filter while opening a message', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Completer<http.Response>? pendingChats;
    Completer<http.Response>? pendingInbox;
    var unread = false;
    http.Response inboxResponse() => jsonResponse({
      'messages': [
        {...messageJson, 'unread': unread},
      ],
      'failures': [],
    });
    final state = testState(
      withAccount: true,
      onConversationList: () async {
        final pending = pendingChats;
        return pending == null
            ? jsonResponse([conversationJson])
            : await pending.future;
      },
      onInboxList: (_) async => pendingInbox?.future ?? inboxResponse(),
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await state.loadInbox();
    state.setFilter('  SENDER@EXAMPLE.TEST  ');
    final matches = state.visibleMessages;
    expect(matches, hasLength(1));

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: const MaterialApp(home: MailShell()),
      ),
    );
    final inbox = find.descendant(
      of: find.byType(RefreshIndicator),
      matching: find.byType(ListView),
    );
    final list = tester.widget<ListView>(inbox);
    final chats = pendingChats = Completer<http.Response>();
    final syncing = state.loadConversations();
    await tester.pump();
    expect(state.syncingChats, isTrue);
    expect(tester.widget<ListView>(inbox), same(list));
    chats.complete(jsonResponse([conversationJson]));
    await syncing;

    final inboxResponseGate = pendingInbox = Completer<http.Response>();
    final refreshing = state.loadInbox();
    try {
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(tester.widget<ListView>(inbox), same(list));
    } finally {
      pendingInbox = null;
      inboxResponseGate.complete(inboxResponse());
      await refreshing;
    }
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(tester.widget<ListView>(inbox), same(list));

    await tester.tap(find.text(matches.single.subject));
    await tester.pumpAndSettle();
    final reader = find.byType(MessageReader);
    final opened = tester.widget<MessageReader>(reader);
    expect(state.visibleMessages, same(matches));
    state.setFilter('sender@example.test');
    expect(state.visibleMessages, same(matches));

    unread = true;
    await state.loadInbox();
    await tester.pump();
    expect(state.visibleMessages.single.unread, isTrue);
    expect(tester.widget<MessageReader>(reader), same(opened));
    state.setFilter('does not match');
    await tester.pump();
    expect(find.text('没有匹配的邮件'), findsOneWidget);
    expect(tester.widget<MessageReader>(reader), same(opened));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('going back aborts the phone reader before the exit animation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var started = false, aborted = false;
    final state = AppState(MemoryStorage())
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          started = true;
          await (request as http.AbortableRequest).abortTrigger;
          aborted = true;
          throw http.RequestAbortedException(request.url);
        }),
      )
      ..authenticated = true
      ..accounts = [MailAccount.fromJson(accountJson)]
      ..messages = [MailSummary.fromJson(messageJson)];
    addTearDown(state.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: const MaterialApp(home: MailShell()),
      ),
    );
    await tester.tap(find.text(state.messages.single.subject));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(MessageReader), findsOneWidget);
    expect(started, isTrue);
    expect(aborted, isFalse);

    await tester.pageBack();
    await tester.pump();
    expect(find.byType(MessageReader, skipOffstage: false), findsOneWidget);
    expect(aborted, isTrue);
    await tester.pump(const Duration(milliseconds: 10));
    expect(find.text('请求已取消', skipOffstage: false), findsNothing);
    await tester.pumpAndSettle();
    expect(find.byType(MessageReader), findsNothing);
    expect(aborted, isTrue);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('reselecting the current inbox keeps the desktop reader open', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var bodyRequests = 0, bodyAborts = 0;
    final release = Completer<void>();
    final state = AppState(MemoryStorage())
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final path = request.url.pathSegments.last;
          if (path == messageJson['id']) {
            bodyRequests++;
            final abort = (request as http.AbortableRequest).abortTrigger!;
            await Future.any<void>([
              release.future,
              abort.then((_) => bodyAborts++),
            ]);
            throw http.RequestAbortedException(request.url);
          }
          final response = path == 'folders'
              ? jsonResponse([])
              : jsonResponse({
                  'messages': [messageJson],
                  'failures': [],
                });
          return http.StreamedResponse(Stream.value(response.bodyBytes), 200);
        }),
      )
      ..authenticated = true
      ..accounts = [MailAccount.fromJson(accountJson)]
      ..messages = [MailSummary.fromJson(messageJson)];
    addTearDown(state.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: const MaterialApp(home: MailShell()),
      ),
    );

    try {
      await tester.tap(find.text(state.messages.single.subject));
      await tester.pump();
      expect(bodyRequests, 1);

      await tester.tap(find.widgetWithText(ListTile, '统一收件箱'));
      await tester.pump();
      expect(find.byType(MessageReader), findsOneWidget);
      expect(bodyAborts, 0);

      await tester.tap(find.widgetWithText(ListTile, '个人邮箱'));
      await tester.pumpAndSettle();
      expect(find.byType(MessageReader), findsNothing);
      expect(bodyAborts, 1);
      expect(bodyRequests, 1);
    } finally {
      release.complete();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('the classic reader keeps inline images after revalidation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const pixel =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPwywsCAAIcAQ9JQx6gAAAAAElFTkSuQmCC';
    final first = {
      ...messageJson,
      'id': 'first',
      'subject': '带图片的邮件',
      'unread': false,
    };
    final second = {...first, 'id': 'second', 'subject': '另一封邮件'};
    final validators = <String?>[], downloads = <String>[];
    var locator = 'first-image';
    var starred = false;
    final state = testState(
      withAccount: true,
      attachmentBytes: base64Decode(pixel),
      onAttachmentRequest: (request) => downloads.add(request.url.path),
      onInboxMessage: (request) async {
        if (request.url.pathSegments.last == 'second') {
          return jsonResponse({...incomingDetailJson, 'summary': second});
        }
        final validator = request.headers['if-none-match'];
        validators.add(validator);
        final tag = 'W/"mailisle-message-$locator${starred ? '-starred' : ''}"';
        if (validator == tag) return http.Response('', 304);
        final response = jsonResponse({
          ...incomingDetailJson,
          'summary': {...first, 'starred': starred},
          'bodyHtml': '<img src="cid:logo@test" width="20">',
          'attachments': [
            {
              'part': '1',
              'name': 'logo.png',
              'contentType': 'image/png',
              'size': 68,
              'contentId': 'logo@test',
              'inline': true,
              'downloadMessageId': locator,
            },
          ],
        });
        return http.Response.bytes(
          response.bodyBytes,
          200,
          headers: {...response.headers, 'etag': tag},
        );
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    state.messages = [
      MailSummary.fromJson(first),
      MailSummary.fromJson(second),
    ];
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: const MaterialApp(home: MailShell()),
      ),
    );
    Future<void> open(Json summary) async {
      await tester.tap(find.text(summary['subject'] as String).first);
      await tester.pumpAndSettle();
    }

    await open(first);
    final saved = state.messagePreview(state.messages.first);
    await open(second);
    await open(first);
    await open(second);
    await open(first);
    expect(downloads, ['/api/v1/messages/first-image/attachments/1']);
    expect(validators, [
      null,
      'W/"mailisle-message-first-image"',
      'W/"mailisle-message-first-image"',
    ]);
    expect(state.messagePreview(state.messages.first), same(saved));
    expect(find.byType(RawImage), findsWidgets);

    starred = true;
    await open(first);
    final starredPreview = state.messagePreview(state.messages.first);
    expect(starredPreview, isNot(same(saved)));
    expect(starredPreview?.summary.starred, isTrue);
    await open(second);
    await open(first);
    expect(downloads, ['/api/v1/messages/first-image/attachments/1']);

    locator = 'replacement-image';
    await open(first);
    expect(
      state.messagePreview(state.messages.first),
      isNot(same(starredPreview)),
    );
    expect(downloads.last, '/api/v1/messages/replacement-image/attachments/1');
    expect(downloads, hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test(
    'opening a cached message keeps it recent after a gateway timeout',
    () async {
      const etag = 'W/"mailisle-message-fixture"';
      final summaries = List.generate(
        5,
        (index) => {...messageJson, 'id': 'message-$index', 'unread': false},
      );
      final validators = <String?>[];
      final state = testState(
        withAccount: true,
        onInboxMessage: (request) async {
          final summary = summaries.firstWhere(
            (row) => row['id'] == request.url.pathSegments.last,
          );
          if (identical(summary, summaries.first)) {
            validators.add(request.headers['if-none-match']);
            if (validators.length == 2) return http.Response('', 504);
            if (validators.last == etag) return http.Response('', 304);
          }
          final response = jsonResponse({
            ...incomingDetailJson,
            'summary': summary,
          });
          return http.Response.bytes(
            response.bodyBytes,
            200,
            headers: {...response.headers, 'etag': etag},
          );
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final messages = summaries.map(MailSummary.fromJson).toList();
      for (final message in messages.take(4)) {
        await state.openMessage(message);
      }
      final first = messages.first;
      final cached = state.messagePreview(first);
      expect(cached, isNotNull);
      await expectLater(
        state.openMessage(first),
        throwsA(
          isA<ApiFailure>().having((error) => error.status, 'status', 504),
        ),
      );

      await state.openMessage(messages.last);
      expect(state.messagePreview(first), same(cached));
      expect(state.messagePreview(messages[1]), isNull);
      expect(await state.openMessage(first), same(cached));
      expect(validators, [null, etag, etag]);
    },
  );

  testWidgets('the classic reader shows a recent body while refreshing it', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final first = {
      ...messageJson,
      'id': 'first',
      'subject': '第一封邮件',
      'unread': false,
    };
    final second = {
      ...messageJson,
      'id': 'second',
      'subject': '第二封邮件',
      'unread': false,
    };
    final refresh = Completer<http.Response>();
    var firstRequests = 0;
    http.Response detail(Json summary, String text) => jsonResponse({
      ...incomingDetailJson,
      'summary': summary,
      'bodyText': text,
      'bodyHtml': null,
    });
    final state = testState(
      withAccount: true,
      onInboxMessage: (request) async {
        if (request.url.pathSegments.last == 'second') {
          return detail(second, '第二封的正文');
        }
        firstRequests++;
        if (firstRequests == 1) return detail(first, '第一封的正文');
        if (firstRequests == 2) return refresh.future;
        if (firstRequests == 3) {
          return http.Response('<html>Timeout</html>', 504);
        }
        if (firstRequests == 4) throw http.ClientException('fixture offline');
        return jsonResponse(null, 409);
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    state.messages = [
      MailSummary.fromJson(first),
      MailSummary.fromJson(second),
    ];
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: const MaterialApp(home: MailShell()),
      ),
    );
    await tester.tap(find.text('第一封邮件'));
    await tester.pumpAndSettle();
    expect(find.text('第一封的正文'), findsOneWidget);
    await tester.tap(find.text('第二封邮件'));
    await tester.pumpAndSettle();
    expect(find.text('第二封的正文'), findsOneWidget);

    await tester.tap(find.text('第一封邮件'));
    await tester.pump();
    expect(firstRequests, 2);
    expect(find.text('第一封的正文'), findsOneWidget);
    expect(find.text('第二封的正文'), findsNothing);
    final markUnread = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == '标记未读',
    );
    expect(tester.widget<IconButton>(markUnread).onPressed, isNull);
    refresh.complete(detail(first, '确认后的正文'));
    await tester.pumpAndSettle();
    expect(find.text('确认后的正文'), findsOneWidget);
    expect(tester.widget<IconButton>(markUnread).onPressed, isNotNull);

    for (final diagnostic in ['HTTP 504', '无法连接后端']) {
      await tester.tap(find.text('第一封邮件').first);
      await tester.pumpAndSettle();
      expect(find.text('确认后的正文'), findsOneWidget);
      expect(find.textContaining('正在显示本机缓存'), findsOneWidget);
      expect(find.textContaining(diagnostic), findsOneWidget);
      expect(tester.widget<IconButton>(markUnread).onPressed, isNull);
    }

    await tester.tap(find.text('第一封邮件').first);
    await tester.pumpAndSettle();
    expect(firstRequests, 5);
    expect(state.messagePreview(MailSummary.fromJson(first)), isNull);
    expect(find.text('确认后的正文'), findsNothing);
    expect(find.textContaining('正在显示本机缓存'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('closing the reader keeps its last displayed body', (tester) async {
    final pending = Completer<MailDetail>();
    final preview = MailDetail.fromJson({
      ...incomingDetailJson,
      'bodyText': '已经显示的正文',
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.push<void>(
                context,
                MaterialPageRoute(
                  builder: (_) => Scaffold(
                    appBar: AppBar(),
                    body: MessageReader(
                      future: pending.future,
                      initialDetail: preview,
                    ),
                  ),
                ),
              ),
              child: const Text('打开邮件'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开邮件'));
    await tester.pumpAndSettle();
    expect(find.text('已经显示的正文'), findsOneWidget);

    await tester.pageBack();
    await tester.pump();
    pending.complete(MailDetail.fromJson({
      ...incomingDetailJson,
      'bodyHtml': '<p>退出后才收到的排版正文</p>',
    }));
    await tester.pump(const Duration(milliseconds: 10));
    expect(find.byType(MessageReader, skipOffstage: false), findsOneWidget);
    expect(find.text('已经显示的正文', skipOffstage: false), findsOneWidget);
    expect(find.byType(MailHtmlBody, skipOffstage: false), findsNothing);
    await tester.pumpAndSettle();
    expect(find.byType(MessageReader), findsNothing);
  });

  Future<void> reader(
    WidgetTester tester,
    MailDetail detail, {
    double width = 1000,
    double pixelRatio = 1,
    List<int>? imageBytes,
    void Function(http.Request)? onImage,
  }) async {
    tester.view.physicalSize = Size(width * pixelRatio, 900 * pixelRatio);
    tester.view.devicePixelRatio = pixelRatio;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final state = testState(
      withAccount: true,
      attachmentBytes: imageBytes,
      onAttachmentRequest: (request) {
        expect(request.headers['Authorization'], 'Bearer test-session');
        onImage?.call(request);
      },
    );
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: MaterialApp(
          home: Scaffold(body: MessageReader(future: Future.value(detail))),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  MailDetail detail(
    String html, {
    String body = '正文',
    List attachments = const [],
  }) => MailDetail.fromJson({
    ...incomingDetailJson,
    'bodyHtml': html,
    'bodyText': body,
    'attachments': attachments,
  });

  testWidgets(
    'original mail renders nested table cells and skips hidden preheaders on phones',
    (tester) async {
      await reader(
        tester,
        detail('''<div style="background-color:#eef2ff;padding:12px">
      <div style="display:none">不应显示的预览文字</div>
      <table style="width:600px" border="1" cellpadding="8"><tr><td>项目</td><td><table border="1"><tr><td>嵌套表格正文</td></tr></table></td></tr></table>
      </div>'''),
        width: 390,
      );
      expect(find.byType(MailHtmlBody), findsOneWidget);
      expect(find.textContaining('不应显示的预览文字'), findsNothing);
      expect(find.textContaining('嵌套表格正文', findRichText: true), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('plain view keeps cleaned text through a metadata refresh', (
    tester,
  ) async {
    const html = '<p>第一段</p><p>第二段</p>';
    const text = '\n\n    第一段\n\n\n    第二段\n\n';
    final initial = detail(html, body: text);
    final pending = Completer<MailDetail>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageReader(future: pending.future, initialDetail: initial),
        ),
      ),
    );
    await tester.tap(find.byTooltip('查看纯文本'));
    await tester.pumpAndSettle();
    expect(find.text('第一段\n\n第二段'), findsOneWidget);
    final parsed = mailBodyDocument(initial);
    await tester.tap(find.byTooltip('查看排版'));
    await tester.pumpAndSettle();
    final refreshed = MailDetail.fromJson({
      ...incomingDetailJson,
      'summary': {...messageJson, 'subject': '更新后的主题'},
      'bodyHtml': html,
      'bodyText': text,
    });
    pending.complete(refreshed);
    await tester.pumpAndSettle();
    expect(find.text('更新后的主题'), findsOneWidget);
    await tester.tap(find.byTooltip('查看纯文本'));
    await tester.pumpAndSettle();
    expect(find.text('第一段\n\n第二段'), findsOneWidget);
    expect(mailBodyDocument(refreshed), same(parsed));
    expect(tester.takeException(), isNull);
  });
  testWidgets('external mail images render automatically without auth headers', (
    tester,
  ) async {
    const pixel =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPwywsCAAIcAQ9JQx6gAAAAAElFTkSuQmCC';
    final response = Completer<http.Response>();
    final requests = <http.Request>[];
    await http.runWithClient(
      () async {
        await reader(
          tester,
          detail(
            '<p>正文</p><img src="https://tracker.invalid/pixel" '
            'alt="附件图示" width="400" height="400"><p>图片下方的正文</p>',
          ),
          width: 320,
        );
        expect(find.text('显示外部图片'), findsNothing);
        expect(requests.single.url.host, 'tracker.invalid');
        expect(requests.single.headers.containsKey('authorization'), isFalse);
        expect(find.text('正在加载图片…'), findsOneWidget);
        final following = find.text('图片下方的正文', findRichText: true);
        final beforeImage = tester.getTopLeft(following);
        response.complete(http.Response.bytes(base64Decode(pixel), 200));
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(following).dy, closeTo(beforeImage.dy, 1));
        await tester.runAsync(
          () async => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pumpAndSettle();
        expect(find.text('外部图片：附件图示'), findsNothing);
        expect(find.byType(Image), findsOneWidget);
        expect(tester.getTopLeft(following).dy, closeTo(beforeImage.dy, 1));
        expect(tester.takeException(), isNull);
      },
      () => MockClient((request) {
        requests.add(request);
        return response.future;
      }),
    );
  });
  testWidgets('tracking pixels do not offer to load external images', (
    tester,
  ) async {
    await reader(
      tester,
      detail(
        '<p>正文</p><img src="https://tracker.invalid/pixel" width="1">'
        '<img src="https://tracker.invalid/css-pixel" style="height:1px">',
      ),
    );
    expect(find.text('显示外部图片'), findsNothing);
    expect(find.byType(Image), findsNothing);
  });
  const widePng =
      'iVBORw0KGgoAAAANSUhEUgAAAZAAAADIAQAAAADubopPAAAAIUlEQVR4nO3BMQEAAADCoPVPbQ0PoAAAAAAAAAAAAIAXAyfYAAEIK90SAAAAAElFTkSuQmCC';
  testWidgets('embedded data images decode at their displayed pixel width', (
    tester,
  ) async {
    // A 400 × 200 PNG displayed at 20 logical pixels on a 2× screen.
    await reader(
      tester,
      detail('<p>正文</p><img src="data:image/png;base64,$widePng" width="20">'),
      pixelRatio: 2,
    );
    await tester.runAsync(
      () async => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    final decoded = tester.widget<RawImage>(find.byType(RawImage)).image!;
    expect((decoded.width, decoded.height), (40, 20));
    expect(find.text('显示外部图片'), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets('oversized inline images decode within the phone reading width', (
    tester,
  ) async {
    await reader(
      tester,
      detail(
        '<p>正文</p><img src="data:image/png;base64,$widePng" width="1200">',
      ),
      width: 320,
    );
    await tester.runAsync(
      () async => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    final image = find.byType(RawImage);
    expect(tester.getSize(image).width, 272);
    final decoded = tester.widget<RawImage>(image).image!;
    expect((decoded.width, decoded.height), (272, 136));
    expect(tester.takeException(), isNull);
  });

  testWidgets('images in horizontal mail content retain their resolution', (
    tester,
  ) async {
    await reader(
      tester,
      detail(
        '<pre><img src="data:image/png;base64,$widePng" width="400"></pre>',
      ),
      width: 320,
    );
    await tester.runAsync(
      () async => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    final image = find.byType(RawImage);
    expect(tester.getSize(image).width, greaterThan(272));
    final decoded = tester.widget<RawImage>(image).image!;
    expect((decoded.width, decoded.height), (400, 200));
    expect(tester.takeException(), isNull);
  });

  testWidgets('widthless inline images decode within the phone reading width', (
    tester,
  ) async {
    await reader(
      tester,
      detail(
        '<table><tr><td><img src="data:image/png;base64,$widePng"></td></tr></table>',
      ),
      width: 320,
    );
    await tester.runAsync(
      () async => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    final decoded = tester.widget<RawImage>(find.byType(RawImage)).image!;
    expect((decoded.width, decoded.height), (272, 136));
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'CID images share their authenticated download when reader layout changes',
    (tester) async {
      const pixel =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPwywsCAAIcAQ9JQx6gAAAAAElFTkSuQmCC';
      final requests = <String>[];
      await reader(
        tester,
        detail(
          '<img src="cid:logo@test" width="20" height="20">',
          attachments: [
            {
              'part': '1',
              'name': 'logo.png',
              'contentType': 'image/png',
              'size': 68,
              'contentId': 'logo@test',
              'inline': true,
              'downloadMessageId': 'stored-message',
            },
          ],
        ),
        imageBytes: base64Decode(pixel),
        onImage: (request) => requests.add(request.url.path),
      );
      await tester.runAsync(
        () async => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();
      expect(requests, ['/api/v1/messages/stored-message/attachments/1']);
      expect(find.byType(Image), findsOneWidget);
      expect(find.text('附件 · 1'), findsNothing);
      await tester.tap(find.byTooltip('查看纯文本'));
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsNothing);
      await tester.tap(find.byTooltip('查看排版'));
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsOneWidget);
      expect(requests, hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('inline images stop when switching view or popping the reader', (
    tester,
  ) async {
    var requests = 0;
    final aborted = <int>[];
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final index = ++requests;
          await (request as http.AbortableRequest).abortTrigger;
          aborted.add(index);
          throw http.RequestAbortedException(request.url);
        }),
      );
    addTearDown(state.dispose);
    final mail = detail(
      '<img src="cid:logo@test" width="20">',
      attachments: [
        {
          'part': '1',
          'name': 'logo.png',
          'contentType': 'image/png',
          'size': 68,
          'contentId': 'logo@test',
          'inline': true,
        },
      ],
    );
    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.push<void>(
                  context,
                  MaterialPageRoute(
                    builder: (_) => Scaffold(
                      appBar: AppBar(),
                      body: MessageReader(future: Future.value(mail)),
                    ),
                  ),
                ),
                child: const Text('打开邮件'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开邮件'));
    await tester.pumpAndSettle();
    expect(requests, 1);
    expect(find.text('正在加载图片…'), findsOneWidget);

    await tester.tap(find.byTooltip('查看纯文本'));
    await tester.pumpAndSettle();
    expect(aborted, [1]);
    expect(find.byType(MailHtmlBody), findsNothing);

    await tester.tap(find.byTooltip('查看排版'));
    await tester.pumpAndSettle();
    expect(requests, 2);
    expect(find.text('正在加载图片…'), findsOneWidget);

    await tester.pageBack();
    await tester.pump();
    expect(aborted, [1, 2]);
    expect(find.byType(MailHtmlBody, skipOffstage: false), findsOneWidget);
    expect(find.text('正在加载图片…', skipOffstage: false), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.byType(MailHtmlBody), findsNothing);
    expect(requests, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an HTML refresh cancels only the removed inline image', (
    tester,
  ) async {
    final requests = <String>[];
    final aborted = <String>[];
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final part = request.url.pathSegments.last;
          requests.add(part);
          await (request as http.AbortableRequest).abortTrigger;
          aborted.add(part);
          throw http.RequestAbortedException(request.url);
        }),
      );
    addTearDown(state.dispose);

    Future<void> render(String html) async {
      final mail = detail(
        html,
        attachments: [
          for (final part in ['1', '2'])
            {
              'part': part,
              'name': '$part.png',
              'contentType': 'image/png',
              'size': 68,
              'contentId': 'logo$part@test',
              'inline': true,
            },
        ],
      );
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            home: Scaffold(body: MailHtmlBody(mail: mail)),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await render(
      '<div><img src="cid:logo1@test"></div><div><img src="cid:logo2@test"></div>',
    );
    expect(requests, ['1', '2']);
    await render('<div><img src="cid:logo2@test"></div>');
    expect(aborted, ['1']);
    expect(requests, ['1', '2']);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(aborted, ['1', '2']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an unchanged HTML refresh reuses inline image downloads', (
    tester,
  ) async {
    const pixel =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPwywsCAAIcAQ9JQx6gAAAAAElFTkSuQmCC';
    final requests = <String>[];
    final state = testState(
      withAccount: true,
      attachmentBytes: base64Decode(pixel),
      onAttachmentRequest: (request) {
        final path = request.url.path;
        final fail = path.contains('retry-locator') && !requests.contains(path);
        requests.add(path);
        if (fail) throw const ApiFailure('fixture unavailable');
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'test-password-long');

    Future<void> render(String locator, {bool reverse = false}) async {
      final files = [
        {
          'part': '1',
          'name': 'logo.png',
          'contentType': 'image/png',
          'size': 68,
          'contentId': 'logo@test',
          'inline': true,
          'downloadMessageId': locator,
        },
        {
          'part': '2',
          'name': 'second.png',
          'contentType': 'image/png',
          'size': 68,
          'contentId': 'second@test',
          'inline': true,
        },
      ];
      final mail = detail(
        '<div><img src="cid:logo@test" width="20"></div>',
        attachments: reverse ? files.reversed.toList() : files,
      );
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            home: Scaffold(body: MailHtmlBody(mail: mail)),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await render('first-locator');
    final body = find.byType(HtmlWidget);
    final triggers = tester.widget<HtmlWidget>(body).rebuildTriggers;
    await render('first-locator', reverse: true);
    expect(tester.widget<HtmlWidget>(body).rebuildTriggers, triggers);
    expect(requests, ['/api/v1/messages/first-locator/attachments/1']);
    await render('new-locator');
    expect(requests.last, '/api/v1/messages/new-locator/attachments/1');
    expect(requests, hasLength(2));
    await render('retry-locator');
    expect(find.text('图片暂不可用'), findsOneWidget);
    await render('retry-locator');
    expect(
      requests.where((path) => path.contains('retry-locator')),
      hasLength(2),
    );
    expect(find.text('图片暂不可用'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('hidden HTML previews stay out of chat and text display', () {
    expect(
      chatBodyText('预览文字\n正文', '<div style="display:none">预览文字</div><p>正文</p>'),
      '正文',
    );
  });
  test('old cached incoming content is fetched again for its styles', () async {
    final state = testState(withAccount: true);
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    final old = ChatEntry.fromJson({
      ...incomingEntryJson,
      'summary': {...messageJson, 'unread': false},
      'detail': {...incomingDetailJson, 'contentVersion': 0, 'bodyText': '旧缓存'},
    });
    expect(old.cachedDetail, isNull);
    final refreshed = await state.conversationBody(old);
    expect(refreshed.bodyText, '收到的聊天消息');
    expect(refreshed.contentVersion, mailContentVersion);
    expect(jsonEncode(refreshed.summary.toJson()), isNotEmpty);
  });
}
