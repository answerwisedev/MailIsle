import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/mail_shell.dart';
import 'package:mailisle/ui/mail_storage_dialog.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

void main() {
  test('badges count each unread once and use provider mailbox roles', () async {
    final state = testState();
    await state.start();
    addTearDown(state.dispose);
    final chat = ChatConversation.fromJson({
      ...conversationJson,
      'accountIds': ['account', 'second'],
      'unreadCount': 5,
      'unreadByAccount': {'account': 2, 'second': 3},
    });
    state.conversations = [ChatConversation.fromJson(chat.toJson())];
    expect(state.unreadCountForAccount(null), 5);
    expect(state.unreadCountForAccount('second'), 3);
    expect(state.unreadCountForAccount('account'), 2);
    state.conversations = [
      ChatConversation.fromJson({...chat.toJson(), 'archived': true}),
    ];
    expect(state.unreadCountForAccount(null), 0);
    state.conversations = [];
    state.messages = [
      for (final role in ['inbox', 'archive', 'junk'])
        MailSummary.fromJson({
          ...messageJson,
          'folder': 'mb-1',
          'folderRoles': {'mb-1': role},
          'unread': true,
        }),
    ];
    expect(state.unreadCountForAccount(null), 1);
  });
  test(
    'offline search protects trash and batch delete rejects mixed folders',
    () async {
      final requests = <Json>[];
      final state = testState(
        withAccount: true,
        onFolderList: (_) async => jsonResponse([
          {'path': 'Trash', 'name': '垃圾箱', 'inTrash': true},
        ]),
        onMailAction: (request) async {
          if (request.url.path.endsWith('/messages/batch')) {
            final body = jsonDecode(request.body) as Json;
            requests.add(body);
            return jsonResponse({'succeeded': body['ids'], 'failed': []});
          }
          return jsonResponse({});
        },
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await state.selectMailbox('account', 'Trash');
      final target = MailSummary.fromJson({
        ...messageJson,
        'folder': 'Trash',
        'inTrash': true,
        'subject': 'invoice',
      });
      final other = MailSummary.fromJson({
        ...messageJson,
        'id': 'keep',
        'subject': 'invoice',
      });
      state.messages = [target, other];
      expect(await state.searchOfflineCachedMessages(query: 'invoice'), [
        other,
      ]);
      expect(
        await state.searchOfflineCachedMessages(query: 'in:trash invoice'),
        [target],
      );
      await expectLater(
        state.batchMailAction([target, other], 'PERMANENT_DELETE'),
        throwsException,
      );
      expect(requests, isEmpty);
      await state.batchMailAction([target], 'PERMANENT_DELETE');
      expect(requests.single, {
        'ids': [target.id],
        'action': 'PERMANENT_DELETE',
      });
      await Future<void>.delayed(Duration.zero);
    },
  );

  test(
    'switching a server rule preserves its conditions and combined actions',
    () {
      final input = {
        'name': 'filter',
        'matchBody': '账单',
        'actionMarkRead': true,
        'matchHasAttachment': true,
        'actionTrash': true,
        'actionLabelId': 'tag',
        'actionArchive': false,
      };
      final rule = MailRuleView.fromJson({
        ...input,
        'id': 'key',
        'enabled': true,
      });
      expect(rule.toInputJson(enabledOverride: false), {
        ...input,
        'enabled': false,
      });
    },
  );

  testWidgets('empty trash requires confirmation tied to preview and mailbox', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final writes = <Json>[];
    final state = testState(
      withAccount: true,
      onFolderList: (_) async => jsonResponse([
        {'path': 'Trash', 'name': '垃圾箱', 'inTrash': true},
      ]),
      onInboxList: (_) async => jsonResponse({'messages': [], 'failures': []}),
      onMailAction: (request) async {
        if (request.url.path.endsWith('/account/trash/preview')) {
          return jsonResponse({
            'count': 5,
            'protectedCount': 1,
            'confirmation': 'v1',
          });
        }
        if (request.url.path.endsWith('/account/trash/empty')) {
          writes.add(jsonDecode(request.body) as Json);
          return jsonResponse({'deleted': 5, 'failed': 0, 'protectedCount': 1});
        }
        return jsonResponse({});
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
    await tester.pumpAndSettle();
    for (final choice in ['取消', '永久删除']) {
      await tester.tap(find.text('清空垃圾箱').first);
      await tester.pumpAndSettle();
      expect(find.textContaining('永久删除 5 封'), findsOneWidget);
      expect(writes, isEmpty);
      await tester.tap(find.text(choice).last);
      await tester.pumpAndSettle();
    }
    expect(writes, [
      {'confirmation': 'v1'},
    ]);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('server cache panel saves limits and asks before clearing', (
    tester,
  ) async {
    final writes = <Json>[];
    final state = testState(
      withAccount: true,
      onMailAction: (request) async {
        if (!request.url.path.contains('/storage/cache')) {
          return jsonResponse({});
        }
        if (request.method != 'GET') {
          writes.add(jsonDecode(request.body) as Json);
        }
        return jsonResponse({
          'messages': 12,
          'indexed': 10,
          'bodyBytes': 2048,
          'reclaimableBytes': 1024,
          'removed': 1,
          'policy': {'retentionDays': 30, 'maxMiB': 0},
        });
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: const MaterialApp(home: MailStorageDialog()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('10 / 12'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '64');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(writes.single, {'retentionDays': 30, 'maxMiB': 64});
    await tester.tap(find.text('立即清理正文'));
    await tester.pumpAndSettle();
    expect(writes, hasLength(1));
    await tester.tap(find.text('清理'));
    await tester.pumpAndSettle();
    expect(writes.last, {'confirm': true});
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('unread chip queries server inbox unread beyond top 50 page', (
    tester,
  ) async {
    Uri? searchUri;
    final state = testState(
      withAccount: true,
      onInboxList: (_) async => jsonResponse({
        'messages': [
          {
            ...messageJson,
            'id': 'recent-read',
            'subject': '最新已读邮件',
            'unread': false,
          },
        ],
        'failures': <Json>[],
      }),
      onMailAction: (request) async {
        if (request.url.path.endsWith('/messages/search')) {
          searchUri = request.url;
          return jsonResponse([
            {
              ...messageJson,
              'id': 'older-unread',
              'subject': '第 60 封历史未读',
              'unread': true,
            },
          ]);
        }
        return jsonResponse({});
      },
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await state.loadInbox();
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: const MaterialApp(home: MailShell(autoSync: false)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('最新已读邮件'), findsOneWidget);
    await tester.tap(find.text('仅未读'));
    await tester.pumpAndSettle();
    expect(searchUri?.queryParameters['q'], 'in:inbox');
    expect(searchUri?.queryParameters['unreadOnly'], 'true');
    expect(searchUri?.queryParameters['limit'], '100');
    expect(find.text('第 60 封历史未读'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
