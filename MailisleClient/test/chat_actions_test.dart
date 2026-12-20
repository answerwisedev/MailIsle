import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/main.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/chat_bubble.dart';

import 'support/fakes.dart';

void main() {
  Future<void> show(
    WidgetTester tester,
    AppState state, {
    Size size = const Size(1200, 900),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试发件人'));
    await tester.pumpAndSettle();
  }

  Future<void> menu(WidgetTester tester) async {
    await tester.tap(find.byTooltip('邮件操作'));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'an open chat refreshes another device favorite without a new message or lost draft',
    (tester) async {
      final entry = Map<String, dynamic>.from(incomingEntryJson);
      final state = testState(withAccount: true, entryFixtures: [entry]);
      await show(tester, state);
      final input = find.widgetWithText(TextField, '输入消息，将以邮件发送…');
      await tester.enterText(input, 'Keep this device draft');
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byTooltip('已收藏'), findsNothing);
      entry['summary'] = {...messageJson, 'starred': true};
      await state.refresh();
      await tester.pumpAndSettle();
      expect(find.byTooltip('已收藏'), findsOneWidget);
      expect(
        tester.widget<TextField>(input).controller!.text,
        'Keep this device draft',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('archive and restore a conversation without moving its mail', (
    tester,
  ) async {
    var archived = false;
    final changes = <bool>[];
    final state = testState(
      withAccount: true,
      onConversationList: () async => jsonResponse([
        {...conversationJson, 'archived': archived},
      ]),
      onMailAction: (request) async {
        if (request.url.path.endsWith('/archive')) {
          expect(request.url.path, endsWith('/conversations/chat/archive'));
          expect(request.method, 'PATCH');
          archived = jsonDecode(request.body)['archived'] as bool;
          changes.add(archived);
        }
        return jsonResponse(true);
      },
    );
    await show(tester, state);
    await tester.tap(find.byTooltip('对话管理'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('归档会话（保留原邮件）'));
    await tester.pumpAndSettle();
    expect(changes, [true]);
    expect(state.conversations.single.archived, isTrue);
    expect(
      ChatConversation.fromJson(state.conversations.single.toJson()).archived,
      isTrue,
    );
    final chip = find.widgetWithText(ChoiceChip, '已归档');
    await tester.ensureVisible(chip);
    await tester.tap(chip);
    await tester.pumpAndSettle();
    expect(find.text('跨平台邮件测试'), findsWidgets);
    await tester.tap(find.byTooltip('对话管理'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复会话'));
    await tester.pumpAndSettle();
    expect(changes, [true, false]);
    expect(state.conversations.single.archived, isFalse);
  });

  testWidgets('archive keeps a chat message and updates its folder role', (
    tester,
  ) async {
    final entry = Map<String, dynamic>.from(incomingEntryJson);
    final state = testState(
      withAccount: true,
      entryFixtures: [entry],
      onMailAction: (request) async {
        if (!request.url.path.endsWith('/archive')) return jsonResponse(true);
        expect(request.url.queryParameters['includeSummary'], 'true');
        entry['summary'] = {
          ...messageJson,
          'id': 'new-location',
          'folder': 'Archive',
          'folderRoles': {'Archive': 'archive'},
        };
        return jsonResponse(entry['summary']);
      },
    );
    await show(tester, state);
    await menu(tester);
    await tester.tap(find.text('归档邮件'));
    await tester.pumpAndSettle();
    await menu(tester);
    expect(find.text('已归档'), findsWidgets);
    expect(find.text('归档邮件'), findsNothing);
  });

  test('star and trash metadata survive JSON and read status changes', () {
    final summary = MailSummary.fromJson({
      ...messageJson,
      'starred': true,
      'inTrash': true,
    });
    final restored = MailSummary.fromJson(summary.withUnread(false).toJson());
    expect(restored.starred, isTrue);
    expect(restored.inTrash, isTrue);
    expect(restored.unread, isFalse);
    expect(MailSummary.fromJson(messageJson).starred, isFalse);
  });

  testWidgets(
    'a sender removed on another device can be reselected without crashing or sending',
    (tester) async {
      final profile = Map<String, dynamic>.from(accountJson);
      final state = testState(withAccount: true, accountFixtures: [profile]);
      await show(tester, state);
      await tester.enterText(
        find.widgetWithText(TextField, '输入消息，将以邮件发送…'),
        'Keep this draft',
      );
      profile['identities'] = [
        {'email': 'replacement@example.test', 'name': 'Replacement'},
      ];
      await state.refresh(sync: false);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('展开邮件选项'));
      await tester.pumpAndSettle();
      expect(find.text('选择发件人'), findsOneWidget);
      expect(find.text('Keep this draft'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'favorite toggles only after authenticated success and duplicate clicks stay locked',
    (tester) async {
      final waiting = Completer<http.Response>();
      final calls = <http.Request>[];
      final validators = <String?>[];
      const etag = 'W/"mailisle-conversations-favorite"';
      Completer<http.Response>? timelineReload;
      var downloads = 0;
      final summary = {...messageJson, 'unread': false};
      final entry = {...incomingEntryJson, 'summary': summary, 'detail': null};
      http.Response timeline() {
        final response = jsonResponse([entry]);
        return http.Response.bytes(
          response.bodyBytes,
          200,
          headers: {...response.headers, 'etag': etag},
        );
      }

      final state = testState(
        withAccount: true,
        onConversationMessages: (request) async {
          validators.add(request.headers['if-none-match']);
          return timelineReload?.future ?? timeline();
        },
        onConversationBody: (_) async {
          downloads++;
          return jsonResponse({
            ...incomingDetailJson,
            'summary': entry['summary'],
          });
        },
        onMailAction: (request) async {
          calls.add(request);
          expect(request.headers['Authorization'], 'Bearer test-session');
          expect(
            request.url.path,
            '/api/v1/conversations/chat/messages/incoming/starred',
          );
          if (calls.length == 1) return waiting.future;
          entry['summary'] = {...summary, 'starred': false};
          return jsonResponse(entry['summary']);
        },
      );
      addTearDown(state.dispose);
      await show(tester, state, size: const Size(390, 844));
      expect(downloads, 1);
      await menu(tester);
      await tester.tap(find.text('收藏邮件'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(calls, hasLength(1));
      expect(jsonDecode(calls.single.body), {'starred': true});
      final popup = tester.widget<PopupMenuButton<ChatMailAction>>(
        find.byType(PopupMenuButton<ChatMailAction>),
      );
      expect(popup.enabled, isFalse);
      expect(find.byTooltip('已收藏'), findsNothing);
      entry['summary'] = {...summary, 'starred': true};
      waiting.complete(jsonResponse(entry['summary']));
      await tester.pumpAndSettle();
      expect(find.byTooltip('已收藏'), findsOneWidget);

      Future<void> reopen({required bool starred}) async {
        await tester.tap(find.byTooltip('返回对话'));
        await tester.pumpAndSettle();
        final reload = timelineReload = Completer<http.Response>();
        final requestCount = validators.length;
        try {
          await tester.tap(find.text('测试发件人'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(validators.skip(requestCount), [null]);
          expect(find.text('收到的聊天消息'), findsOneWidget);
          expect(
            find.byTooltip('已收藏'),
            starred ? findsOneWidget : findsNothing,
          );
          expect(downloads, 1);
        } finally {
          timelineReload = null;
          reload.complete(timeline());
          await tester.pumpAndSettle();
        }
        expect(find.text('收到的聊天消息'), findsOneWidget);
        expect(downloads, 1);
      }

      await reopen(starred: true);
      expect(find.byTooltip('已收藏'), findsOneWidget);
      await menu(tester);
      await tester.tap(find.text('取消收藏'));
      await tester.pumpAndSettle();
      expect(calls, hasLength(2));
      expect(jsonDecode(calls.last.body), {'starred': false});
      await reopen(starred: false);
      expect(find.byTooltip('已收藏'), findsNothing);
      expect(find.byType(ChatBubble), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('a favorite confirmed after reopening updates the visible chat', (
    tester,
  ) async {
    final star = Completer<http.Response>();
    final staleRead = Completer<http.Response>();
    final freshRead = Completer<http.Response>();
    final summary = {...messageJson, 'unread': false};
    final starred = {...summary, 'starred': true};
    final entry = {...incomingEntryJson, 'summary': summary, 'detail': null};
    var timelineReads = 0, bodyReads = 0, starRequests = 0;
    final state = testState(
      withAccount: true,
      onConversationMessages: (_) async {
        if (++timelineReads == 2) return staleRead.future;
        if (timelineReads == 3) return freshRead.future;
        return jsonResponse([entry]);
      },
      onConversationBody: (_) async {
        bodyReads++;
        return jsonResponse({...incomingDetailJson, 'summary': summary});
      },
      onMailAction: (_) async {
        starRequests++;
        return star.future;
      },
    );
    addTearDown(state.dispose);
    await show(tester, state, size: const Size(390, 844));
    try {
      await menu(tester);
      await tester.tap(find.text('收藏邮件'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(starRequests, 1);
      await tester.tap(find.byTooltip('返回对话'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('测试发件人'));
      await tester.pumpAndSettle();
      expect(timelineReads, 2);
      expect(find.byTooltip('已收藏'), findsNothing);
      expect(find.text('收到的聊天消息'), findsOneWidget);

      final bubble = tester.widget<ChatBubble>(find.byType(ChatBubble));
      final duplicate = bubble.onAction!(ChatMailAction.star);
      await tester.pump();
      expect(starRequests, 1);
      final actionMenu = find.byType(PopupMenuButton<ChatMailAction>);
      expect(
        tester.widget<PopupMenuButton<ChatMailAction>>(actionMenu).enabled,
        isFalse,
      );
      expect(find.byIcon(Icons.hourglass_empty_rounded), findsOneWidget);

      final stale = jsonResponse([entry]);
      entry['summary'] = starred;
      star.complete(jsonResponse(starred));
      await tester.pumpAndSettle();
      await duplicate;
      expect(timelineReads, 3);
      expect(
        tester.widget<PopupMenuButton<ChatMailAction>>(actionMenu).enabled,
        isTrue,
      );
      expect(find.byTooltip('已收藏'), findsOneWidget);
      expect(find.text('收到的聊天消息'), findsOneWidget);
      staleRead.complete(stale);
      await tester.pump();
      expect(find.byTooltip('已收藏'), findsOneWidget);
      freshRead.complete(jsonResponse([entry]));
      await tester.pumpAndSettle();
      expect(find.byTooltip('已收藏'), findsOneWidget);
      expect(timelineReads, 3);
      expect(bodyReads, 1);
    } finally {
      if (!star.isCompleted) star.complete(jsonResponse(summary));
      if (!staleRead.isCompleted) staleRead.complete(jsonResponse([entry]));
      if (!freshRead.isCompleted) freshRead.complete(jsonResponse([entry]));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });

  testWidgets('a mail action cancels the history batch it invalidates', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final releaseHistory = Completer<void>();
    final releaseAction = Completer<void>();
    final historyAccounts = <String>[];
    var historyAborted = false;
    var starRequests = 0;
    final state = AppState(MemoryStorage())
      ..homeMode = 'chat'
      ..starting = false
      ..authenticated = true
      ..accounts = [
        MailAccount.fromJson(accountJson),
        MailAccount.fromJson({
          ...accountJson,
          'id': 'second',
          'email': 'second@example.test',
        }),
      ]
      ..conversations = [ChatConversation.fromJson(conversationJson)]
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final path = request.url.pathSegments.last;
          final http.Response response;
          switch (path) {
            case 'history':
              final page = request as http.AbortableRequest;
              historyAccounts.add(jsonDecode(page.body)['accountId'] as String);
              if (historyAccounts.length == 1) {
                await Future.any<void>([
                  page.abortTrigger!.then((_) => historyAborted = true),
                  releaseHistory.future,
                ]);
                if (historyAborted) throw http.RequestAbortedException(page.url);
              }
              response = jsonResponse({'messages': [], 'more': false});
            case 'starred':
              starRequests++;
              await releaseAction.future;
              response = jsonResponse({...outgoingSummaryJson, 'starred': true});
            case 'chat':
              response = jsonResponse([outgoingEntryJson]);
            case 'conversations':
              response = jsonResponse([conversationJson]);
            default:
              response = jsonResponse([]);
          }
          return http.StreamedResponse(
            Stream.value(response.bodyBytes),
            response.statusCode,
            headers: response.headers,
          );
        }),
      );
    addTearDown(state.dispose);
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('加载更早邮件'));
    await tester.pump();

    Future<void>? action;
    try {
      expect(historyAccounts, ['account']);
      final bubble = tester.widget<ChatBubble>(find.byType(ChatBubble));
      action = bubble.onAction!(ChatMailAction.star);
      await tester.pump();
      expect(starRequests, 1);
      expect(historyAborted, isTrue);
      expect(historyAccounts, ['account']);
      expect(find.text('加载更早邮件'), findsOneWidget);
    } finally {
      releaseHistory.complete();
      releaseAction.complete();
      await tester.pumpAndSettle();
      await action;
    }
    expect(find.byTooltip('已收藏'), findsOneWidget);
    await tester.tap(find.text('加载更早邮件'));
    await tester.pumpAndSettle();
    expect(historyAccounts, ['account', 'account', 'second']);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'trash confirms mailbox, cancel does nothing, success removes only chosen bubble',
    (tester) async {
      var requests = 0;
      final entries = <Json>[incomingEntryJson];
      final contacts = <Json>[conversationJson];
      final state = testState(
        withAccount: true,
        entryFixtures: entries,
        conversationFixtures: contacts,
        onMailAction: (request) async {
          requests++;
          expect(request.method, 'POST');
          expect(request.url.path.endsWith('/incoming/trash'), isTrue);
          entries.clear();
          contacts.clear();
          return jsonResponse(true);
        },
      );
      await show(tester, state);
      await menu(tester);
      await tester.tap(find.text('移入垃圾箱'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.textContaining('alice@example.test'), findsWidgets);
      expect(find.textContaining('可在原邮箱中恢复'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(requests, 0);
      expect(find.byType(ChatBubble), findsOneWidget);
      await menu(tester);
      await tester.tap(find.text('移入垃圾箱'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '移入垃圾箱'));
      await tester.pumpAndSettle();
      expect(requests, 1);
      expect(find.byType(ChatBubble), findsNothing);
      expect(find.text('已移入垃圾箱'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'remote action errors keep the message and favorite unchanged without automatic retry',
    (tester) async {
      var requests = 0;
      final state = testState(
        withAccount: true,
        entryFixtures: [incomingEntryJson],
        onMailAction: (request) async {
          requests++;
          if (request.url.path.endsWith('/trash')) {
            throw const ApiFailure('offline');
          }
          return jsonResponse(null, 502);
        },
      );
      await show(tester, state);
      await menu(tester);
      await tester.tap(find.text('收藏邮件'));
      await tester.pumpAndSettle();
      expect(requests, 1);
      expect(find.byTooltip('已收藏'), findsNothing);
      expect(find.byType(ChatBubble), findsOneWidget);
      await menu(tester);
      await tester.tap(find.text('移入垃圾箱'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '移入垃圾箱'));
      await tester.pumpAndSettle();
      expect(requests, 2);
      expect(find.byType(ChatBubble), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'expired action session returns to login without keeping private chat visible',
    (tester) async {
      final state = testState(
        withAccount: true,
        entryFixtures: [incomingEntryJson],
        onMailAction: (_) async => jsonResponse(null, 401),
      );
      await show(tester, state);
      await menu(tester);
      await tester.tap(find.text('收藏邮件'));
      await tester.pumpAndSettle();
      expect(state.authenticated, isFalse);
      expect(find.byType(ChatBubble), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unarchived outgoing message explains why server operations are unavailable',
    (tester) async {
      var requests = 0;
      final state = testState(
        withAccount: true,
        entryFixtures: [
          {
            ...outgoingEntryJson,
            'summary': {...outgoingSummaryJson, 'id': 'local:pending'},
          },
        ],
        onMailAction: (request) async {
          requests++;
          return jsonResponse(true);
        },
      );
      await show(tester, state);
      await menu(tester);
      expect(find.text('等待邮箱归档后可操作'), findsOneWidget);
      expect(find.text('收藏邮件'), findsNothing);
      expect(find.text('移入垃圾箱'), findsNothing);
      expect(requests, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'short bubbles keep selection and action menu without overflowing at large font sizes',
    (tester) async {
      final summary = {...messageJson, 'starred': true};
      final entry = ChatEntry.fromJson({
        ...incomingEntryJson,
        'summary': summary,
      });
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2)),
            child: Scaffold(
              body: SizedBox(
                width: 320,
                child: ChatBubble(
                  entry: entry,
                  future: Future.value(
                    MailDetail.fromJson({
                      ...incomingDetailJson,
                      'bodyText': '你好',
                    }),
                  ),
                  onOriginal: () {},
                  onRetry: () {},
                  onAction: (_) async {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SelectableText), findsOneWidget);
      expect(find.byTooltip('已收藏'), findsOneWidget);
      await menu(tester);
      expect(find.text('取消收藏'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
