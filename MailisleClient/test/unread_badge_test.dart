import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/main.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/chat_bubble.dart';
import 'package:mailisle/ui/chat_widgets.dart';
import 'package:mailisle/ui/conversation_pane.dart';
import 'package:mailisle/ui/message_reader.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

Json readDetail() => {
  ...incomingDetailJson,
  'summary': {...messageJson, 'unread': false},
};

ChatEntry uncachedIncoming([String id = 'incoming']) =>
    ChatEntry.fromJson({...incomingEntryJson, 'id': id, 'detail': null});

class Mailbox {
  int unread = 1,
      lists = 0,
      bodyRequests = 0,
      seenRequests = 0,
      capabilityRequests = 0;
  bool supportsReadConfirmation = true;
  Completer<http.Response>? delayedList, delayedBody, delayedSeen, delayedRead;
  late final state = testState(
    withAccount: true,
    entryFixtures: [incomingEntryJson],
    onCapabilities: () {
      capabilityRequests++;
      return {
        'conversationView': true,
        if (supportsReadConfirmation) 'conversationReadConfirmation': true,
      };
    },
    onConversationList: () async {
      lists++;
      final delayed = delayedList;
      delayedList = null;
      return delayed?.future ??
          jsonResponse([
            {...conversationJson, 'unreadCount': unread},
          ]);
    },
    onConversationBody: (_) async {
      bodyRequests++;
      final delayed = delayedBody;
      delayedBody = null;
      return delayed?.future ?? jsonResponse(readDetail());
    },
    onConversationSeen: () async {
      seenRequests++;
      return await delayedSeen?.future ?? jsonResponse(true);
    },
    onConversationRead: (_) async =>
        await delayedRead?.future ??
        jsonResponse({'marked': 1, 'remaining': 0, 'failures': []}),
  );

