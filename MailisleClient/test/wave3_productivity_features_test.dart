import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/compose_dialog.dart';
import 'package:mailisle/ui/message_reader.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

void main() {
  test('simpleMarkdownToHtml converts formatting and escapes raw HTML safely', () {
    final html = simpleMarkdownToHtml(
      '**Bold** and *italic* with [link](https://mailisle.com)\n- item 1\n- item 2\n> quote\n<script>x</script>',
    );
    expect(html, contains('<strong>Bold</strong>'));
    expect(html, contains('<em>italic</em>'));
    expect(html, contains('<a href="https://mailisle.com">link</a>'));
    expect(html, contains('<ul><li>item 1</li><li>item 2</li></ul>'));
    expect(html, contains('<blockquote>quote</blockquote>'));
    expect(html, isNot(contains('<script>')));
  });

  test('AppState persists theme/locale and handles schedule, snooze, mute, folders, search, unsubscribe', () async {
    final storage = MemoryStorage();
    final state = testState(storage: storage, withAccount: true);
    await state.start();
    await state.authenticate('tester', 'test-password-long');

    await state.setThemeMode(ThemeMode.dark);
    await state.setLocaleCode('en');
    expect(state.themeMode, ThemeMode.dark);
    expect(state.localeCode, 'en');
    expect(await storage.preference('ui_theme'), 'dark');
    expect(await storage.preference('ui_locale'), 'en');

    final created = await state.createFolder('account', 'VIP');
    expect(created['name'], 'VIP');
    await state.deleteFolder('account', 'VIP');

    final hits = await state.searchLocalMessages(query: '跨平台');
    expect(hits, hasLength(1));

    final unsub = await state.unsubscribeMessage('opaque-id');
    expect(unsub.performed, isTrue);

    await state.snoozeConversation(
      conversationJson['id'] as String,
      DateTime.now().add(const Duration(hours: 2)).millisecondsSinceEpoch,
    );
    await state.muteConversation(conversationJson['id'] as String, true);

    final scheduled = await state.scheduleSend(
      {
        'requestId': '11111111-1111-4111-8111-111111111111',
        'accountId': 'account',
        'from': 'alice@example.test',
        'to': ['bob@example.test'],
        'subject': 'Scheduled',
        'bodyText': 'Hello later',
      },
      DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
      const [],
    );
    expect(scheduled.id, 'sched-1');
    await state.cancelScheduledSend(scheduled.id);
  });

  testWidgets('MessageReader renders unsubscribe banner, calendar invite card, and auth status', (
    tester,
  ) async {
    final detail = MailDetail(
      MailSummary.fromJson(messageJson),
      const [SenderIdentity('alice@example.test', 'Alice')],
      const [],
      'Please join our sync.',
      null,
      const [],
      '<invite@example.test>',
      unsubscribe: const UnsubscribeInfo(
        url: 'https://news.example.test/unsub',
        oneClick: true,
      ),
      calendarInvite: const CalendarInviteView(
        summary: 'Q1 Roadmap Review',
        start: '2026-12-20 10:00',
        location: 'Room 404',
      ),
      authStatus: const MailAuthStatus(spf: 'pass', dkim: 'pass', dmarc: 'pass'),
    );
    final state = testState(withAccount: true);
    await state.start();
    await state.authenticate('tester', 'test-password-long');

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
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

    expect(find.text('一键退订'), findsOneWidget);
    expect(find.text('会议邀请：Q1 Roadmap Review'), findsOneWidget);
    expect(find.text('接受'), findsOneWidget);
    expect(find.textContaining('SPF:pass'), findsOneWidget);
  });

  testWidgets('ComposeDialog rich HTML toggle sends sanitized bodyHtml', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    Json? sent;
    final state = testState(withAccount: true, onSend: (m) => sent = m);
    await state.start();
    await state.authenticate('tester', 'test-password-long');

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: const MaterialApp(home: Scaffold(body: ComposeDialog())),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextFormField, '收件人'),
      'bob@example.test',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, '主题'),
      'Rich Mail',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, '从这里开始写下你的消息…'),
      'Hello **world**',
    );
    await tester.tap(find.text('富文本排版'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('发送邮件'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();

    expect(sent, isNotNull);
    expect(sent!['bodyHtml'], contains('<strong>world</strong>'));
  });
}
