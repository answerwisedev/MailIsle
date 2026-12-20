import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/main.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/ui/compose_dialog.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

void main() {
  test('MailAccount and SenderIdentity preserve signature in JSON', () {
    final account = MailAccount.fromJson({
      ...accountJson,
      'signature': 'Best regards,\nAlice',
      'identities': [
        {
          'email': 'alice@example.test',
          'name': 'Alice',
          'signature': 'Best regards,\nAlice',
        },
        {
          'email': 'alias@example.test',
          'name': 'Alice Work',
          'signature': 'Work Sig',
        },
      ],
    });
    expect(account.signature, 'Best regards,\nAlice');
    expect(account.identities[1].signature, 'Work Sig');

    final roundTripped = MailAccount.fromJson(account.toJson());
    expect(roundTripped.signature, 'Best regards,\nAlice');
    expect(roundTripped.identities[1].signature, 'Work Sig');
  });

  test('replyAll, forward subject/body, and signature helpers behave cleanly', () {
    final detail = MailDetail(
      MailSummary.fromJson({
        ...messageJson,
        'subject': 'Quarterly Review',
        'from': {'email': 'bob@example.test', 'name': 'Bob'},
      }),
      const [
        SenderIdentity('alice@example.test', 'Alice'),
        SenderIdentity('carol@example.test', 'Carol'),
      ],
      const [
        SenderIdentity('dave@example.test', 'Dave'),
        SenderIdentity('carol@example.test', 'Carol'),
        SenderIdentity('alice@example.test', 'Alice'),
      ],
      'Line 1\nLine 2',
      null,
      const [],
      '<m1@example.test>',
    );

    final recipients = buildReplyAllRecipients(detail, ['alice@example.test']);
    expect(recipients.to, ['bob@example.test', 'carol@example.test']);
    expect(recipients.cc, ['dave@example.test']);

    expect(normalizeReplySubject('Quarterly Review'), 'Re: Quarterly Review');
    expect(normalizeReplySubject('Re: Quarterly Review'), 'Re: Quarterly Review');
    expect(normalizeForwardSubject('Quarterly Review'), 'Fwd: Quarterly Review');
    expect(normalizeForwardSubject('Fwd: Quarterly Review'), 'Fwd: Quarterly Review');

    final forwardBody = buildForwardBody(detail);
    expect(forwardBody, contains('---------- 转发的邮件 ----------'));
    expect(forwardBody, contains('发件人: Bob <bob@example.test>'));
    expect(forwardBody, contains('Line 1\nLine 2'));

    expect(
      composeBodyWithSignature('Alice', '\n\n> quoted'),
      '\n\n-- \nAlice\n\n> quoted',
    );
    expect(composeBodyWithSignature('   ', '\n\n> quoted'), '\n\n> quoted');
  });

  test('AppState archive, spam, trash, and move hit Sprint 1 endpoints and evict caches', () async {
    final calls = <String>[];
    String? movedToFolder;
    final state = testState(
      withAccount: true,
      onMailAction: (request) async {
        calls.add('${request.method} ${request.url.path}');
        if (request.url.path.endsWith('/move')) {
          movedToFolder = (jsonDecode(request.body) as Json)['folder'] as String?;
        }
        return jsonResponse(true);
      },
    );
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    await state.loadInbox();
    expect(state.messages, hasLength(1));
    final msg = state.messages.first;

    await state.archiveMessage(msg);
    expect(calls.last, 'POST /api/v1/messages/opaque-id/archive');

    await state.spamMessage(msg);
    expect(calls.last, 'POST /api/v1/messages/opaque-id/spam');

    await state.trashMessage(msg);
    expect(calls.last, 'POST /api/v1/messages/opaque-id/trash');

    await state.moveMessage(msg, 'Projects');
    expect(calls.last, 'POST /api/v1/messages/opaque-id/move');
    expect(movedToFolder, 'Projects');
  });

  testWidgets('ComposeDialog replyAll populates recipients + signature and forward loads attachments', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final state = testState(
      withAccount: true,
      accountFixtures: [
        {
          ...accountJson,
          'signature': 'Cheers,\nAlice',
          'identities': [
            {
              'email': 'alice@example.test',
              'name': 'Alice',
              'signature': 'Cheers,\nAlice',
            },
          ],
        },
      ],
      attachmentBytes: utf8.encode('hello attachment'),
    );
    await state.start();
    await state.authenticate('tester', 'test-password-long');

    final detail = MailDetail(
      MailSummary.fromJson(messageJson),
      const [
        SenderIdentity('alice@example.test', 'Alice'),
        SenderIdentity('teammate@example.test', 'Teammate'),
      ],
      const [SenderIdentity('observer@example.test', 'Observer')],
      'Original body',
      null,
      const [
        MailAttachment('2', 'report.txt', 'text/plain', 16),
        MailAttachment('3', 'inline.png', 'image/png', 10, inline: true),
      ],
      '<orig@example.test>',
    );

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          home: Scaffold(
            body: ComposeDialog(reply: detail, replyAll: true),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('回复全部'), findsOneWidget);
    final toField = tester.widget<TextFormField>(
      find.widgetWithText(TextFormField, '收件人'),
    );
    final ccField = tester.widget<TextFormField>(
      find.widgetWithText(TextFormField, '抄送（可选）'),
    );
    final bodyField = tester.widget<TextFormField>(
      find.widgetWithText(TextFormField, '从这里开始写下你的消息…'),
    );
    expect(toField.controller!.text, 'sender@example.test, teammate@example.test');
    expect(ccField.controller!.text, 'observer@example.test');
    expect(bodyField.controller!.text, contains('-- \nCheers,\nAlice'));
    expect(bodyField.controller!.text, contains('Original body'));

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          home: Scaffold(
            body: ComposeDialog(key: const ValueKey('forward'), forward: detail),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('转发邮件'), findsOneWidget);
    final fwdSubject = tester.widget<TextFormField>(
      find.widgetWithText(TextFormField, '主题'),
    );
    expect(fwdSubject.controller!.text, 'Fwd: 跨平台邮件测试');
    expect(find.textContaining('report.txt'), findsOneWidget);
    expect(find.textContaining('inline.png'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('long poll applies contact updates and removals without refetching the list', () async {
    final state = testState(
      withAccount: true,
      onChanges: (request) async {
        expect(request.url.queryParameters['delta'], 'true');
        return jsonResponse({
          'revision': 2, 'live': true,
          'updated': [{...conversationJson, 'id': 'fresh', 'archived': true}],
          'removed': [conversationJson['id']],
        });
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    await state.loadConversations();
    final event = await state.waitForChanges(1);
    expect(state.applyConversationChanges(event!.delta), isTrue);
    expect(state.conversations.single.id, 'fresh');
    expect(state.conversations.single.archived, isTrue);
    expect(state.applyConversationChanges(null), isFalse);
  });

  test('a failed list read cannot acknowledge a change until replay', () async {
    var disconnected = false;
    final state = testState(
      withAccount: true,
      onConversationList: () async => disconnected
          ? jsonResponse(null, 503)
          : jsonResponse([conversationJson]),
      onInboxList: (_) async => disconnected
          ? jsonResponse(null, 503)
          : jsonResponse({'messages': [messageJson], 'failures': []}),
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    await state.refreshChangedConversations(null);
    await state.refreshChangedInbox();
    disconnected = true;
    await expectLater(
      state.refreshChangedConversations(null),
      throwsA(isA<ApiFailure>()),
    );
    await expectLater(state.refreshChangedInbox(), throwsA(isA<ApiFailure>()));
    expect(state.messages.single.id, messageJson['id']);
    disconnected = false;
    await state.refreshChangedConversations(null);
    await state.refreshChangedInbox();
    expect(state.offline, isFalse);
  });

  test('undo uses the issued token and does not repeat the original action', () async {
    final paths = <String>[];
    final state = testState(withAccount: true, onMailAction: (request) async {
      if (request.url.path.endsWith('/trash')) {
        paths.add(request.url.path);
        return jsonResponse({'ok': true, 'undoToken': 'move-1'});
      }
      if (request.url.path.contains('/undo/')) {
        paths.add(request.url.path);
        return jsonResponse({'succeeded': ['id'], 'failed': []});
      }
      return jsonResponse(true);
    });
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    await state.loadInbox();
    final token = await state.trashMessage(state.messages.first);
    await state.undoMove(token!);
    await Future<void>.delayed(Duration.zero);
    expect(paths, ['/api/v1/messages/opaque-id/trash', '/api/v1/messages/undo/move-1']);
  });

  testWidgets('swipe archive snackbar auto-dismisses instead of persisting', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final state = testState(withAccount: true, onMailAction: (request) async {
      if (request.url.path.endsWith('/archive')) {
        expect(request.url.queryParameters['receipt'], 'true');
        return jsonResponse({'ok': true, 'undoToken': 'archive-1'});
      }
      return jsonResponse(true);
    });
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'test-password-long');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();

    // Switch from conversation mode to classic mail list on narrow viewport if needed.
    final mailViewBtn = find.byTooltip('邮件视图');
    if (mailViewBtn.evaluate().isNotEmpty) {
      await tester.tap(mailViewBtn);
      await tester.pumpAndSettle();
    }

    final dismissible = find.byType(Dismissible).first;
    expect(dismissible, findsOneWidget);
    await tester.drag(dismissible, const Offset(-320, 0));
    await tester.pumpAndSettle();

    expect(find.text('已归档'), findsOneWidget);
    expect(find.text('撤销'), findsOneWidget);
    final snack = tester.widget<SnackBar>(find.byType(SnackBar));
    expect(snack.persist, isFalse);
    expect(snack.duration, const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.text('已归档'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('logout after saved session refreshes status and shows registration', (
    tester,
  ) async {
    final state = testState(withAccount: true, allowRegistration: true);
    addTearDown(state.dispose);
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
    await state.start();
    expect(state.authenticated, isTrue);
    expect(state.allowRegistration, isFalse);

    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.pumpAndSettle();

    await state.logout(remote: false);
    await tester.pumpAndSettle();

    expect(state.allowRegistration, isTrue);
    expect(find.text('注册账号'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