  Future<AppState> login() async {
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    return state;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'opening saves the unread snapshot before marking it read and pages older mail',
    (tester) async {
      final snapshot = Completer<http.Response>();
      var reads = 0;
      final cursors = <String?>[];
      Json older(String id, String subject, int at) => {
        ...incomingEntryJson,
        'id': id,
        'summary': {
          ...messageJson,
          'subject': subject,
          'unread': false,
          'receivedAt': at,
        },
        'detail': null,
      };
      final state = testState(
        withAccount: true,
        onConversationMessages: (request) async {
          if (request.url.queryParameters['view'] == 'unread') {
            return snapshot.future;
          }
          expect(request.url.queryParameters['view'], 'earlier');
          final cursor = request.url.queryParameters['beforeId'];
          cursors.add(cursor);
          return jsonResponse({
            'entries': cursor == null
                ? [
                    for (var i = 0; i < 12; i++)
                      older(i == 0 ? 'older' : 'older-$i', '之前的邮件 $i', 20 + i),
                  ]
                : [older('oldest', '最早一封', 10)],
            'next': cursor == null ? {'id': 'older', 'at': 20} : null,
          });
        },
        onConversationRead: (_) async {
          reads++;
          return jsonResponse({'marked': 1, 'remaining': 0, 'failures': []});
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      await tester.tap(find.text('测试发件人').first);
      await tester.pump();
      expect(reads, 0);
      expect(cursors, isEmpty);
      snapshot.complete(
        jsonResponse({
          'entries': [incomingEntryJson],
          'next': null,
        }),
      );
      await tester.pumpAndSettle();
      expect(reads, 1);
      expect(find.byKey(const ValueKey('incoming')), findsOneWidget);
      expect(find.byKey(const ValueKey('older')), findsNothing);

      await tester.tap(find.text('加载更多邮件'));
      await tester.pumpAndSettle();
      expect(cursors, [null]);
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('oldest')),
        120,
        scrollable: find.byWidgetPredicate(
          (widget) =>
              widget is Scrollable && widget.axisDirection == AxisDirection.up,
        ),
      );
      expect(cursors, [null, 'older']);
      expect(find.byKey(const ValueKey('oldest')), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('clicking the selected card retries a failed read without replacing its pane', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final retry = Completer<http.Response>();
    var reads = 0, timelines = 0, unread = 1;
    final state = testState(
      withAccount: true,
      entryFixtures: [{...incomingEntryJson, 'summary': {...messageJson, 'unread': false}}],
      onConversationMessages: (_) async {
        timelines++;
        return jsonResponse([{...incomingEntryJson, 'summary': {...messageJson, 'unread': false}}]);
      },
      onConversationList: () async => jsonResponse([{...conversationJson, 'unreadCount': unread}]),
      onConversationRead: (_) async => ++reads == 1
          ? jsonResponse({'marked': 0, 'remaining': 1, 'failures': []})
          : retry.future,
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试发件人').first);
    await tester.pumpAndSettle();
    expect(reads, 1);
    expect(find.byType(UnreadBadge), findsOneWidget);
    expect(state.error, contains('已读状态未同步'));
    final pane = tester.state(find.byType(ChatPane));
    final composer = find.byWidgetPredicate((widget) => widget is TextField &&
        widget.decoration?.hintText == '输入消息，将以邮件发送…');
    await tester.enterText(composer, '正在写的草稿');
    final before = timelines;
    await tester.tap(find.text('测试发件人').first);
    await tester.pump();
    expect(find.byType(UnreadBadge), findsNothing);
    expect(state.error, isNull);
    expect(tester.state(find.byType(ChatPane)), same(pane));
    expect(tester.widget<TextField>(composer).controller!.text, '正在写的草稿');
    await tester.tap(find.text('测试发件人').first);
    await tester.pump();
    expect(reads, 2);
    expect(timelines, before);
    unread = 0;
    retry.complete(jsonResponse({'marked': 1, 'remaining': 0, 'failures': []}));
    await tester.pumpAndSettle();
    expect(state.conversations.single.unreadCount, 0);
    expect(find.byType(UnreadBadge), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test(
    'opening a card hides its badge through stale refreshes but shows new mail',
    () async {
      final read = Completer<http.Response>();
      var requests = 0, unread = 3, lastAt = conversationJson['lastAt'] as int;
      final state = testState(
        withAccount: true,
        onConversationList: () async => jsonResponse([
          {...conversationJson, 'unreadCount': unread, 'lastAt': lastAt},
        ]),
        onConversationRead: (request) async {
          expect(request.url.path, '/api/v1/conversations/chat/seen');
          requests++;
          return read.future;
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final card = state.conversations.single;
      final opening = state.markConversationRead(card);
      expect(state.visibleConversations.single.unreadCount, 0);
      expect(state.conversations.single.unreadCount, 3);
      await state.markConversationRead(card);
      await Future<void>.delayed(Duration.zero);
      expect(requests, 1);
      await state.loadConversations();
      expect(state.visibleConversations.single.unreadCount, 0);
      expect(
        (await state.storage.cached(
          state.scope,
          'contact-conversations-v1',
        )).single['unreadCount'],
        3,
      );
      unread = 4;
      await state.loadConversations();
      expect(state.visibleConversations.single.unreadCount, 4);
      lastAt++;
      await state.loadConversations();
      expect(state.visibleConversations.single.unreadCount, 4);
      unread = 1;
      read.complete(
        jsonResponse({'marked': 3, 'remaining': 0, 'failures': []}),
      );
      await opening;
      expect(state.visibleConversations.single.unreadCount, 1);
    },
  );

  for (final partial in [false, true]) {
    test(
      'a failed card read restores the unread badge (partial: $partial)',
      () async {
        final read = Completer<http.Response>();
        final state = testState(
          withAccount: true,
          onConversationRead: (_) => read.future,
        );
        addTearDown(state.dispose);
        await state.start();
        await state.authenticate('tester', 'fixture-password');
        final opening = state.markConversationRead(state.conversations.single);
        expect(state.visibleConversations.single.unreadCount, 0);
        read.complete(
          partial
              ? jsonResponse({'marked': 0, 'remaining': 1, 'failures': []})
              : jsonResponse(null, 502),
        );
        await opening;
        expect(state.visibleConversations.single.unreadCount, 1);
        expect(state.error, isNotNull);
      },
    );
  }

  test('a late card read cannot clear a new login badge', () async {
    final read = Completer<http.Response>();
    final state = testState(
      withAccount: true,
      onConversationRead: (_) => read.future,
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final opening = state.markConversationRead(state.conversations.single);
    await state.logout(remote: false);
    await state.authenticate('tester', 'fixture-password');
    read.complete(jsonResponse({'marked': 1, 'remaining': 0, 'failures': []}));
    await opening;
    expect(state.visibleConversations.single.unreadCount, 1);
    expect(state.error, isNull);
  });

  for (final width in [410.0, 1200.0]) {
    testWidgets('a card clears immediately while its timeline is loading ($width)', (tester) async {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final timeline = Completer<http.Response>();
      final read = Completer<http.Response>();
      var unread = 1;
      final state = testState(
        withAccount: true,
        onConversationMessages: (_) => timeline.future,
        onConversationRead: (_) => read.future,
        onConversationList: () async => jsonResponse([
          {...conversationJson, 'unreadCount': unread},
        ]),
      );
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      expect(find.byType(UnreadBadge), findsOneWidget);
      await tester.tap(find.text('测试发件人'));
      await tester.pump();
      expect(state.visibleConversations.single.unreadCount, 0);
      expect(state.conversations.single.unreadCount, 1);
      expect(find.byType(UnreadBadge), findsNothing);
      timeline.complete(jsonResponse([]));
      await tester.pumpAndSettle();
      if (width < 800) {
        await tester.tap(find.byTooltip('返回对话'));
        await tester.pumpAndSettle();
        expect(find.byType(UnreadBadge), findsNothing);
      }
      unread = 0;
      read.complete(jsonResponse({'marked': 1, 'remaining': 0, 'failures': []}));
      await tester.pumpAndSettle();
      expect(state.conversations.single.unreadCount, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      state.dispose();
    });
  }

  test(
    'a proxy timeout keeps cached conversations and reports the outage',
    () async {
      http.Response? failure;
      final state = testState(
        withAccount: true,
        onConversationList: () async =>
            failure ?? jsonResponse([conversationJson]),
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final conversations = state.conversations;
      final inbox = state.messages = [MailSummary.fromJson(messageJson)];

      failure = jsonResponse(null, 502);
      await state.loadConversations();
      expect(state.offline, isFalse);
      expect(state.conversations.single.id, 'chat');

      failure = http.Response('<html>Gateway Timeout</html>', 504);
      await state.refresh(sync: false);
      expect(state.offline, isTrue);
      expect(state.error, contains('HTTP 504'));
      expect(state.conversations, same(conversations));
      expect(state.messages, same(inbox));

      state.conversations = [
        ...conversations,
        ChatConversation.fromJson({
          ...conversationJson,
          'accountId': 'removed',
          'accountIds': ['removed'],
        }),
      ];
      state.messages = [
        ...inbox,
        MailSummary.fromJson({...messageJson, 'accountId': 'removed'}),
      ];
      await state.refresh(sync: false);
      expect(state.conversations, conversations);
      expect(state.messages, inbox);

      failure = null;
      await state.loadConversations();
      expect(state.offline, isFalse);
      expect(state.error, isNull);
    },
  );

  test(
    'joining a busy sync preserves provider errors until a completed sync',
    () async {
      var busy = true;
      final state = testState(
        withAccount: true,
        onSyncReport: () async => {
          'syncing': busy,
          'failures': [],
          'warnings': [],
        },
      );
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      state.mailboxWarnings = ['Gmail：连接超时'];
      state.error = '上次同步失败';
      await state.loadConversations(sync: true);
      expect(state.mailboxWarnings, ['Gmail：连接超时']);
      expect(state.error, '上次同步失败');
      busy = false;
      await state.loadConversations(sync: true);
      expect(state.mailboxWarnings, isEmpty);
      expect(state.error, isNull);
      state.dispose();
    },
  );

  testWidgets('opening a card clears its badge before read confirmation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final mailbox = Mailbox();
    final state = await mailbox.login();
    final seen = Completer<http.Response>();
    mailbox.delayedSeen = seen;
    final read = mailbox.delayedRead = Completer<http.Response>();
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();
    expect(find.byType(UnreadBadge), findsOneWidget);
    await tester.tap(find.text('测试发件人'));
    final bubble = find.byType(ChatBubble);
    for (var frame = 0; frame < 5 && bubble.evaluate().isEmpty; frame++) {
      await tester.pump();
    }
    expect(bubble, findsOneWidget);
    expect(find.text('收到的聊天消息'), findsOneWidget);
    expect(find.byType(UnreadBadge), findsNothing);
    expect(state.conversations.single.unreadCount, 1);
    expect(mailbox.bodyRequests, 0);
    expect(mailbox.seenRequests, 1);
    await tester.tap(find.text('原始邮件'));
    final reader = find.byType(MessageReader, skipOffstage: false);
    for (var frame = 0; frame < 5 && reader.evaluate().isEmpty; frame++) {
      await tester.pump();
    }
    expect(reader, findsOneWidget);
    expect(
      find.descendant(
        of: reader,
        matching: find.text('收到的聊天消息', skipOffstage: false),
        skipOffstage: false,
      ),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    mailbox.unread = 0;
    read.complete(jsonResponse({'marked': 1, 'remaining': 0, 'failures': []}));
    seen.complete(jsonResponse(true));
    await tester.pumpAndSettle();
    expect(find.text('收到的聊天消息'), findsOneWidget);
    expect(find.byType(UnreadBadge), findsNothing);
    expect(state.conversations.single.unreadCount, 0);
    expect(
      (await state.storage.cached(
        state.scope,
        'contact-conversations-v1',
      )).single['unreadCount'],
      0,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    state.dispose();
  });

  test(
    'opening an unread body completes before the provider confirms Seen',
    () async {
      final mailbox = Mailbox();
      final state = await mailbox.login();
      final body = Completer<http.Response>();
      final seen = Completer<http.Response>();
      mailbox.delayedBody = body;
      mailbox.delayedSeen = seen;
      final entry = uncachedIncoming();
      final opening = state.conversationBody(entry);
      body.complete(
        jsonResponse({
          ...incomingDetailJson,
          'summary': {...messageJson, 'unread': true},
        }),
      );

      expect(
        (await opening.timeout(const Duration(seconds: 2))).summary.unread,
        isTrue,
      );
      expect(state.conversations.single.unreadCount, 1);

      final refreshed = Completer<void>();
      state.addListener(() {
        if (state.conversations.single.unreadCount == 0 &&
            !refreshed.isCompleted) {
          refreshed.complete();
        }
      });
      mailbox.unread = 0;
      seen.complete(jsonResponse(true));
      await refreshed.future;
      state.dispose();
    },
  );

  test('a closed reader does not refresh counts for a shared read body', () async {
    final mailbox = Mailbox()..unread = 0;
    final state = await mailbox.login();
    addTearDown(state.dispose);
    final listsBefore = mailbox.lists;
    final body = mailbox.delayedBody = Completer<http.Response>();
    var firstReaderOpen = true;
    final first = state.conversationBody(
      uncachedIncoming(),
      shouldLoad: () => firstReaderOpen,
    );
    await Future<void>.delayed(Duration.zero);
    expect(mailbox.bodyRequests, 1);
    final second = state.conversationBody(
      ChatEntry.fromJson({
        ...incomingEntryJson,
        'summary': {...messageJson, 'unread': false},
        'detail': null,
      }),
    );
    firstReaderOpen = false;
    state.cancelAbandonedConversationBodies();
    body.complete(jsonResponse(readDetail()));

    expect(second, same(first));
    expect((await second).summary.unread, isFalse);
    await Future<void>.delayed(Duration.zero);
    expect(mailbox.bodyRequests, 1);
    expect(mailbox.lists, listsBefore);
  });

  test('a slow body delays only later bodies from the same mailbox', () async {
    final slowStarted = Completer<void>();
    final slowResponse = Completer<http.Response>();
    final requests = <String>[];
    final state = testState(
      withAccount: true,
      accountFixtures: [
        accountJson,
        {...accountJson, 'id': 'other', 'email': 'other@example.test'},
      ],
      onConversationBody: (request) async {
        final id = request.url.pathSegments.last;
        requests.add(id);
        if (id == 'slow') {
          slowStarted.complete();
          return slowResponse.future;
        }
        return jsonResponse({...readDetail(), 'bodyText': id});
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    ChatEntry mail(String id, String accountId) => ChatEntry.fromJson({
      ...incomingEntryJson,
      'id': id,
      'summary': {...messageJson, 'accountId': accountId, 'unread': false},
      'detail': null,
    });

    final slow = expectLater(
      state.conversationBody(mail('slow', 'account')),
      throwsA(isA<Exception>()),
    );
    await slowStarted.future;
    final closed = state.conversationBody(
      mail('same', 'account'),
      shouldLoad: () => false,
    );
    final active = state.conversationBody(
      mail('same', 'account'),
      shouldLoad: () => true,
    );
    state.cancelAbandonedConversationBodies();
    final other = state.conversationBody(mail('other', 'other'));
    try {
      expect(active, same(closed));
      expect(
        (await other.timeout(const Duration(seconds: 2))).bodyText,
        'other',
      );
      expect(requests, ['slow', 'other']);
    } finally {
      slowResponse.complete(jsonResponse(null, 502));
      await slow;
      await active;
      await other;
    }
    expect(requests, ['slow', 'other', 'same']);
  });

  test('closing a queued reader settles it while another body is loading', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final requests = <String>[];
    final state = testState(
      withAccount: true,
      onConversationBody: (request) async {
        final id = request.url.pathSegments.last;
        requests.add(id);
        if (id == 'active') {
          started.complete();
          await release.future;
        }
        return jsonResponse({...readDetail(), 'bodyText': id});
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');

    final active = state.conversationBody(uncachedIncoming('active'));
    await started.future.timeout(const Duration(seconds: 2));
    var isOpen = true, cancelled = false;
    final abandoned = expectLater(
      state.conversationBody(
        uncachedIncoming('abandoned'),
        shouldLoad: () => isOpen,
      ),
      throwsA(isA<ApiFailure>()),
    ).then((_) => cancelled = true);
    final next = state.conversationBody(uncachedIncoming('next'));
    try {
      isOpen = false;
      state.cancelAbandonedConversationBodies();
      await Future<void>.delayed(Duration.zero);
      expect(cancelled, isTrue);
      expect(requests, ['active']);
    } finally {
      release.complete();
      await Future.wait([active, abandoned, next]);
    }
    expect(requests, ['active', 'next']);
  });

  test('timeline and visible prefetch replace loads without bypassing the mailbox queue', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final requests = <String>[];
    var aborted = false;
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..accounts = [MailAccount.fromJson(accountJson)]
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final id = request.url.pathSegments.last;
          requests.add(id);
          if (id == 'first') {
            started.complete();
            await Future.any<void>([
              (request as http.AbortableRequest).abortTrigger!.then((_) {
                aborted = true;
              }),
              release.future,
            ]);
            if (aborted) throw http.RequestAbortedException(request.url);
          }
          final response = jsonResponse({...readDetail(), 'bodyText': id});
          return http.StreamedResponse(Stream.value(response.bodyBytes), 200);
        }),
      );
    addTearDown(state.dispose);
    addTearDown(() => release.complete());
    ChatEntry cached(String id, {String? newLocator}) {
      final summary = {
        ...messageJson,
        'unread': false,
        'id': ?newLocator,
      };
      return ChatEntry.fromJson({
        ...incomingEntryJson,
        'id': id,
        'summary': summary,
        'detail': {
          ...readDetail(),
          'summary': summary,
          'bodyText': newLocator ?? 'cached-$id',
        },
      });
    }

    final first = state.conversationBody(uncachedIncoming('first'))..ignore();
    await started.future.timeout(const Duration(seconds: 2));
    final queued = state.conversationBody(uncachedIncoming('queued'));
    final latest = state.conversationBody(uncachedIncoming('latest'))..ignore();

    state.rememberConversation('chat', [
      cached('queued', newLocator: 'relocated'),
    ], null);
    state.rememberConversation('chat', [cached('queued')], null);
    expect(
      (await queued.timeout(const Duration(seconds: 2))).bodyText,
      'cached-queued',
    );
    expect(requests, ['first']);

    await state.conversationBody(cached('first'));
    expect(
      (await first.timeout(const Duration(seconds: 2))).bodyText,
      'cached-first',
    );
    expect((await latest.timeout(const Duration(seconds: 2))).bodyText, 'latest');
    expect(aborted, isTrue);
    expect(requests, ['first', 'latest']);
  });

  for (final keepOriginal in [false, true]) {
    test('queued cached bodies confirm only for active readers ($keepOriginal)', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      var seenRequests = 0, paneOpen = true;
      final state = testState(
        withAccount: true,
        onConversationBody: (_) async {
          started.complete();
          await release.future;
          return jsonResponse(readDetail());
        },
        onConversationSeen: () async {
          seenRequests++;
          return jsonResponse(true);
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final active = state.conversationBody(uncachedIncoming('slow'));
      try {
        const timeout = Duration(seconds: 2);
        await started.future.timeout(timeout);
        final original = state.conversationBody(
          uncachedIncoming(),
          shouldLoad: () => keepOriginal,
        );
        final cached = await state.conversationBody(
          ChatEntry.fromJson(incomingEntryJson),
          shouldLoad: () => paneOpen,
        ).timeout(timeout);
        expect(await original.timeout(timeout), same(cached));
        paneOpen = false;
        state.cancelAbandonedConversationBodies();
        expect(seenRequests, 0);
      } finally {
        release.complete();
        await active;
      }
      await Future<void>.delayed(Duration.zero);
      expect(seenRequests, keepOriginal ? 1 : 0);
    });
  }

  testWidgets('closing the last reader releases a pending conversation body', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final release = Completer<void>();
    final requests = <String>[];
    var aborted = false;
    var entries = <Json>[{...incomingEntryJson, 'detail': null}];
    final state = AppState(MemoryStorage())
      ..homeMode = 'chat'
      ..authenticated = true
      ..starting = false
      ..accounts = [MailAccount.fromJson(accountJson)]
      ..conversations = [ChatConversation.fromJson(conversationJson)]
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final id = request.url.pathSegments.last;
          Object data = {'drafts': []};
          if (id == 'chat') {
            data = entries;
          } else if (request.url.path.contains('/messages/')) {
            requests.add(id);
            if (id == 'incoming') {
              final abort = (request as http.AbortableRequest).abortTrigger!;
              await Future.any<void>([
                abort.then((_) => aborted = true),
                release.future,
              ]);
              if (aborted) throw http.RequestAbortedException(request.url);
            }
            data = {...readDetail(), 'bodyText': '下一封邮件正文'};
          }
          return http.StreamedResponse(
            Stream.value(jsonResponse(data).bodyBytes),
            200,
          );
        }),
      );
    addTearDown(state.dispose);
    try {
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.tap(find.text('测试发件人'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.text('原始邮件'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(MessageReader), findsOneWidget);
      expect(requests, ['incoming']);

      entries = [];
      state.syncRevision++;
      state.clearError();
      await tester.pump();
      expect(find.byType(ChatBubble, skipOffstage: false), findsNothing);
      expect(aborted, isFalse);

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(aborted, isTrue);

      entries = [{...incomingEntryJson, 'id': 'next', 'detail': null}];
      state.syncRevision++;
      state.clearError();
      await tester.pumpAndSettle();
      expect(requests, ['incoming', 'next']);
      expect(find.text('下一封邮件正文'), findsOneWidget);
    } finally {
      release.complete();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('switching chats releases bodies before transport cancellation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final requests = <String>[];
    final releaseSlow = Completer<void>();
    var slowCancelRequested = false;
    Json mail(String chat, String id, int date) => {
      ...incomingEntryJson,
      'id': id,
      'conversationId': chat,
      'summary': {
        ...messageJson,
        'receivedAt': date,
        'subject': id,
        'unread': false,
      },
      'detail': null,
    };
    final api = ApiClient(
      'https://mail.example.test',
      client: MockClient.streaming((request, _) async {
        final id = request.url.pathSegments.last;
        dynamic data = {'drafts': []};
        if (id == 'chat') {
          data = [mail('chat', 'queued', 1), mail('chat', 'slow', 2)];
        } else if (id == 'next-chat') {
          data = [mail('next-chat', 'next', 3)];
        } else if (request.url.path.contains('/messages/')) {
          requests.add(id);
          if (id == 'slow') {
            await (request as http.AbortableRequest).abortTrigger;
            slowCancelRequested = true;
            await releaseSlow.future;
            throw http.RequestAbortedException(request.url);
          }
          data = {...readDetail(), 'bodyText': '当前邮件正文'};
        }
        final response = jsonResponse(data);
        return http.StreamedResponse(Stream.value(response.bodyBytes), 200);
      }),
    );
    final state = AppState(MemoryStorage())
      ..homeMode = 'chat'
      ..api = api
      ..authenticated = true
      ..starting = false
      ..accounts = [MailAccount.fromJson(accountJson)]
      ..conversations = [
        ChatConversation.fromJson(conversationJson),
        ChatConversation.fromJson({
          ...conversationJson,
          'id': 'next-chat',
          'title': '第二位联系人',
          'participants': [
            {'email': 'next@example.test', 'name': '第二位联系人'},
          ],
        }),
      ];
    addTearDown(state.dispose);
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('queued'), findsOneWidget);
    expect(requests, ['slow']);

    try {
      await tester.tap(find.text('第二位联系人'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(slowCancelRequested, isTrue);
      expect(requests, ['slow', 'next']);
      await tester.pump();
      expect(find.text('当前邮件正文'), findsOneWidget);
    } finally {
      releaseSlow.complete();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('scrolling past pending bodies releases the mailbox queue', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final requests = <String>[];
    var abandoned = false;
    final state = AppState(MemoryStorage())
      ..homeMode = 'chat'
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final id = request.url.pathSegments.last;
          dynamic data = {'drafts': []};
          if (id == 'chat') {
            data = [
              for (var i = 0; i < 40; i++)
                {
                  ...incomingEntryJson,
                  'id': 'mail-$i',
                  'summary': {
                    ...messageJson,
                    'receivedAt': i,
                    'subject': '邮件 $i',
                    'unread': false,
                  },
                  'detail': null,
                },
            ];
          } else if (request.url.path.contains('/messages/')) {
            requests.add(id);
            if (id == 'mail-39' && !abandoned) {
              await (request as http.AbortableRequest).abortTrigger;
              abandoned = true;
              throw http.RequestAbortedException(request.url);
            }
            data = {...readDetail(), 'bodyText': '正文 $id'};
          }
          final response = jsonResponse(data);
          return http.StreamedResponse(Stream.value(response.bodyBytes), 200);
        }),
      )
      ..authenticated = true
      ..starting = false
      ..accounts = [MailAccount.fromJson(accountJson)]
      ..conversations = [ChatConversation.fromJson(conversationJson)];
    addTearDown(state.dispose);
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(requests, ['mail-39']);
    final originalEntries = tester
        .widgetList<ChatBubble>(find.byType(ChatBubble))
        .map((bubble) => bubble.entry.id)
        .toSet();
    expect(originalEntries.length, greaterThan(1));

    final timeline = find.descendant(
      of: find.byType(ChatPane),
      matching: find.byType(ListView),
    );
    final scroll = tester.widget<ListView>(timeline).controller!;
    scroll.jumpTo(1800);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(abandoned, isTrue);
    expect(requests.length, greaterThan(1));
    expect(requests.skip(1).any(originalEntries.contains), isFalse);
    await tester.pumpAndSettle();
    expect(find.textContaining('正文 mail-').hitTestable(), findsWidgets);

    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    expect(requests.where((id) => id == 'mail-39'), hasLength(2));
    expect(find.text('正文 mail-39'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('returning to latest cancels the historical body request', (
    tester,
  ) async {
    final requests = <String>[];
    var historyAborted = false;
    final latest = {
      ...incomingEntryJson,
      'id': 'latest',
      'summary': {...messageJson, 'unread': false},
      'detail': null,
    };
    final api = ApiClient(
      'https://mail.example.test',
      client: MockClient.streaming((request, _) async {
        final path = request.url.path;
        Object data = {'drafts': []};
        if (path.endsWith('/conversations/chat')) {
          data = [latest];
        } else if (path.contains('/messages/')) {
          final id = request.url.pathSegments.last;
          requests.add(id);
          if (id == 'historical') {
            await (request as http.AbortableRequest).abortTrigger;
            historyAborted = true;
            throw http.RequestAbortedException(request.url);
          }
          data = {...readDetail(), 'bodyText': '最新邮件正文'};
        }
        final response = jsonResponse(data);
        return http.StreamedResponse(Stream.value(response.bodyBytes), 200);
      }),
    );
    final conversation = ChatConversation.fromJson(conversationJson);
    final state = AppState(MemoryStorage())
      ..api = api
      ..authenticated = true
      ..accounts = [MailAccount.fromJson(accountJson)]
      ..conversations = [conversation];
    addTearDown(state.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          home: Scaffold(
            body: ChatPane(
              conversation: conversation,
              focused: uncachedIncoming('historical'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(requests, ['historical']);

    await tester.tap(find.text('已定位历史邮件 · 返回最新邮件'));
    await tester.pump();
    expect(historyAborted, isTrue);
    await tester.pumpAndSettle();
    expect(requests, ['historical', 'latest']);
    expect(find.text('最新邮件正文'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test(
    'a failed read does not clear the badge or request new counts',
    () async {
      final mailbox = Mailbox();
      final state = await mailbox.login();
      final lists = mailbox.lists;
      mailbox.delayedBody = Completer<http.Response>()
        ..complete(jsonResponse(null, 502));
      await expectLater(
        state.conversationBody(uncachedIncoming()),
        throwsA(isA<Exception>()),
      );
      expect(state.conversations.single.unreadCount, 1);
      expect(mailbox.lists, lists);
      state.dispose();
    },
  );

  test('duplicate cached opens share one read confirmation and can retry on failure', () async {
    final mailbox = Mailbox();
    final state = await mailbox.login();
    final response = Completer<http.Response>();
    mailbox.delayedSeen = response;

    final entry = ChatEntry.fromJson(incomingEntryJson);
    final detail = await state.conversationBody(entry);
    expect(detail.bodyText, '收到的聊天消息');
    expect(await state.conversationBody(entry), same(detail));
    await Future<void>.delayed(Duration.zero);
    expect(mailbox.seenRequests, 1);

    response.complete(jsonResponse(null, 500));
    await Future<void>.delayed(Duration.zero);
    expect(state.conversations.single.unreadCount, 1);
    expect(state.error, contains('已读状态未同步'));
    expect(mailbox.bodyRequests, 0);
    expect(mailbox.capabilityRequests, 1);

    mailbox.delayedSeen = null;
    mailbox.unread = 0;
    await state.conversationBody(entry);
    await Future<void>.delayed(Duration.zero);
    expect(mailbox.seenRequests, 2);
    expect(state.conversations.single.unreadCount, 0);
    state.dispose();
  });

  test('reopening cached messages shares their pending unread refresh', () async {
    final mailbox = Mailbox()..unread = 2;
    final state = await mailbox.login();
    addTearDown(state.dispose);
    final before = mailbox.lists;
    final first = ChatEntry.fromJson(incomingEntryJson);
    final second = ChatEntry.fromJson({...incomingEntryJson, 'id': 'second'});
    final oldCounts = Completer<http.Response>();
    final latestCounts = Completer<http.Response>();
    try {
      mailbox.delayedList = oldCounts;
      await state.conversationBody(first);
      await Future<void>.delayed(Duration.zero);
      expect(mailbox.lists - before, 1);

      mailbox.delayedList = latestCounts;
      await state.conversationBody(second);
      await Future<void>.delayed(Duration.zero);
      expect(mailbox.lists - before, 2);

      await Future.wait([
        state.conversationBody(first),
        state.conversationBody(second),
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(mailbox.seenRequests, 2);
      expect(mailbox.lists - before, 2);
    } finally {
      oldCounts.complete(jsonResponse([conversationJson]));
      latestCounts.complete(jsonResponse([
        {...conversationJson, 'unreadCount': 0},
      ]));
    }
    await Future<void>.delayed(Duration.zero);
    expect(state.conversations.single.unreadCount, 0);
  });

  test('reopening during read confirmation avoids a second request', () async {
    final mailbox = Mailbox();
    final state = await mailbox.login();
    addTearDown(state.dispose);
    final seen = mailbox.delayedSeen = Completer<http.Response>();
    final slowBody = Completer<http.Response>();
    final cached = ChatEntry.fromJson(incomingEntryJson);
    final otherSummary = {...messageJson, 'id': 'slow-locator', 'unread': false};
    final other = ChatEntry.fromJson({
      ...incomingEntryJson,
      'id': 'slow',
      'summary': otherSummary,
      'detail': null,
    });
    final before = mailbox.lists;
    await state.conversationBody(cached);
    await Future<void>.delayed(Duration.zero);
    expect(mailbox.seenRequests, 1);

    mailbox.delayedBody = slowBody;
    final loading = state.conversationBody(other);
    try {
      await Future<void>.delayed(Duration.zero);
      expect(mailbox.bodyRequests, 1);
      await state.conversationBody(cached);

      mailbox.unread = 0;
      mailbox.delayedSeen = null;
      seen.complete(jsonResponse(true));
      await Future<void>.delayed(Duration.zero);
      expect(state.conversations.single.unreadCount, 0);
    } finally {
      if (!seen.isCompleted) seen.complete(jsonResponse(true));
      slowBody.complete(
        jsonResponse({...readDetail(), 'summary': otherSummary}),
      );
      await loading;
      await Future<void>.delayed(Duration.zero);
    }
    expect(mailbox.seenRequests, 1);
    expect(mailbox.lists - before, 1);
  });

  for (final keepOriginal in [false, true]) {
    test('cached readers share the first queued confirmation ($keepOriginal)', () async {
      final mailbox = Mailbox();
      final state = await mailbox.login();
      addTearDown(state.dispose);
      final firstBody = Completer<http.Response>();
      final secondBody = Completer<http.Response>();
      final cached = ChatEntry.fromJson(incomingEntryJson);
      ChatEntry other(String id) => ChatEntry.fromJson({
        ...incomingEntryJson,
        'id': id,
        'summary': {...messageJson, 'id': id, 'unread': false},
        'detail': null,
      });
      http.Response body(ChatEntry entry) =>
          jsonResponse({...readDetail(), 'summary': entry.summary.toJson()});
      final first = other('first-slow'), second = other('second-slow');

      mailbox.delayedBody = firstBody;
      final firstLoad = state.conversationBody(first);
      await Future<void>.delayed(Duration.zero);
      expect(mailbox.bodyRequests, 1);
      var originalOpen = true;
      await state.conversationBody(cached, shouldLoad: () => originalOpen);
      mailbox.delayedBody = secondBody;
      final secondLoad = state.conversationBody(second);
      await state.conversationBody(cached);
      originalOpen = keepOriginal;
      expect(mailbox.seenRequests, 0);

      try {
        firstBody.complete(body(first));
        await firstLoad;
        await Future<void>.delayed(Duration.zero);
        expect(mailbox.bodyRequests, 2);
        expect(mailbox.seenRequests, 1);
      } finally {
        secondBody.complete(body(second));
        await secondLoad;
        await Future<void>.delayed(Duration.zero);
      }
      expect(mailbox.seenRequests, 1);
    });
  }

  for (final status in [405, 500]) {
    test(
      'old read confirmation response $status selects the legacy path for one session',
      () async {
        final mailbox = Mailbox()..supportsReadConfirmation = false;
        final state = await mailbox.login();
        addTearDown(state.dispose);
        mailbox.delayedSeen = Completer<http.Response>()
          ..complete(jsonResponse(null, status));
        mailbox.unread = 0;

        final detail = await state.conversationBody(
          ChatEntry.fromJson(incomingEntryJson),
        );
        expect(detail.bodyText, '收到的聊天消息');
        await Future<void>.delayed(Duration.zero);

        expect(mailbox.seenRequests, 1);
        expect(mailbox.bodyRequests, 1);
        expect(state.conversations.single.unreadCount, 0);
        expect(state.error, isNull);

        await state.conversationBody(
          ChatEntry.fromJson({...incomingEntryJson, 'id': 'another'}),
        );
        await Future<void>.delayed(Duration.zero);
        expect(mailbox.seenRequests, 1);
        expect(mailbox.bodyRequests, 2);
        expect(mailbox.capabilityRequests, status == 500 ? 1 : 0);

        await state.logout(remote: false);
        mailbox.delayedSeen = null;
        mailbox.supportsReadConfirmation = true;
        await state.authenticate('tester', 'fixture-password');
        await state.conversationBody(ChatEntry.fromJson(incomingEntryJson));
        await Future<void>.delayed(Duration.zero);
        expect(mailbox.seenRequests, 2);
        expect(mailbox.bodyRequests, 2);
      },
    );
  }

  test('concurrent legacy read errors share the server capability check', () async {
    final mailbox = Mailbox()..supportsReadConfirmation = false;
    final state = await mailbox.login();
    addTearDown(state.dispose);
    final seen = mailbox.delayedSeen = Completer<http.Response>();
    mailbox.unread = 0;
    await Future.wait([
      state.conversationBody(ChatEntry.fromJson(incomingEntryJson)),
      state.conversationBody(
        ChatEntry.fromJson({...incomingEntryJson, 'id': 'second'}),
      ),
    ]);
    await Future<void>.delayed(Duration.zero);
    expect(mailbox.seenRequests, 2);

    seen.complete(jsonResponse(null, 500));
    await Future<void>.delayed(Duration.zero);
    expect(mailbox.capabilityRequests, 1);
    expect(mailbox.bodyRequests, 2);
    expect(state.conversations.single.unreadCount, 0);
    expect(state.error, isNull);
  });

  test('an older list response cannot restore a cleared badge', () async {
    final mailbox = Mailbox();
    final state = await mailbox.login();
    final delayed = Completer<http.Response>();
    mailbox.delayedList = delayed;
    final old = state.loadConversations();
    await Future<void>.delayed(Duration.zero);
    mailbox.unread = 0;
    await state.conversationBody(uncachedIncoming());
    await Future<void>.delayed(Duration.zero);
    expect(state.conversations.single.unreadCount, 0);
    delayed.complete(jsonResponse([conversationJson]));
    await old;
    expect(state.conversations.single.unreadCount, 0);
    expect(
      (await state.storage.cached(
        state.scope,
        'contact-conversations-v1',
      )).single['unreadCount'],
      0,
    );
    state.dispose();
  });
  test('confirmed gone cache refreshes the badge and invalidates conversation content', () async {
    final mailbox = Mailbox();
    final state = await mailbox.login();
    final revision = state.syncRevision;
    mailbox.unread = 0;
    mailbox.delayedBody = Completer<http.Response>()
      ..complete(jsonResponse(null, 410));
    await expectLater(
      state.conversationBody(uncachedIncoming()),
      throwsA(isA<Exception>()),
    );
    await Future<void>.delayed(Duration.zero);
    expect(state.conversations.single.unreadCount, 0);
    expect(state.syncRevision, greaterThan(revision));
    state.dispose();
  });

  test('concurrent confirmations reconcile counts and preserve unread mail', () async {
    final mailbox = Mailbox()..unread = 3;
    final state = await mailbox.login();
    addTearDown(state.dispose);
    final before = mailbox.lists;
    final delayed = Completer<http.Response>();
    mailbox.delayedList = delayed;
    try {
      mailbox.unread = 2;
      await state.conversationBody(uncachedIncoming());
      await Future<void>.delayed(Duration.zero);
      expect(mailbox.lists - before, 1);

      mailbox.unread = 1;
      await state.conversationBody(uncachedIncoming('second-incoming'));
      await Future<void>.delayed(Duration.zero);
      expect(mailbox.lists - before, 2);
      expect(state.conversations.single.unreadCount, 1);
    } finally {
      delayed.complete(
        jsonResponse([
          {...conversationJson, 'unreadCount': 2},
        ]),
      );
    }
    await Future<void>.delayed(Duration.zero);
    expect(state.conversations.single.unreadCount, 1);
    // Reopening an old entry never blindly subtracts the remaining unread mail.
    await state.conversationBody(uncachedIncoming());
    await Future<void>.delayed(Duration.zero);
    expect(state.conversations.single.unreadCount, 1);
  });

  test(
    'read confirmations received together request unread counts once',
    () async {
      final mailbox = Mailbox()..unread = 3;
      final state = await mailbox.login();
      addTearDown(state.dispose);
      final before = mailbox.lists;
      final seen = mailbox.delayedSeen = Completer<http.Response>();
      final counts = mailbox.delayedList = Completer<http.Response>();
      final first = ChatEntry.fromJson(incomingEntryJson);
      final second = ChatEntry.fromJson({
        ...incomingEntryJson,
        'id': 'another',
      });
      await Future.wait([
        state.conversationBody(first),
        state.conversationBody(second),
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(mailbox.seenRequests, 2);

      mailbox.unread = 1;
      seen.complete(jsonResponse(true));
      await Future<void>.delayed(Duration.zero);
      expect(mailbox.lists - before, 1);
      counts.complete(
        jsonResponse([
          {...conversationJson, 'unreadCount': 1},
        ]),
      );
      await Future<void>.delayed(Duration.zero);

      expect(mailbox.lists - before, 1);
      expect(state.conversations.single.unreadCount, 1);
    },
  );

  test('read confirmation cancels a superseded sync list request', () async {
    final firstList = Completer<void>();
    final release = Completer<void>();
    final aborted = Completer<void>();
    var lists = 0;
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..accounts = [MailAccount.fromJson(accountJson)]
      ..conversations = [ChatConversation.fromJson(conversationJson)]
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final http.Response response;
          switch (request.url.pathSegments.last) {
            case 'sync':
              response = jsonResponse({'failures': [], 'warnings': []});
            case 'conversations':
              if (++lists == 1) {
                firstList.complete();
                final abort = (request as http.AbortableRequest).abortTrigger!;
                await Future.any<void>([
                  abort.then((_) => aborted.complete()),
                  release.future,
                ]);
                if (aborted.isCompleted) {
                  throw http.RequestAbortedException(request.url);
                }
              }
              response = jsonResponse([
                {...conversationJson, 'unreadCount': 0},
              ]);
            default:
              response = jsonResponse(readDetail());
          }
          return http.StreamedResponse(
            Stream.value(response.bodyBytes),
            response.statusCode,
            headers: response.headers,
          );
        }),
      );
    addTearDown(state.dispose);
    final syncing = state.loadConversations(sync: true);
    const timeout = Duration(seconds: 2);
    try {
      await firstList.future.timeout(timeout);
      await state.conversationBody(uncachedIncoming());
      await aborted.future.timeout(timeout);
      await syncing.timeout(timeout);
      await Future<void>.delayed(Duration.zero);
      expect(lists, 2);
      expect(state.conversations.single.unreadCount, 0);
      expect(state.syncRevision, 1);
      expect(state.error, isNull);
    } finally {
      release.complete();
      await syncing;
    }
  });

  test('mailbox removal cancels only its conversation bodies', () async {
    final release = Completer<void>();
    final requests = <String>[], aborted = <String>[];
    final other = {...accountJson, 'id': 'kept'};
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..accounts = [
        MailAccount.fromJson(accountJson),
        MailAccount.fromJson(other),
      ]
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final id = request.url.pathSegments.last;
          final http.Response response;
          if (id == 'accounts') {
            response = jsonResponse([other]);
          } else if (id == 'conversations') {
            response = jsonResponse([]);
          } else {
            requests.add(id);
            final abort = (request as http.AbortableRequest).abortTrigger!;
            await Future.any<void>([
              abort.then((_) => aborted.add(id)),
              release.future,
            ]);
            if (id != 'kept' || aborted.contains(id)) {
              throw http.RequestAbortedException(request.url);
            }
            response = jsonResponse({
              ...readDetail(),
              'summary': {...messageJson, 'accountId': 'kept', 'unread': false},
              'bodyText': '仍可阅读',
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
    ChatEntry mail(String id, String accountId) => ChatEntry.fromJson({
      ...incomingEntryJson,
      'id': id,
      'summary': {...messageJson, 'accountId': accountId, 'unread': false},
      'detail': null,
    });
    final active = expectLater(
      state.conversationBody(mail('active', 'account')),
      throwsA(isA<ApiFailure>()),
    );
    final queued = expectLater(
      state.conversationBody(mail('queued', 'account')),
      throwsA(isA<ApiFailure>()),
    );
    final kept = state.conversationBody(mail('kept', 'kept'));
    try {
      await state.conversationBody(ChatEntry.fromJson(incomingEntryJson));
      await Future<void>.delayed(Duration.zero);
      expect(requests, ['active', 'kept']);
      await state.refresh(sync: false);
      expect(aborted, ['active']);
      await Future.wait([active, queued]).timeout(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      expect(requests, ['active', 'kept']);
    } finally {
      release.complete();
      await Future.wait([active, queued, kept]);
    }
    expect((await kept).bodyText, '仍可阅读');
    expect(state.error, isNull);
  });

  for (final legacy in [false, true]) {
    test('obsolete read confirmations release their requests ($legacy)', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final pending = <String>[], aborted = <String>[];
      final other = {...accountJson, 'id': 'kept'};
      final state = AppState(MemoryStorage())
        ..authenticated = true
        ..accounts = [
          MailAccount.fromJson(accountJson),
          MailAccount.fromJson(other),
        ]
        ..api = ApiClient(
          'https://mail.example.test',
          client: MockClient.streaming((request, _) async {
            final segments = request.url.pathSegments;
            final http.Response response;
            if (segments.last == 'accounts') {
              response = jsonResponse([other]);
            } else if (segments.last == 'conversations') {
              response = jsonResponse([]);
            } else if (legacy && request.method == 'PATCH') {
              response = jsonResponse(null, 405);
            } else {
              final id = legacy ? segments.last : segments[segments.length - 2];
              pending.add(id);
              if (pending.length == 2) started.complete();
              if (request case http.AbortableRequest(:final abortTrigger?)) {
                await Future.any<void>([
                  abortTrigger.then((_) => aborted.add(id)),
                  release.future,
                ]);
                if (aborted.contains(id)) {
                  throw http.RequestAbortedException(request.url);
                }
              } else {
                await release.future;
              }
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
      ChatEntry cached(String id) => ChatEntry.fromJson({
        ...incomingEntryJson,
        'id': id,
        'summary': {...messageJson, 'accountId': id},
      });
      try {
        await Future.wait([
          state.conversationBody(cached('account')),
          state.conversationBody(cached('kept')),
        ]);
        await started.future.timeout(const Duration(seconds: 2));
        await state.refresh(sync: false);
        expect(aborted, ['account']);
        expect(state.error, isNull);

        await state.logout(remote: false);
        await Future<void>.delayed(Duration.zero);
        expect(aborted, ['account', 'kept']);
        expect(state.error, isNull);
      } finally {
        release.complete();
      }
    });
  }

  test('logout cancels active and queued conversation bodies', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final requests = <String>[];
    var aborted = false;
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          requests.add(request.url.pathSegments.last);
          if (!started.isCompleted) started.complete();
          await Future.any<void>([
            (request as http.AbortableRequest).abortTrigger!.then((_) {
              aborted = true;
            }),
            release.future,
          ]);
          throw http.RequestAbortedException(request.url);
        }),
      );
    addTearDown(state.dispose);
    addTearDown(() => release.complete());
    final active = expectLater(
      state.conversationBody(uncachedIncoming('active')),
      throwsA(isA<ApiFailure>()),
    );
    await started.future.timeout(const Duration(seconds: 2));
    final queued = expectLater(
      state.conversationBody(uncachedIncoming('queued')),
      throwsA(isA<ApiFailure>()),
    );

    await state.logout(remote: false);
    await Future.wait([active, queued]).timeout(const Duration(seconds: 2));
    expect(aborted, isTrue);
    expect(requests, ['active']);
  });

  test(
    'a late read from a previous login cannot change the new session',
    () async {
      final mailbox = Mailbox();
      final state = await mailbox.login();
      final delayed = Completer<http.Response>();
      mailbox.delayedBody = delayed;
      final old = expectLater(
        state.conversationBody(uncachedIncoming()),
        throwsA(isA<ApiFailure>()),
      );
      await Future<void>.delayed(Duration.zero);
      await state.logout(remote: false);
      mailbox.unread = 7;
      await state.authenticate('tester', 'fixture-password');
      final lists = mailbox.lists;
      delayed.complete(jsonResponse(readDetail()));
      await old;
      await Future<void>.delayed(Duration.zero);
      expect(state.conversations.single.unreadCount, 7);
      expect(mailbox.lists, lists);
      state.dispose();
    },
  );
}
