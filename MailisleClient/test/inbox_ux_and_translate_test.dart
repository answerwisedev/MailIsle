import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/mail_shell.dart';
import 'package:mailisle/ui/message_reader.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

void main() {
  testWidgets(
    'MailShell wraps filter chips on desktop width and marks all inbox messages read',
    (tester) async {
      tester.view.physicalSize = const Size(1360, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final calls = <String>[];
      final state = testState(
        withAccount: true,
        onMarkAllRead: (_) async {
          calls.add('POST /api/v1/conversations/seen');
          return jsonResponse({'marked': 1, 'remaining': 0, 'failures': []});
        },
        onMailAction: (request) async {
          calls.add('${request.method} ${request.url.path}');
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
      await state.loadInbox();
      expect(state.messages.any((m) => m.unread), isTrue);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: const MaterialApp(home: MailShell()),
        ),
      );
      await tester.pumpAndSettle();

      // Desktop layout uses Wrap so filter chips do not clip off-screen.
      final peopleChip = find.text('人际');
      final multiSelectChip = find.text('多选');
      expect(peopleChip, findsOneWidget);
      expect(multiSelectChip, findsOneWidget);
      final wrapAncestor = find.ancestor(
        of: peopleChip,
        matching: find.byType(Wrap),
      );
      expect(wrapAncestor, findsAtLeastNWidgets(1));

      // All chips should remain inside the inbox list pane bounds (not clipped right).
      final multiRect = tester.getRect(multiSelectChip);
      expect(multiRect.right, lessThanOrEqualTo(660));

      // Tap one-click Mark All Read button and confirm dialog.
      final markAllButton = find.byIcon(Icons.done_all_rounded);
      expect(markAllButton, findsOneWidget);
      await tester.tap(markAllButton);
      await tester.pumpAndSettle();

      expect(find.text('全部标为已读？'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, '全部已读'));
      await tester.pumpAndSettle();

      expect(calls, contains('POST /api/v1/messages/batch'));
      expect(calls, contains('POST /api/v1/conversations/seen'));
      expect(state.messages.any((m) => m.unread), isFalse);
    },
  );

  testWidgets(
    'MessageReader translates email, switches target language, and hides translation',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final translateRequests = <Json>[];
      final state = testState(
        withAccount: true,
        onMailAction: (request) async {
          if (request.url.path.endsWith('/translate')) {
            final body = jsonDecode(request.body) as Json;
            translateRequests.add(body);
            final target = body['targetLang'] as String;
            return jsonResponse({
              'translatedSubject': target == 'ja' ? 'プロジェクト更新' : '项目进度更新',
              'translatedText': target == 'ja'
                  ? 'こんにちは、今週末にリリース予定です。'
                  : '你好，我们计划在本周末发布新版本。',
              'detectedSourceLang': 'en',
              'targetLang': target,
              'provider': 'google',
              'truncated': false,
            });
          }
          return jsonResponse(true);
        },
      );
      await state.start();
      await state.authenticate('tester', 'test-password-long');

      final englishMail = MailDetail(
        MailSummary.fromJson({
          ...messageJson,
          'subject': 'Project Release Update',
        }),
        const [SenderIdentity('me@example.test', 'Me')],
        const [],
        'Hello, we plan to ship the new release this weekend.',
        null,
        const [],
        '<en-mail@example.test>',
      );

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: MaterialApp(
            home: Scaffold(
              body: MessageReader(
                future: Future.value(englishMail),
                initialDetail: englishMail,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Trigger translation: replaces original subject and body in-place (no duplicate original text)
      final translateBtn = find.byIcon(Icons.translate_rounded);
      expect(translateBtn, findsOneWidget);
      await tester.tap(translateBtn);
      await tester.pumpAndSettle();

      expect(translateRequests, hasLength(1));
      expect(translateRequests.first['targetLang'], 'zh-CN');
      expect(find.text('项目进度更新'), findsOneWidget);
      expect(find.text('你好，我们计划在本周末发布新版本。'), findsOneWidget);
      expect(find.text('Project Release Update'), findsNothing);
      expect(
        find.text('Hello, we plan to ship the new release this weekend.'),
        findsNothing,
      );

      // Toggle back to original text and then back to translated text without re-requesting
      await tester.tap(find.text('查看原文'));
      await tester.pumpAndSettle();
      expect(find.text('Project Release Update'), findsOneWidget);
      expect(find.text('项目进度更新'), findsNothing);
      expect(translateRequests, hasLength(1));

      await tester.tap(find.text('查看译文'));
      await tester.pumpAndSettle();
      expect(find.text('项目进度更新'), findsOneWidget);

      // Switch target language to Japanese
      await tester.tap(find.text('简体中文'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('日本語').last);
      await tester.pumpAndSettle();

      expect(translateRequests, hasLength(2));
      expect(translateRequests.last['targetLang'], 'ja');
      expect(find.text('プロジェクト更新'), findsOneWidget);
      expect(find.text('こんにちは、今週末にリリース予定です。'), findsOneWidget);

      // Close translation restores original email cleanly
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pumpAndSettle();
      expect(find.text('プロジェクト更新'), findsNothing);
      expect(find.text('Project Release Update'), findsOneWidget);
    },
  );

  testWidgets(
    'MailShell omits header title and subtitle on compact mobile width',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final state = testState(withAccount: true);
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await state.loadInbox();

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: const MaterialApp(home: MailShell()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.menu), findsOneWidget);
      expect(find.text('统一收件箱'), findsNothing);
      expect(find.text('所有来信，在一处相遇。'), findsNothing);
      expect(find.byIcon(Icons.done_all_rounded), findsOneWidget);
      expect(find.byIcon(Icons.refresh_rounded), findsOneWidget);
      expect(find.byIcon(Icons.tune_rounded), findsOneWidget);
    },
  );
}
