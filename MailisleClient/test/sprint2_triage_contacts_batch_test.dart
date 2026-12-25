import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/main.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/compose_dialog.dart';
import 'package:mailisle/ui/message_reader.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

void main() {
  test('extractVerificationCode extracts OTP only in verification contexts', () {
    expect(
      extractVerificationCode('登录验证码', '您的安全验证码为 482910，5分钟内有效'),
      '482910',
    );
    expect(
      extractVerificationCode('Your security code is 739104', ''),
      '739104',
    );
    expect(
      extractVerificationCode('2026 年度预算汇报', '总金额 128000 元，请查阅'),
      isNull,
    );
  });

  test('ChatConversation preserves triage category and AppState handles contacts & batch actions', () async {
    final conv = ChatConversation.fromJson({
      ...conversationJson,
      'category': 'NOTIFICATIONS',
    });
    expect(conv.category, 'NOTIFICATIONS');
    expect(ChatConversation.fromJson(conv.toJson()).category, 'NOTIFICATIONS');

    final actions = <String>[];
    final state = testState(
      withAccount: true,
      onMailAction: (request) async {
        actions.add('${request.method} ${request.url.path}');
        if (request.url.path.endsWith('/contacts')) {
          return jsonResponse([
            {
              'email': 'alice@studio.test',
              'name': 'Alice Chen',
              'lastAt': 1733875200000,
              'messageCount': 8,
              'category': 'PEOPLE',
            },
          ]);
        }
        if (request.url.path.endsWith('/messages/batch')) {
          final body = jsonDecode(request.body) as Json;
          return jsonResponse({
            'succeeded': body['ids'],
            'failed': [],
          });
        }
        return jsonResponse(true);
      },
    );
    await state.start();
    await state.authenticate('tester', 'test-password-long');

    final contacts = await state.searchContacts(query: 'alice');
    expect(contacts, hasLength(1));
    expect(contacts.first.email, 'alice@studio.test');
    expect(actions.first, 'GET /api/v1/contacts');

    await state.loadInbox();
    expect(state.messages, hasLength(1));
    final batchRead = await state.batchMailAction(state.messages, 'MARK_READ');
    expect(batchRead.succeeded, ['opaque-id']);
    expect(state.messages.first.unread, isFalse);

    final batchArchive = await state.batchMailAction(state.messages, 'ARCHIVE');
    expect(batchArchive.succeeded, ['opaque-id']);
    expect(state.messages, isEmpty);
  });

  testWidgets('ChatShell filters conversations by smart triage category', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final state = testState(
      withAccount: true,
      conversationFixtures: [
        {
          ...conversationJson,
          'id': 'conv-human',
          'title': 'Alice Chen',
          'category': 'PEOPLE',
        },
        {
          ...conversationJson,
          'id': 'conv-bot',
          'title': 'Security Bot',
          'category': 'NOTIFICATIONS',
        },
      ],
    );
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();

    expect(find.text('Alice Chen'), findsOneWidget);
    expect(find.text('Security Bot'), findsOneWidget);

    await tester.tap(find.text('人际对话'));
    await tester.pumpAndSettle();
    expect(find.text('Alice Chen'), findsOneWidget);
    expect(find.text('Security Bot'), findsNothing);

    await tester.tap(find.text('系统通知'));
    await tester.pumpAndSettle();
    expect(find.text('Alice Chen'), findsNothing);
    expect(find.text('Security Bot'), findsOneWidget);
  });

  testWidgets('ComposeDialog supports Bcc, contact autocomplete, and 5s Undo Send', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    Json? sentPayload;
    final state = testState(
      withAccount: true,
      onSend: (payload) => sentPayload = payload,
    );
    await state.start();
    await state.authenticate('tester', 'test-password-long');

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: const MaterialApp(home: Scaffold(body: ComposeDialog())),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('+ 密送'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextFormField, '密送 Bcc（可选）'), findsOneWidget);

    await tester.enterText(
      find.widgetWithText(TextFormField, '收件人'),
      'send',
    );
    await tester.pump(const Duration(milliseconds: 220));
    await tester.pumpAndSettle();
    expect(find.text('测试发件人 <sender@example.test>'), findsOneWidget);
    await tester.tap(find.text('测试发件人 <sender@example.test>'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextFormField, '密送 Bcc（可选）'),
      'audit@example.test',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, '主题'),
      'Undo Send Test',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, '从这里开始写下你的消息…'),
      'Hello with Bcc',
    );

    // Choose 5s Undo Send, verify SMTP is NOT called yet, then undo cleanly
    await tester.tap(find.text('发送邮件'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('5秒后发送（可撤销）'));
    await tester.pump();
    expect(find.textContaining('秒后发送（尚未提交发信服务器）'), findsOneWidget);
    expect(sentPayload, isNull);

    await tester.tap(find.text('撤销发送'));
    await tester.pumpAndSettle();
    expect(sentPayload, isNull);
    expect(find.text('发送邮件'), findsOneWidget);

    // Now send immediately and confirm bcc is transmitted
    await tester.tap(find.text('发送邮件'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    expect(sentPayload, isNotNull);
    expect(sentPayload!['bcc'], ['audit@example.test']);
  });

  testWidgets('MessageReader displays one-click OTP copy bar when verification code is present', (
    tester,
  ) async {
    final otpMail = MailDetail(
      MailSummary.fromJson({
        ...messageJson,
        'subject': '安全验证提醒',
      }),
      const [SenderIdentity('alice@example.test', 'Alice')],
      const [],
      '您的登录验证码是 619284，请勿泄露。',
      null,
      const [],
      '<otp@example.test>',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MessageReader(
            future: Future.value(otpMail),
            initialDetail: otpMail,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('检测到验证码：619284'), findsOneWidget);
    expect(find.text('复制验证码'), findsOneWidget);
  });
}
