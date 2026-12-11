import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/main.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/chat_link_text.dart';
import 'package:mailisle/ui/mail_shell.dart';
import 'package:mailisle/ui/message_reader.dart';
import 'package:mailisle/ui/productivity_dialog.dart';
import 'package:mailisle/ui/theme.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

void main() {
  testWidgets('Dark theme helpers return distinct dark palette surfaces', (
    tester,
  ) async {
    late Color lightSurface, darkSurface, lightBubble, darkBubble;
    await tester.pumpWidget(
      MaterialApp(
        theme: mailTheme(),
        home: Builder(
          builder: (context) {
            lightSurface = surfaceBg(context);
            lightBubble = ownBubbleBg(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: darkMailTheme(),
        home: Builder(
          builder: (context) {
            darkSurface = surfaceBg(context);
            darkBubble = ownBubbleBg(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(lightSurface, Colors.white);
    expect(darkSurface, const Color(0xFF16221E));
    expect(lightBubble, isNot(darkBubble));
    expect(parseHexColor('#2563eb'), const Color(0xFF2563EB));
    expect(trCode('zh', '标签', 'Labels'), '标签');
    expect(trCode('en', '标签', 'Labels'), 'Labels');

    await tester.pumpWidget(
      MaterialApp(
        theme: darkMailTheme(),
        home: const Scaffold(
          body: ChatLinkText(text: '深色模式对话正文', links: []),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final selectable = tester.widget<SelectableText>(
      find.byType(SelectableText),
    );
    expect(selectable.style?.color, const Color(0xFFE4EFE9));
  });

  test(
    'AppState handles RSVP, raw .eml, labels, rules, templates, and clears on logout',
    () async {
      final rsvpBodies = <Json>[];
      final state = AppState(MemoryStorage())
        ..authenticated = true
        ..api = ApiClient(
          'https://mail.example.test',
          client: MockClient((request) async {
            final path = request.url.path;
            if (request.method == 'POST' && path.endsWith('/rsvp')) {
              rsvpBodies.add(jsonDecode(request.body) as Json);
              return jsonResponse({'status': 'SENT'});
            }
            if (request.method == 'GET' && path.endsWith('/raw')) {
              return http.Response(
                'From: a@example.com\r\nSubject: Raw\r\n\r\nHello',
                200,
                headers: {'content-type': 'message/rfc822'},
              );
            }
            if (request.method == 'GET' && path.endsWith('/labels')) {
              return jsonResponse([
                {'id': 'lbl-1', 'name': 'VIP', 'color': '#2563eb'},
              ]);
            }
            if (request.method == 'GET' &&
                path.endsWith('/labels/assignments')) {
              return jsonResponse({
                'm-1': ['lbl-1'],
              });
            }
            if (request.method == 'POST' && path.endsWith('/labels')) {
              final body = jsonDecode(request.body) as Json;
              return jsonResponse({
                'id': 'lbl-2',
                'name': body['name'],
                'color': body['color'],
              });
            }
            if (request.method == 'PUT' && path.endsWith('/labels')) {
              return jsonResponse(['lbl-1', 'lbl-2']);
            }
            if (request.method == 'GET' && path.endsWith('/labels/lbl-1/messages')) {
              return jsonResponse([messageJson]);
            }
            if (request.method == 'DELETE' && path.endsWith('/labels/lbl-2')) {
              return jsonResponse({'deleted': true});
            }
            if (request.method == 'GET' && path.endsWith('/rules')) {
              return jsonResponse([
                {
                  'id': 'r-1',
                  'name': 'Auto Archive',
                  'enabled': true,
                  'matchFrom': 'news@',
                  'actionType': 'ARCHIVE',
                },
              ]);
            }
            if (request.method == 'POST' && path.endsWith('/rules')) {
              final body = jsonDecode(request.body) as Json;
              return jsonResponse({'id': 'r-2', ...body});
            }
            if (request.method == 'PUT' && path.endsWith('/rules/r-1')) {
              final body = jsonDecode(request.body) as Json;
              return jsonResponse({'id': 'r-1', ...body});
            }
            if (request.method == 'POST' && path.endsWith('/rules/run')) {
              return jsonResponse({'evaluated': 5, 'matched': 2, 'applied': 2});
            }
            if (request.method == 'DELETE' && path.endsWith('/rules/r-2')) {
              return jsonResponse({'deleted': true});
            }
            if (request.method == 'GET' && path.endsWith('/templates')) {
              return jsonResponse([
                {
                  'id': 't-1',
                  'name': 'Quick Reply',
                  'subject': 'Re:',
                  'bodyText': 'Thanks, received!',
                },
              ]);
            }
            if (request.method == 'POST' && path.endsWith('/templates')) {
              final body = jsonDecode(request.body) as Json;
              return jsonResponse({'id': 't-2', ...body});
            }
            if (request.method == 'DELETE' && path.endsWith('/templates/t-2')) {
              return jsonResponse({'deleted': true});
            }
            return jsonResponse({});
          }),
        );
      addTearDown(state.dispose);

      // RSVP
      final rsvp = await state.sendCalendarRsvp('m-1', 'ACCEPTED');
      expect(rsvp['status'], 'SENT');
      expect(rsvpBodies.single['status'], 'ACCEPTED');
      expect((rsvpBodies.single['requestId'] as String).isNotEmpty, isTrue);

      // Raw .eml
      final rawBytes = await state.downloadRawMessage('m-1', inline: true);
      expect(utf8.decode(rawBytes), contains('Subject: Raw'));

      // Labels
      await state.loadLabels();
      expect(state.labels.single.name, 'VIP');
      expect(state.labelAssignments['m-1'], ['lbl-1']);
      final createdLabel = await state.createLabel('Bills', '#dc2626');
      expect(createdLabel.id, 'lbl-2');
      await state.setMessageLabels('m-1', ['lbl-1', 'lbl-2']);
      expect(state.labelAssignments['m-1'], ['lbl-1', 'lbl-2']);
      final byLabel = await state.getMessagesForLabel('lbl-1');
      expect(byLabel.length, 1);
      await state.deleteLabel('lbl-2');
      expect(state.labels.map((l) => l.id), ['lbl-1']);

      // Rules
      await state.loadRules();
      expect(state.rules.single.name, 'Auto Archive');
      final createdRule = await state.createRule({
        'name': 'VIP Rule',
        'enabled': true,
        'matchSubject': 'Invoice',
        'actionType': 'MARK_READ',
      });
      expect(createdRule.id, 'r-2');
      final toggled = await state.toggleRule(state.rules.first);
      expect(toggled.enabled, isFalse);
      final runRes = await state.runRulesNow();
      expect(runRes.applied, 2);
      await state.deleteRule('r-2');
      expect(state.rules.length, 1);

      // Templates
      await state.loadTemplates();
      expect(state.templates.single.name, 'Quick Reply');
      final createdTpl = await state.createTemplate(
        name: 'Follow up',
        subject: 'Follow up',
        bodyText: 'Checking in.',
      );
      expect(createdTpl.id, 't-2');
      await state.deleteTemplate('t-2');
      expect(state.templates.length, 1);

      // Logout clears productivity state
      await state.logout(remote: false);
      expect(state.labels, isEmpty);
      expect(state.rules, isEmpty);
      expect(state.templates, isEmpty);
    },
  );

  testWidgets(
    'MessageReader shows label badges and sends direct RFC 5546 RSVP',
    (tester) async {
      String? sentRsvpStatus;
      final state = AppState(MemoryStorage())
        ..authenticated = true
        ..labels = const [
          MailLabelView(id: 'lbl-vip', name: 'VIP', color: '#2563eb'),
        ]
        ..labelAssignments = const {
          'm-invite': ['lbl-vip'],
        }
        ..api = ApiClient(
          'https://mail.example.test',
          client: MockClient((request) async {
            if (request.method == 'POST' && request.url.path.endsWith('/rsvp')) {
              sentRsvpStatus = (jsonDecode(request.body) as Json)['status'] as String?;
              return jsonResponse({'status': 'SENT'});
            }
            return jsonResponse({});
          }),
        );
      addTearDown(state.dispose);

      final detail = MailDetail(
        MailSummary.fromJson({
          ...messageJson,
          'id': 'm-invite',
          'subject': 'Weekly Sync',
        }),
        const [SenderIdentity('Me', 'me@example.com')],
        const [],
        'Please join our weekly sync.',
        null,
        const [],
        '<invite@example.com>',
        calendarInvite: const CalendarInviteView(
          summary: 'Weekly Sync',
          start: '2026-06-01T10:00:00Z',
          end: '2026-06-01T11:00:00Z',
          location: 'Room A',
          organizer: 'alice@example.com',
          method: 'REQUEST',
        ),
      );

      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: darkMailTheme(),
            home: Scaffold(
              body: MessageReader(
                future: Future.value(detail),
                initialDetail: detail,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('VIP'), findsOneWidget);
      expect(find.text('会议邀请：Weekly Sync'), findsOneWidget);

      await tester.tap(find.text('接受'));
      await tester.pumpAndSettle();

      expect(sentRsvpStatus, 'ACCEPTED');
      expect(find.text('已接受并发送标准日历回执 (.ics)'), findsOneWidget);
    },
  );

  testWidgets('MailShell groups Re:/回复： messages when 按主题聚合 is toggled', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final m1 = MailSummary.fromJson({
      ...messageJson,
      'id': 't-1',
      'subject': 'Re: 季度发布计划',
      'receivedAt': 1710000002000,
    });
    final m2 = MailSummary.fromJson({
      ...messageJson,
      'id': 't-2',
      'subject': '回复：季度发布计划',
      'receivedAt': 1710000001000,
    });
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient((_) async => jsonResponse({})),
      )
      ..accounts = [MailAccount.fromJson(accountJson)]
      ..messages = [m1, m2];
    addTearDown(state.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: MaterialApp(theme: darkMailTheme(), home: const MailShell()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Re: 季度发布计划'), findsOneWidget);
    expect(find.text('回复：季度发布计划'), findsOneWidget);

    await tester.ensureVisible(find.text('按主题聚合'));
    await tester.tap(find.text('按主题聚合'));
    await tester.pumpAndSettle();

    expect(find.text('2 封'), findsOneWidget);
  });

  testWidgets('ProductivityDialog renders and creates labels in Dark Mode', (
    tester,
  ) async {
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient((request) async {
          final path = request.url.path;
          if (request.method == 'GET' && path.endsWith('/labels')) {
            return jsonResponse([]);
          }
          if (request.method == 'GET' && path.endsWith('/labels/assignments')) {
            return jsonResponse({});
          }
          if (request.method == 'GET' && path.endsWith('/rules')) {
            return jsonResponse([]);
          }
          if (request.method == 'GET' && path.endsWith('/templates')) {
            return jsonResponse([]);
          }
          if (request.method == 'POST' && path.endsWith('/labels')) {
            final body = jsonDecode(request.body) as Json;
            return jsonResponse({
              'id': 'lbl-new',
              'name': body['name'],
              'color': body['color'],
            });
          }
          return jsonResponse({});
        }),
      );
    addTearDown(state.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: state,
        child: MaterialApp(
          theme: darkMailTheme(),
          home: const Scaffold(body: ProductivityDialog()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '重要客户');
    await tester.tap(find.text('添加'));
    await tester.pumpAndSettle();

    expect(find.text('重要客户'), findsOneWidget);
  });

  testWidgets(
    'MailIsleApp defaults to MailShell and MessageReader supports 往来历史 + quick reply',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final sentPayloads = <Json>[];
      final olderSummary = {
        ...messageJson,
        'id': 'older-1',
        'subject': 'Re: 季度合作方案',
        'receivedAt': 1710000000000,
      };
      final olderDetail = {
        'summary': olderSummary,
        'to': [
          {'email': 'alice@example.test', 'name': 'Alice'},
        ],
        'cc': [],
        'bodyText': '这是之前那一封历史往来邮件的正文。',
        'bodyHtml': null,
        'attachments': [],
        'messageId': '<older@example.test>',
        'contentVersion': 2,
      };

      final state = AppState(MemoryStorage())
        ..starting = false
        ..authenticated = true
        ..accounts = [MailAccount.fromJson(accountJson)]
        ..messages = [
          MailSummary.fromJson({
            ...messageJson,
            'id': 'curr-1',
            'subject': '季度合作方案',
          }),
        ]
        ..api = ApiClient(
          'https://mail.example.test',
          client: MockClient((request) async {
            final path = request.url.path;
            if (request.method == 'GET' && path.endsWith('/contacts/history')) {
              return jsonResponse({
                'email': 'sender@example.test',
                'conversationId': 'conv-1',
                'totalCount': 2,
                'accountIds': ['account'],
                'entries': [
                  {
                    'id': 'curr-1',
                    'summary': {
                      ...messageJson,
                      'id': 'curr-1',
                      'subject': '季度合作方案',
                    },
                    'outgoing': false,
                    'sameSubject': true,
                  },
                  {
                    'id': 'older-1',
                    'summary': olderSummary,
                    'outgoing': true,
                    'sameSubject': true,
                  },
                ],
              });
            }
            if (request.method == 'GET' && path.endsWith('/messages/older-1')) {
              return jsonResponse(olderDetail);
            }
            if (request.method == 'POST' && path.endsWith('/send')) {
              sentPayloads.add(jsonDecode(request.body) as Json);
              return jsonResponse({
                'requestId': 'r-1',
                'status': 'SENT',
                'messageId': '<quick@test>',
                'sentCopySaved': false,
              });
            }
            return jsonResponse({});
          }),
        );
      addTearDown(state.dispose);

      // Default MailIsleApp home is MailShell (homeMode == 'mail')
      expect(state.homeMode, 'mail');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      expect(find.byType(MailShell), findsOneWidget);

      // Mount MessageReader directly and test 往来历史 + Quick Reply
      final currentDetail = MailDetail(
        state.messages.single,
        const [SenderIdentity('alice@example.test', 'Alice')],
        const [],
        '当前邮件正文内容。',
        null,
        const [],
        '<curr@example.test>',
      );
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            theme: darkMailTheme(),
            home: Scaffold(
              body: MessageReader(
                future: Future.value(currentDetail),
                initialDetail: currentDetail,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Open 往来历史 sidebar on desktop
      await tester.tap(find.text('往来历史'));
      await tester.pumpAndSettle();
      expect(find.text('往来历史 (2)'), findsOneWidget);
      expect(find.text('Re: 季度合作方案'), findsOneWidget);

      // Tap older email in history -> switches view + shows back banner
      await tester.tap(find.text('Re: 季度合作方案'));
      await tester.pumpAndSettle();
      expect(find.text('这是之前那一封历史往来邮件的正文。'), findsOneWidget);
      expect(find.textContaining('返回上一封：季度合作方案'), findsOneWidget);

      // Tap back banner -> returns to original message
      await tester.tap(find.textContaining('返回上一封：季度合作方案'));
      await tester.pumpAndSettle();
      expect(find.text('当前邮件正文内容。'), findsOneWidget);

      // Send a quick reply from bottom bar
      await tester.enterText(find.byType(TextField).last, '收到，我马上跟进！');
      await tester.tap(find.widgetWithText(FilledButton, '回复'));
      await tester.pumpAndSettle();
      expect(sentPayloads, hasLength(1));
      expect(sentPayloads.single['subject'], 'Re: 季度合作方案');
      expect(sentPayloads.single['bodyText'], contains('收到，我马上跟进！'));
    },
  );
}
