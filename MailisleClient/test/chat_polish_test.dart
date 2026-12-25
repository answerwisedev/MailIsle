import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mailisle/app_state.dart';
import 'package:mailisle/main.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/chat_bubble.dart';
import 'package:mailisle/ui/chat_link_text.dart';
import 'package:mailisle/ui/chat_widgets.dart';
import 'package:mailisle/ui/conversation_pane.dart';
import 'package:mailisle/ui/message_reader.dart';

import 'support/fakes.dart';

class CountingConversations extends ListBase<ChatConversation> {
  CountingConversations(this.entries);
  final List<ChatConversation> entries;
  int reads = 0;

  @override
  int get length => entries.length;
  @override
  set length(int value) => throw UnsupportedError('read-only test list');
  @override
  ChatConversation operator [](int index) {
    reads++;
    return entries[index];
  }

  @override
  void operator []=(int index, ChatConversation value) =>
      throw UnsupportedError('read-only test list');
}

void main() {
  test('conversation dates distinguish today, yesterday and older years', () {
    final now = DateTime(2026, 11, 3, 12);
    String label(DateTime date) =>
        conversationTime(date.millisecondsSinceEpoch, now: now);
    expect(label(DateTime(2026, 11, 3, 9, 5)), '09:05');
    expect(label(DateTime(2026, 11, 2, 23)), '昨天');
    expect(label(DateTime(2026, 10, 30)), '10月30日');
    expect(label(DateTime(2025, 11, 3)), '2025/11/3');
    expect(
      conversationTime(
        DateTime(2026, 12, 31).millisecondsSinceEpoch,
        now: DateTime(2027, 1, 1),
      ),
      '昨天',
    );
  });

  test('only repeated reply or forward prefixes are folded', () {
    expect(conversationSubject('Re: 回复： Fwd: 讨论时间'), '讨论时间');
    expect(conversationSubject('更新：讨论时间'), '更新：讨论时间');
  });

  void viewport(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets('switching senders reuses the loaded timeline and reply target', (
    tester,
  ) async {
    viewport(tester, const Size(1440, 1000));
    final sent = <Json>[];
    var timelineRequests = 0;
    final state = testState(
      withAccount: true,
      accountFixtures: [
        accountJson,
        {
          ...accountJson,
          'id': 'second',
          'email': 'second@example.test',
          'identities': [
            {'email': 'second@example.test', 'name': '第二个邮箱'},
          ],
        },
      ],
      onConversationMessages: (_) async {
        timelineRequests++;
        return jsonResponse([
          outgoingEntryJson,
          {
            ...outgoingEntryJson,
            'id': 'second-entry',
            'summary': {
              ...(outgoingEntryJson['summary'] as Json),
              'id': 'second-message',
              'accountId': 'second',
              'accountEmail': 'second@example.test',
              'messageId': '<second@example.test>',
            },
          },
        ]);
      },
      onSend: sent.add,
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试发件人'));
    await tester.pumpAndSettle();
    expect(timelineRequests, 1);

    await tester.tap(find.byTooltip('展开邮件选项'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byWidgetPredicate(
        (widget) =>
            widget is DropdownButton<String> &&
            widget.items?.any(
                  (item) => item.value == 'second|second@example.test',
                ) ==
                true,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('second@example.test').last);
    await tester.pumpAndSettle();
    expect(timelineRequests, 1);

    await tester.enterText(
      find.widgetWithText(TextField, '输入消息，将以邮件发送…'),
      '从第二个邮箱回复',
    );
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, '发送'));
    await tester.pumpAndSettle();
    expect(sent.single['accountId'], 'second');
    expect(sent.single['inReplyTo'], '<second@example.test>');
  });

  testWidgets(
    '800px desktop keeps both panes and keyboard sending keeps focus',
    (tester) async {
      viewport(tester, const Size(800, 600));
      final sent = <Json>[];
      final state = testState(withAccount: true, onSend: sent.add);
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      await tester.tap(find.text('测试发件人'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('返回对话'), findsNothing);
      expect(find.byTooltip('邮箱设置'), findsOneWidget);
      expect(find.text('Re: 跨平台邮件测试'), findsNothing);
      expect(find.text('跨平台邮件测试'), findsNWidgets(2)); // list + first bubble
      final input = find.widgetWithText(TextField, '输入消息，将以邮件发送…');
      await tester.enterText(input, 'keyboard reply');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(sent, isEmpty);
      for (final modifier in [
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.metaLeft,
      ]) {
        await tester.enterText(input, 'keyboard reply');
        await tester.pump();
        await tester.sendKeyDownEvent(modifier);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(modifier);
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(input).focusNode!.hasFocus, isTrue);
      }
      expect(sent, hasLength(2));
      expect(
        sent.every((mail) => mail['bodyText'] == 'keyboard reply'),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'selecting the open desktop conversation keeps its draft and requests',
    (tester) async {
      viewport(tester, const Size(1200, 900));
      var timelineRequests = 0;
      final state = testState(
        withAccount: true,
        onConversationMessages: (_) async {
          timelineRequests++;
          return jsonResponse([outgoingEntryJson]);
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      final row = find.text('测试发件人').first;
      await tester.tap(row);
      await tester.pumpAndSettle();
      final input = find.widgetWithText(TextField, '输入消息，将以邮件发送…');
      await tester.enterText(input, '还在编辑的回复');
      await tester.pump();
      final controller = tester.widget<TextField>(input).controller;
      expect(timelineRequests, 1);

      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(timelineRequests, 1);
      expect(tester.widget<TextField>(input).controller, same(controller));
      expect(controller!.text, '还在编辑的回复');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('a failed first timeline refresh retries only that conversation', (
    tester,
  ) async {
    viewport(tester, const Size(1200, 900));
    final retry = Completer<http.Response>();
    var timelineRequests = 0, syncRequests = 0;
    final state = testState(
      withAccount: true,
      onConversationMessages: (_) async => ++timelineRequests == 1
          ? http.Response(
              '<html>Bad Gateway</html>',
              502,
              headers: {'content-type': 'text/html'},
            )
          : retry.future,
      onSyncReport: () async {
        syncRequests++;
        return {'failures': [], 'warnings': []};
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人'));
    await tester.pumpAndSettle();
    final failure = find.textContaining('HTTP 502');
    final placeholder = find.text('发一封邮件，开始聊吧');
    expect(failure, findsOneWidget);
    expect(placeholder, findsNothing);
    final priorSyncRequests = syncRequests;
    await tester.tap(find.byTooltip('重试加载对话'));
    await tester.pump();
    expect(timelineRequests, 2);
    expect(syncRequests, priorSyncRequests);
    expect(failure, findsNothing);
    expect(find.byType(CircularProgressIndicator), findsWidgets);

    retry.complete(jsonResponse([outgoingEntryJson]));
    await tester.pumpAndSettle();
    expect(find.byType(ChatBubble), findsOneWidget);
    expect(find.byTooltip('刷新对话'), findsOneWidget);
    expect(failure, findsNothing);
    expect(timelineRequests, 2);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('sync bursts let the first conversation load finish', (
    tester,
  ) async {
    viewport(tester, const Size(1200, 900));
    final first = Completer<http.Response>();
    final validators = <String?>[];
    const tag = 'W/"mailisle-conversations-initial"';
    final timeline = jsonResponse([outgoingEntryJson]);
    final state = testState(
      withAccount: true,
      onConversationMessages: (request) async {
        validators.add(request.headers['if-none-match']);
        return validators.length == 1 ? first.future : http.Response('', 304);
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人').first);
    await tester.pump();
    try {
      for (var i = 0; i < 3; i++) {
        await state.loadConversations(sync: true);
        await tester.pump();
      }
      expect(validators, [null]);
    } finally {
      first.complete(http.Response.bytes(timeline.bodyBytes, 200, headers: {
        ...timeline.headers,
        'etag': tag,
      }));
      await tester.pumpAndSettle();
    }
    expect(find.text('发出的聊天消息'), findsOneWidget);
    expect(validators, [null, tag]);
  });

  testWidgets('manual refreshes share the pending conversation load', (
    tester,
  ) async {
    viewport(tester, const Size(1200, 900));
    final pending = Completer<http.Response>();
    final validators = <String?>[];
    const tag = 'W/"mailisle-conversations-manual"';
    final timeline = jsonResponse([outgoingEntryJson]);
    final state = testState(
      withAccount: true,
      onSyncReport: () async => {'syncing': true},
      onConversationMessages: (request) async {
        validators.add(request.headers['if-none-match']);
        return validators.last == tag ? http.Response('', 304) : pending.future;
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人').first);
    await tester.pump();
    try {
      for (var i = 0; i < 2; i++) {
        await tester.tap(find.byTooltip('刷新对话'));
        await tester.pump();
      }
      expect(validators, [null]);
    } finally {
      pending.complete(http.Response.bytes(timeline.bodyBytes, 200, headers: {
        ...timeline.headers,
        'etag': tag,
      }));
      await tester.pumpAndSettle();
    }
    expect(find.text('发出的聊天消息'), findsOneWidget);
    expect(validators, [null, tag]);
  });

  testWidgets('sync bursts share an active timeline request', (tester) async {
    viewport(tester, const Size(1200, 900));
    final firstRefresh = Completer<http.Response>();
    final followUp = Completer<http.Response>();
    final validators = <String?>[];
    const tag = 'W/"mailisle-conversations-interim"';
    http.Response timeline(String body, {String? etag}) {
      final response = jsonResponse([
        {
          ...outgoingEntryJson,
          'detail': {...outgoingEntryJson['detail'] as Json, 'bodyText': body},
        },
      ]);
      return http.Response.bytes(response.bodyBytes, 200, headers: {
        ...response.headers,
        'etag': ?etag,
      });
    }

    final state = testState(
      withAccount: true,
      onConversationMessages: (request) async {
        validators.add(request.headers['if-none-match']);
        if (validators.length == 1) return timeline('会话原有邮件');
        if (validators.length == 2) return firstRefresh.future;
        return followUp.future;
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人').first);
    await tester.pumpAndSettle();
    expect(find.text('会话原有邮件'), findsOneWidget);

    try {
      for (var i = 0; i < 3; i++) {
        await state.loadConversations(sync: true);
        await tester.pump();
      }
      expect(validators, [null, null]);
      firstRefresh.complete(timeline('先返回的会话邮件', etag: tag));
      await tester.pumpAndSettle();
      expect(find.text('先返回的会话邮件'), findsOneWidget);
      expect(validators, [null, null, tag]);
    } finally {
      if (!firstRefresh.isCompleted) {
        firstRefresh.complete(timeline('先返回的会话邮件', etag: tag));
      }
      followUp.complete(timeline('最终同步的会话邮件'));
      await tester.pumpAndSettle();
    }
    expect(find.text('最终同步的会话邮件'), findsOneWidget);
  });

  testWidgets(
    'an expanded message stays expanded across unchanged and updated timelines',
    (tester) async {
      viewport(tester, const Size(1200, 900));
      final entry = {
        ...incomingEntryJson,
        'summary': {...messageJson, 'unread': false},
        'detail': {...incomingDetailJson, 'bodyText': '当前正文\n\n> 引用正文'},
      };
      var entries = <Json>[entry];
      var unavailable = false;
      final validators = <String?>[];
      final state = testState(
        withAccount: true,
        onConversationMessages: (request) async {
          final validator = request.headers['if-none-match'];
          validators.add(validator);
          if (unavailable) {
            return http.Response('<html>Unavailable</html>', 503);
          }
          final tag = 'W/"mailisle-conversations-${entries.length}"';
          if (validator == tag) return http.Response('', 304);
          final response = jsonResponse(entries);
          return http.Response.bytes(
            response.bodyBytes,
            200,
            headers: {...response.headers, 'etag': tag},
          );
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      await tester.tap(find.text('测试发件人'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('展开完整正文'));
      await tester.pumpAndSettle();
      expect(find.text('收起引用和长文'), findsOneWidget);

      unavailable = true;
      await tester.tap(find.byTooltip('刷新对话'));
      await tester.pumpAndSettle();
      expect(find.textContaining('HTTP 503'), findsOneWidget);
      expect(find.text('收起引用和长文'), findsOneWidget);

      unavailable = false;
      await tester.tap(find.byTooltip('刷新对话'));
      await tester.pumpAndSettle();
      expect(validators, [
        null,
        'W/"mailisle-conversations-1"',
        'W/"mailisle-conversations-1"',
      ]);
      expect(find.text('收起引用和长文'), findsOneWidget);
      expect(find.textContaining('HTTP 503'), findsNothing);
      expect(find.textContaining('服务返回了非信屿响应'), findsNothing);

      entries = [entry, outgoingEntryJson];
      await tester.tap(find.byTooltip('刷新对话'));
      await tester.pumpAndSettle();

      expect(find.text('发出的聊天消息'), findsOneWidget);
      expect(find.text('收起引用和长文'), findsOneWidget);
    },
  );

  testWidgets('a refreshed cached body appears before the older request ends', (
    tester,
  ) async {
    viewport(tester, const Size(1200, 900));
    final pending = Completer<http.Response>();
    final entry = {
      ...incomingEntryJson,
      'summary': {...messageJson, 'unread': false},
    };
    var entries = <Json>[
      {...entry, 'detail': null},
    ];
    var bodyRequests = 0;
    final state = testState(
      withAccount: true,
      onConversationMessages: (_) async => jsonResponse(entries),
      onConversationBody: (_) {
        bodyRequests++;
        return pending.future;
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(bodyRequests, 1);

    try {
      entries = [
        {
          ...entry,
          'detail': {...incomingDetailJson, 'bodyText': '同步取回的正文'},
        },
      ];
      await tester.tap(find.byTooltip('刷新对话'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('同步取回的正文'), findsOneWidget);
    } finally {
      pending.complete(jsonResponse(null, 502));
      await tester.pumpAndSettle();
    }
    expect(find.text('同步取回的正文'), findsOneWidget);
    expect(find.text('重试加载'), findsNothing);
    expect(bodyRequests, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'timeline refresh reuses equal bodies and replaces updated ones',
    (tester) async {
      viewport(tester, const Size(1200, 900));
      var body = '原来的正文', filename = '原附件.txt';
      var link = 'https://example.test/old';
      var includeBody = false, bodyRequests = 0;
      final summary = {...messageJson, 'unread': false};
      Json detail() => {
        ...incomingDetailJson,
        'summary': summary,
        'bodyText': body,
        'bodyHtml': '<a href="$link">$body</a>',
        'attachments': [
          {
            'part': '1',
            'name': filename,
            'contentType': 'text/plain',
            'size': 8,
          },
        ],
      };
      final state = testState(
        withAccount: true,
        onConversationMessages: (_) async => jsonResponse([
          {
            ...incomingEntryJson,
            'summary': summary,
            'detail': includeBody ? detail() : null,
          },
        ]),
        onConversationBody: (_) async {
          bodyRequests++;
          return jsonResponse(detail());
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.tap(find.text('测试发件人'));
      await tester.pumpAndSettle();
      final first = tester.widget<ChatBubble>(find.byType(ChatBubble));
      ChatLinkText renderedBody() =>
          tester.widget<ChatLinkText>(find.byType(ChatLinkText));
      final originalBody = renderedBody();
      expect(bodyRequests, 1);
      expect(find.text(body), findsOneWidget);
      Future<void> refresh() async {
        await tester.tap(find.byTooltip('刷新对话'));
        await tester.pumpAndSettle();
      }

      includeBody = true;
      await refresh();
      final withBody = tester.widget<ChatBubble>(find.byType(ChatBubble));
      expect(withBody.future, same(first.future));
      final cachedTimeline = state.conversationPreview('chat')!.entries;
      await refresh();
      final unchanged = tester.widget<ChatBubble>(find.byType(ChatBubble));
      expect(state.conversationPreview('chat')!.entries, same(cachedTimeline));
      expect(unchanged.future, same(withBody.future));
      expect(unchanged.initialDetail, same(withBody.initialDetail));
      expect(unchanged.entry, same(withBody.entry));

      filename = '更新后的附件.txt';
      await refresh();
      expect(find.text('原附件.txt'), findsNothing);
      expect(find.text(filename), findsOneWidget);
      expect(renderedBody(), same(originalBody));

      link = 'https://example.test/new';
      await refresh();
      expect(renderedBody().links.single.uri, Uri.parse(link));
      expect(find.text(body), findsOneWidget);

      body = '更新后的正文';
      await refresh();
      expect(find.text('原来的正文'), findsNothing);
      expect(find.text(body), findsOneWidget);
      await tester.tap(find.text('原始邮件'));
      await tester.pumpAndSettle();
      expect(find.text(body, findRichText: true), findsOneWidget);
      expect(bodyRequests, 1);
    },
  );

  test(
    'opening a cached timeline keeps it recent before revalidation',
    () async {
      final state = testState(withAccount: true);
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      void remember(String id) => state.rememberConversation(id, [
        ChatEntry.fromJson({...incomingEntryJson, 'conversationId': id}),
      ], id);

      remember('first');
      remember('second');
      final opened = state.conversationPreview('first');
      expect(opened?.etag, 'first');
      // A different timeline arrives before the reopened one revalidates.
      remember('third');

      expect(
        state.conversationPreview('first')?.entries,
        same(opened?.entries),
      );
      expect(state.conversationPreview('second'), isNull);
      expect(state.conversationPreview('third')?.etag, 'third');
    },
  );

  test('returning after timeline eviction reuses a retained body', () async {
    var downloads = 0;
    final summary = {...messageJson, 'unread': false};
    final state = testState(
      withAccount: true,
      onConversationBody: (_) async {
        downloads++;
        return jsonResponse({...incomingDetailJson, 'summary': summary});
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final row = {...incomingEntryJson, 'summary': summary, 'detail': null};
    ChatEntry entry(String id) => ChatEntry.fromJson({
      ...row,
      'conversationId': id,
    });
    final original = entry('chat');
    state.rememberConversation('chat', [original], null);
    final downloaded = await state.conversationBody(original);
    state.rememberConversation('second', [entry('second')], null);
    state.rememberConversation('third', [entry('third')], null);
    expect(state.conversationPreview('chat'), isNull);

    final reopened = entry('chat');
    state.rememberConversation('chat', [reopened], null);
    expect(state.conversationBodyPreview(reopened), same(downloaded));
    expect(await state.conversationBody(reopened), same(downloaded));
    expect(downloads, 1);
  });

  test('reopening a cached body keeps it recent without promoting previews', () async {
    var downloads = 0;
    Json summary(String id) => {...messageJson, 'id': id, 'unread': false};
    final state = testState(
      withAccount: true,
      onConversationBody: (request) async {
        downloads++;
        return jsonResponse({
          ...incomingDetailJson,
          'summary': summary(request.url.pathSegments.last),
        });
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    ChatEntry row(String id) => ChatEntry.fromJson({
      ...incomingEntryJson,
      'id': id,
      'conversationId': id,
      'summary': summary(id),
      'detail': null,
    });
    final entries = ['first', 'second', 'third', 'fourth', 'fifth']
        .map(row)
        .toList();
    state.rememberConversation('second', [entries[1]], null);
    final first = await state.conversationBody(entries.first);
    for (final entry in entries.skip(1).take(3)) {
      await state.conversationBody(entry);
    }
    expect(await state.conversationBody(entries.first), same(first));
    final refreshed = row('second');
    state.rememberConversation('second', [refreshed], null);
    expect(state.conversationBodyPreview(refreshed), isNotNull);

    await state.conversationBody(entries.last);
    expect(state.conversationBodyPreview(entries.first), same(first));
    expect(state.conversationBodyPreview(refreshed), isNull);
    expect(await state.conversationBody(entries.first), same(first));
    expect(downloads, 5);
  });

  test('prefetched bodies free cache space and keep matching media', () async {
    var downloads = 0, attachments = 0;
    Json summary(String id) => {...messageJson, 'id': id, 'unread': false};
    Json detail(String id) => {
      ...incomingDetailJson,
      'summary': summary(id),
      'bodyHtml': '<p>正文</p>',
      'attachments': [
        {'part': '1', 'name': '附件.txt', 'contentType': 'text/plain', 'size': 3},
      ],
    };
    final state = testState(
      withAccount: true,
      attachmentBytes: [1, 2, 3],
      onAttachmentRequest: (_) => attachments++,
      onConversationBody: (request) async {
        downloads++;
        return jsonResponse(detail(request.url.pathSegments.last));
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    ChatEntry row(String id, {bool prefetched = false}) => ChatEntry.fromJson({
      ...incomingEntryJson,
      'id': id,
      'summary': summary(id),
      'detail': prefetched ? detail(id) : null,
    });
    final first = row('first'), fourth = row('fourth');
    state.rememberConversation('chat', [first, fourth], null);
    final oldest = await state.conversationBody(first);
    await state.conversationBody(row('second'));
    await state.conversationBody(row('third'));
    final previous = await state.conversationBody(fourth);
    final media = state.mediaSession(previous);
    final file = await media.file(previous.attachments.single);

    final refreshed = row('fourth', prefetched: true);
    state.rememberConversation('chat', [first, refreshed], null);
    final preview = await state.conversationBody(refreshed);
    expect(preview, same(refreshed.cachedDetail));

    await state.conversationBody(row('fifth'));
    expect(await state.conversationBody(first), same(oldest));
    expect(downloads, 5);
    expect(state.mediaSession(preview), same(media));
    expect(
      await state.mediaSession(preview).file(preview.attachments.single),
      same(file),
    );
    expect(attachments, 1);
  });

  test('omitted timeline bodies remain available after reopening', () async {
    var reads = 0, attachments = 0;
    final summary = {...messageJson, 'unread': false};
    final initial = ChatEntry.fromJson({
      ...incomingEntryJson,
      'summary': summary,
      'detail': {
        ...incomingDetailJson,
        'summary': summary,
        'attachments': [
          {'part': '1', 'name': '附件.txt', 'contentType': 'text/plain', 'size': 3},
        ],
      },
    });
    final state = testState(
      withAccount: true,
      attachmentBytes: [1, 2, 3],
      onAttachmentRequest: (_) => attachments++,
      onConversationBody: (_) async {
        reads++;
        return jsonResponse(incomingDetailJson);
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    state.rememberConversation('chat', [initial], null);
    final detail = initial.cachedDetail!;
    final bytes = await state.mediaSession(detail).file(detail.attachments.single);

    final refreshed = ChatEntry.fromJson({
      ...incomingEntryJson,
      'summary': {...summary, 'starred': true},
      'detail': null,
    });
    state.rememberConversation('chat', [refreshed], null);
    final reopened = state.conversationPreview('chat')!.entries.single;
    final preview = state.conversationBodyPreview(reopened);
    expect(preview?.bodyText, detail.bodyText);
    expect(preview?.summary.starred, isTrue);
    final body = await state.conversationBody(reopened);
    expect(
      await state.mediaSession(body).file(body.attachments.single),
      same(bytes),
    );
    expect((reads, attachments), (0, 1));

    final moved = ChatEntry.fromJson({
      ...incomingEntryJson,
      'summary': {...summary, 'id': 'new-location'},
      'detail': null,
    });
    state.rememberConversation('chat', [moved], null);
    expect(state.conversationBodyPreview(moved), isNull);
  });

  test('a body that finishes after a timeline refresh remains cached', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final mail = {...messageJson, 'unread': false};
    var reads = 0;
    final state = testState(
      withAccount: true,
      onConversationBody: (_) async {
        if (++reads == 1) started.complete();
        await release.future;
        return jsonResponse({...incomingDetailJson, 'summary': mail});
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final row = {...incomingEntryJson, 'summary': mail, 'detail': null};
    final original = ChatEntry.fromJson(row);
    final refreshed = ChatEntry.fromJson(row);
    state.rememberConversation('chat', [original], null);

    final loading = state.conversationBody(original);
    try {
      await started.future.timeout(const Duration(seconds: 2));
      state.rememberConversation('chat', [
        refreshed,
        ChatEntry.fromJson(outgoingEntryJson),
      ], null);
    } finally {
      release.complete();
    }
    final detail = await loading;
    expect(state.conversationBodyPreview(refreshed), same(detail));
    expect(await state.conversationBody(refreshed), same(detail));
    expect(reads, 1);
  });

  test('timeline read and star flags keep downloaded bodies at the same locator', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    var reads = 0;
    final state = testState(
      withAccount: true,
      onConversationBody: (_) async {
        if (++reads == 1) started.complete();
        await release.future;
        return jsonResponse({...incomingDetailJson, 'bodyHtml': '<p>正文</p>'});
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final row = {...incomingEntryJson, 'detail': null};
    final unread = ChatEntry.fromJson(row);
    final read = ChatEntry.fromJson({
      ...row,
      'summary': {...messageJson, 'unread': false},
    });
    state.rememberConversation('chat', [unread], null);

    final loading = state.conversationBody(unread);
    try {
      await started.future.timeout(const Duration(seconds: 2));
      state.rememberConversation('chat', [read], null);
    } finally {
      release.complete();
    }
    final downloaded = await loading;
    final preview = state.conversationBodyPreview(read);
    expect(preview?.summary.unread, isFalse);
    expect(preview?.bodyText, downloaded.bodyText);
    expect(state.mediaSession(preview!), same(state.mediaSession(downloaded)));
    expect(await state.conversationBody(read), same(preview));

    final starred = ChatEntry.fromJson({
      ...row,
      'summary': {...messageJson, 'unread': false, 'starred': true},
    });
    state.rememberConversation('chat', [starred], null);
    final starredPreview = state.conversationBodyPreview(starred);
    expect(starredPreview?.summary.starred, isTrue);
    expect(starredPreview?.summary.unread, isFalse);
    expect(await state.conversationBody(starred), same(starredPreview));
    expect(
      state.mediaSession(starredPreview!),
      same(state.mediaSession(downloaded)),
    );

    final unreadAgain = ChatEntry.fromJson(row);
    state.rememberConversation('chat', [unreadAgain], null);
    final updated = state.conversationBodyPreview(unreadAgain);
    expect(updated?.summary.unread, isTrue);
    expect(updated?.summary.starred, isFalse);
    expect(await state.conversationBody(unreadAgain), same(updated));
    expect(reads, 1);

    final moved = ChatEntry.fromJson({
      ...row,
      'summary': {...messageJson, 'id': 'moved-message'},
    });
    state.rememberConversation('chat', [moved], null);
    expect(state.conversationBodyPreview(moved), isNull);
  });

  testWidgets(
    'reopening a conversation shows its timeline before revalidation',
    (tester) async {
      viewport(tester, const Size(390, 844));
      const etag = 'W/"mailisle-conversations-fixture"';
      final validators = <String?>[];
      final revalidation = Completer<http.Response>();
      var includeAnotherMail = false;
      var bodyRequests = 0;
      var mail = {...messageJson, 'unread': false};
      var text = '按需加载的正文';
      final state = testState(
        withAccount: true,
        onConversationMessages: (request) async {
          validators.add(request.headers['if-none-match']);
          if (validators.length == 2) return revalidation.future;
          final response = jsonResponse([
            if (includeAnotherMail) outgoingEntryJson,
            {...incomingEntryJson, 'summary': mail, 'detail': null},
          ]);
          return http.Response.bytes(
            response.bodyBytes,
            200,
            headers: {...response.headers, 'etag': etag},
          );
        },
        onConversationBody: (_) async {
          bodyRequests++;
          return jsonResponse({
            ...incomingDetailJson,
            'summary': mail,
            'bodyText': text,
          });
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      final contact = find.text('测试发件人');
      final body = find.text(text);
      await tester.tap(contact);
      await tester.pumpAndSettle();
      expect(body, findsOneWidget);

      await tester.tap(find.byTooltip('返回对话'));
      await tester.pumpAndSettle();
      await tester.tap(contact);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(validators, [null, etag]);
      expect(body, findsOneWidget);
      expect(bodyRequests, 1);

      revalidation.complete(http.Response('', 304));
      await tester.pumpAndSettle();
      expect(body, findsOneWidget);
      expect(bodyRequests, 1);

      includeAnotherMail = true;
      await tester.tap(find.byTooltip('刷新对话'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('返回对话'));
      await tester.pumpAndSettle();
      await tester.tap(contact);
      await tester.pumpAndSettle();
      expect(body, findsOneWidget);
      expect(bodyRequests, 1);

      includeAnotherMail = false;
      mail = {...mail, 'id': 'new-locator'};
      text = '新位置的邮件正文';
      await tester.tap(find.byTooltip('刷新对话'));
      await tester.pumpAndSettle();
      expect(find.text(text), findsOneWidget);
      expect(body, findsNothing);
      expect(bodyRequests, 2);

      await state.logout(remote: false);
      await tester.pumpAndSettle();
      expect(state.conversationPreview('chat'), isNull);
      expect(body, findsNothing);
    },
  );

  testWidgets('the original reader starts with the already loaded chat body', (
    tester,
  ) async {
    viewport(tester, const Size(1200, 900));
    var bodyRequests = 0;
    final state = testState(
      withAccount: true,
      entryFixtures: [
        {
          ...incomingEntryJson,
          'detail': null,
          'summary': {...messageJson, 'unread': false},
        },
      ],
      onConversationBody: (_) async {
        bodyRequests++;
        return jsonResponse({
          ...incomingDetailJson,
          'bodyText': '已加载的邮件正文',
          'bodyHtml': null,
        });
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试发件人'));
    await tester.pumpAndSettle();
    expect(find.text('已加载的邮件正文'), findsOneWidget);

    await tester.tap(find.text('原始邮件'));
    await tester.pumpAndSettle();
    final reader = tester.widget<MessageReader>(find.byType(MessageReader));
    expect(reader.initialDetail?.bodyText, '已加载的邮件正文');
    expect(bodyRequests, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a delayed refresh respects a scroll toward older messages', (
    tester,
  ) async {
    viewport(tester, const Size(1200, 700));
    final entries = [
      for (var index = 0; index < 16; index++)
        {
          ...incomingEntryJson,
          'id': 'entry-$index',
          'summary': {
            ...messageJson,
            'receivedAt': (messageJson['receivedAt'] as int) + index,
            'unread': false,
          },
        },
    ];
    final pending = Completer<http.Response>();
    var delayNext = false;
    final state = testState(
      withAccount: true,
      onConversationMessages: (_) async {
        if (!delayNext) return jsonResponse(entries);
        delayNext = false;
        return pending.future;
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试发件人'));
    await tester.pumpAndSettle();
    final timeline = find.descendant(
      of: find.byType(ChatPane),
      matching: find.byType(ListView),
    );
    final scroll = tester.widget<ListView>(timeline).controller!;
    expect(scroll.offset, 0);

    delayNext = true;
    await tester.tap(find.byTooltip('刷新对话'));
    await tester.pump();
    expect(delayNext, isFalse);
    scroll.jumpTo(240);
    await tester.pump();
    expect(scroll.offset, 240);

    pending.complete(jsonResponse(entries));
    await tester.pumpAndSettle();
    expect(scroll.offset, 240);
  });

  testWidgets(
    'unread filter, account switch and clear search remain simple on mobile',
    (tester) async {
      viewport(tester, const Size(390, 844));
      final state = testState(
        withAccount: true,
        conversationFixtures: [
          conversationJson,
          {
            ...conversationJson,
            'id': 'read-chat',
            'title': '已读联系人',
            'unreadCount': 0,
          },
        ],
      );
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      final conversations = CountingConversations(state.conversations);
      state.conversations = conversations;
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      expect(find.text('已读联系人'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '未读'));
      await tester.pumpAndSettle();
      expect(find.text('已读联系人'), findsNothing);
      expect(find.text('测试发件人'), findsOneWidget);
      await tester.tap(find.byType(DropdownButton<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('alice@example.test').last);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '  SENDER@EXAMPLE.TEST  ');
      await tester.pumpAndSettle();
      expect(find.text('测试发件人'), findsOneWidget);
      final reads = conversations.reads;
      state.clearError();
      await tester.pumpAndSettle();
      expect(conversations.reads, reads);

      state.conversations = [
        ChatConversation.fromJson({
          ...conversationJson,
          'title': '更新后的发件人',
          'lastSubject': 'A New Subject',
        }),
      ];
      state.clearError();
      await tester.pumpAndSettle();
      expect(find.text('更新后的发件人'), findsOneWidget);
      expect(find.text('测试发件人'), findsNothing);
      await tester.enterText(find.byType(TextField), 'new subject');
      await tester.pumpAndSettle();
      expect(find.text('更新后的发件人'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '找不到');
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的对话'), findsOneWidget);
      await tester.tap(find.byTooltip('清空搜索'));
      await tester.pumpAndSettle();
      expect(find.text('更新后的发件人'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'pending submission is calm and shortcuts never resend an ambiguous result',
    (tester) async {
      viewport(tester, const Size(1000, 760));
      final response = Completer<void>();
      final sent = <Json>[];
      final state = testState(
        withAccount: true,
        sendStatus: 'UNKNOWN',
        onSend: sent.add,
        beforeSend: () => response.future,
      );
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      await tester.tap(find.text('测试发件人'));
      await tester.pumpAndSettle();
      final input = find.widgetWithText(TextField, '输入消息，将以邮件发送…');
      await tester.enterText(input, 'one submission only');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '发送'));
      await tester.pump();
      expect(find.text('正在发送…'), findsOneWidget);
      expect(find.textContaining('结果待确认'), findsNothing);
      response.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('结果待确认'), findsOneWidget);
      expect(tester.widget<TextField>(input).enabled, isFalse);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(sent, hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('an open conversation skips rebuilds on unrelated updates', (
    tester,
  ) async {
    viewport(tester, const Size(1200, 900));
    final state = testState(
      withAccount: true,
      entryFixtures: [
        {
          ...incomingEntryJson,
          'summary': {...messageJson, 'unread': false},
        },
      ],
      conversationFixtures: [
        for (var i = 0; i < 20; i++)
          {
            ...conversationJson,
            'id': 'other-$i',
            'title': '其他联系人 $i',
            'unreadCount': 0,
          },
        {...conversationJson, 'unreadCount': 0},
      ],
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final conversations = CountingConversations(state.conversations);
    state.conversations = conversations;
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.enterText(find.byType(TextField), '测试发');
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试发件人'));
    await tester.pumpAndSettle();
    expect(find.byType(ChatPane), findsOneWidget);
    expect(state.conversations, same(conversations));

    final before = conversations.reads;
    final shell = tester.widget<ChatPane>(find.byType(ChatPane));
    final bubble = tester.widget<ChatBubble>(find.byType(ChatBubble));
    state.setFilter('只用于邮件视图');
    await tester.pumpAndSettle();
    expect(conversations.reads - before, 0);
    expect(tester.widget<ChatPane>(find.byType(ChatPane)), same(shell));
    expect(tester.widget<ChatBubble>(find.byType(ChatBubble)), same(bubble));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('background syncs are silent and a tap shows the running one', (
    tester,
  ) async {
    viewport(tester, const Size(1200, 900));
    var release = Completer<Json>();
    const report = {'failures': [], 'warnings': []};
    var holdSync = false;
    final state = testState(
      withAccount: true,
      onSyncReport: () async => holdSync ? release.future : report,
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();
    final syncButton = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == '同步邮件',
    );

    holdSync = true;
    var background = state.refresh();
    await tester.pump();
    expect(state.syncingChats, isTrue);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(tester.widget<IconButton>(syncButton).onPressed, isNotNull);

    await tester.tap(syncButton);
    await tester.pump();
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(tester.widget<IconButton>(syncButton).onPressed, isNull);

    release.complete(report);
    await background;
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);

    // The tap applied only to that sync; the next background one is silent.
    release = Completer<Json>();
    background = state.refresh();
    await tester.pump();
    expect(state.syncingChats, isTrue);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    release.complete(report);
    await background;
    await tester.pumpAndSettle();
  });

  testWidgets('sync progress updates the controls without rebuilding mail', (
    tester,
  ) async {
    viewport(tester, const Size(1200, 900));
    final release = Completer<Json>();
    const report = {'failures': [], 'warnings': []};
    const tag = 'W/"mailisle-conversations-fixture"';
    var syncing = false, timelineRequests = 0;
    final state = testState(
      withAccount: true,
      onSyncReport: () async => syncing ? release.future : report,
      onConversationMessages: (request) async {
        timelineRequests++;
        if (request.headers['if-none-match'] == tag) {
          return http.Response('', 304);
        }
        final response = jsonResponse([outgoingEntryJson]);
        return http.Response.bytes(response.bodyBytes, 200, headers: {
          ...response.headers,
          'etag': tag,
        });
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人').first);
    await tester.pumpAndSettle();
    final row = find.byType(ChatBubble);
    final bubble = tester.widget<ChatBubble>(row);
    final contact = find.text('测试发件人').first;
    final title = tester.widget<Text>(contact);
    final refresh = find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == '刷新对话',
    );

    syncing = true;
    final pending = state.loadConversations(sync: true, watched: true);
    try {
      await tester.pump();
      expect(tester.widget<IconButton>(refresh).onPressed, isNull);
      expect(tester.widget<ChatBubble>(row), same(bubble));
      expect(tester.widget<Text>(contact), same(title));
    } finally {
      release.complete(report);
      await pending;
      await tester.pumpAndSettle();
    }
    expect(tester.widget<IconButton>(refresh).onPressed, isNotNull);
    expect(tester.widget<ChatBubble>(row), same(bubble));
    expect(tester.widget<Text>(contact), same(title));
    expect(timelineRequests, 2);
  });

  testWidgets('conversation search reuses recent matches by filter', (
    tester,
  ) async {
    viewport(tester, const Size(390, 844));
    final rows = [
      for (var i = 0; i < 80; i++)
        {...conversationJson, 'id': 'other-$i', 'title': '其他联系人 $i'},
      {...conversationJson, 'id': 'archive', 'title': '发票归档'},
      {
        ...conversationJson,
        'id': 'expenses',
        'title': '发票报销',
        'unreadCount': 0,
        'accountId': 'second',
      },
    ];
    final state = testState(
      withAccount: true,
      accountFixtures: [
        accountJson,
        {...accountJson, 'id': 'second', 'email': 'second@example.test'},
      ],
      onConversationList: () async => jsonResponse(rows),
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    final conversations = CountingConversations(state.conversations);
    state.conversations = conversations;
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));

    final search = find.byType(TextField);
    await tester.enterText(search, '发票');
    await tester.pumpAndSettle();
    expect(find.text('发票归档'), findsOneWidget);
    expect(find.text('发票报销'), findsOneWidget);
    final scanned = conversations.reads;

    await tester.enterText(search, '发票归');
    await tester.pumpAndSettle();
    expect(find.text('发票归档'), findsOneWidget);
    expect(find.text('发票报销'), findsNothing);
    expect(conversations.reads, scanned);

    await tester.enterText(search, '发票');
    await tester.pumpAndSettle();
    expect(find.text('发票报销'), findsOneWidget);
    expect(conversations.reads, scanned);

    await tester.tap(find.widgetWithText(TextButton, '未读'));
    await tester.pumpAndSettle();
    expect(find.text('发票归档'), findsOneWidget);
    expect(find.text('发票报销'), findsNothing);
    expect(conversations.reads, scanned);
    await tester.tap(find.widgetWithText(TextButton, '全部'));
    await tester.pumpAndSettle();
    expect(find.text('发票报销'), findsOneWidget);
    expect(conversations.reads, scanned);

    final mailbox = find.byType(DropdownButton<String>);
    await tester.tap(mailbox);
    await tester.pumpAndSettle();
    await tester.tap(find.text('second@example.test').last);
    await tester.pumpAndSettle();
    expect(find.text('发票归档'), findsNothing);
    expect(find.text('发票报销'), findsOneWidget);
    expect(conversations.reads, scanned);
    await tester.tap(mailbox);
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部邮箱').last);
    await tester.pumpAndSettle();
    expect(find.text('发票归档'), findsOneWidget);
    expect(conversations.reads, scanned);

    rows.add({...conversationJson, 'id': 'new', 'title': '发票核对'});
    await state.loadConversations();
    await tester.pumpAndSettle();
    expect(find.text('发票核对'), findsOneWidget);
  });

  testWidgets(
    'one tap marks the selected mailbox and refreshes the unread list',
    (tester) async {
      viewport(tester, const Size(390, 844));
      final requests = <Json>[];
      var rows = [
        {...conversationJson, 'title': '第一个联系人', 'unreadCount': 1},
        {
          ...conversationJson,
          'id': 'second-contact',
          'accountId': 'second',
          'title': '第二个联系人',
          'unreadCount': 1,
        },
      ];
      final state = testState(
        withAccount: true,
        accountFixtures: [
          accountJson,
          {...accountJson, 'id': 'second', 'email': 'second@example.test'},
        ],
        onConversationList: () async => jsonResponse(rows),
        onMarkAllRead: (input) async {
          requests.add(input);
          rows = [
            rows.first,
            {...rows.last, 'unreadCount': 0},
          ];
          return jsonResponse({'marked': 1, 'remaining': 0, 'failures': []});
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));

      final mailbox = find.byType(DropdownButton<String>);
      await tester.tap(mailbox);
      await tester.pumpAndSettle();
      await tester.tap(find.text('second@example.test').last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '未读'));
      await tester.pumpAndSettle();
      expect(find.text('第二个联系人'), findsOneWidget);

      await tester.tap(find.widgetWithText(TextButton, '全部标为已读'));
      await tester.pumpAndSettle();
      expect(requests, [
        {'accountId': 'second'},
      ]);
      expect(find.text('第二个联系人'), findsNothing);
      expect(find.text('已将 1 封邮件标为已读'), findsOneWidget);
      expect(state.conversations.first.unreadCount, 1);
    },
  );

  testWidgets('a new conversation cannot change the row being tapped', (
    tester,
  ) async {
    viewport(tester, const Size(390, 844));
    var conversations = [conversationJson];
    final opened = <String>[];
    final state = testState(
      withAccount: true,
      onConversationList: () async => jsonResponse(conversations),
      onConversationMessages: (request) async {
        opened.add(request.url.pathSegments.last);
        return jsonResponse([]);
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();

    final touch = await tester.startGesture(
      tester.getCenter(find.text('测试发件人')),
    );
    conversations = [
      {...conversationJson, 'id': 'new-chat', 'title': '刚收到的对话'},
      conversationJson,
    ];
    await state.loadConversations();
    await tester.pump();
    expect(find.text('刚收到的对话'), findsOneWidget);
    await touch.up();
    await tester.pumpAndSettle();
    expect(opened, [conversationJson['id']]);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
