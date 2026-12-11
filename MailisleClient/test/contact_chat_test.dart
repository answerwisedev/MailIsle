import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/main.dart';
import 'package:mailisle/models.dart';

import 'support/fakes.dart';

final secondAccount = {
  ...accountJson,
  'id': 'second',
  'email': 'second@example.test',
  'name': '第二个邮箱',
  'identities': [
    {'email': 'second@example.test', 'name': 'Second'},
  ],
};
final contactId = sha256
    .convert(utf8.encode('contact|sender@example.test'))
    .toString();
String draftKey(String account) =>
    'chat-draft:${sha256.convert(utf8.encode('$account|sender@example.test'))}';
Json contact({Map<String, List<String>> legacy = const {}}) => {
  ...conversationJson,
  'id': contactId,
  'accountIds': ['account', 'second'],
  'legacyConversationIds': legacy,
};

class LegacyDraftStorage extends MemoryStorage {
  final reads = <String>[];
  final batches = <List<String>>[];

  @override
  Future<dynamic> cached(String scope, String key) {
    if (key.startsWith('chat-draft:') && key != draftKey('account')) {
      reads.add(key);
    }
    return super.cached(scope, key);
  }

  @override
  Future<Map<String, dynamic>> cachedEntries(String scope, List<String> keys) {
    if (keys.any((key) => key.startsWith('chat-draft:'))) batches.add(keys);
    return super.cachedEntries(scope, keys);
  }
}

void main() {
  Future<void> show(WidgetTester tester, AppState state) async {
    tester.view.physicalSize = const Size(1200, 900);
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

  Finder getInput() => find.widgetWithText(TextField, '输入消息，将以邮件发送…');
  Future<void> sender(WidgetTester tester, String email) async {
    final menu = find.byWidgetPredicate(
      (w) => w is DropdownButton<String> && (w.value?.contains('|') ?? false),
    );
    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text(email).last);
    await tester.pumpAndSettle();
  }

  test('contact metadata roundtrips all source accounts and legacy draft references', () {
    final c = ChatConversation.fromJson(
      contact(
        legacy: {
          'account': ['old'],
        },
      ),
    );
    expect(c.includesAccount('second'), isTrue);
    expect(c.contactEmail, 'sender@example.test');
    final restored = ChatConversation.fromJson(c.toJson());
    expect(restored.accountIds, ['account', 'second']);
    expect(restored.legacyConversationIds['account'], ['old']);

    expect(c.withSendingAccount(MailAccount.fromJson(accountJson)), same(c));
    final second = MailAccount.fromJson(secondAccount);
    final projected = c.withSendingAccount(second);
    expect(projected.toJson(), {
      ...c.toJson(),
      'accountId': second.id,
      'accountName': second.name,
      'accountEmail': second.email,
    });
    expect(projected.participants, same(c.participants));
    expect(projected.legacyConversationIds, same(c.legacyConversationIds));
  });

  testWidgets(
    'one contact remains visible when filtering either source mailbox',
    (tester) async {
      final state = testState(
        withAccount: true,
        accountFixtures: [accountJson, secondAccount],
        conversationFixtures: [contact()],
      );
      await show(tester, state);
      final filter = find.byWidgetPredicate(
        (w) =>
            w is DropdownButton<String> && !(w.value?.contains('|') ?? false),
      );
      await tester.tap(filter);
      await tester.pumpAndSettle();
      await tester.tap(find.text('second@example.test').last);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(ListView).first,
          matching: find.text('测试发件人'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the open timeline removes mail when a source mailbox is disconnected',
    (tester) async {
      final summary = {
        ...messageJson,
        'accountId': 'second',
        'accountEmail': 'second@example.test',
      };
      final state = testState(
        withAccount: true,
        accountFixtures: [accountJson, secondAccount],
        conversationFixtures: [contact()],
        entryFixtures: [
          {...incomingEntryJson, 'conversationId': contactId},
          {
            ...incomingEntryJson,
            'id': 'second-mail',
            'conversationId': contactId,
            'summary': summary,
            'detail': {
              ...incomingDetailJson,
              'summary': summary,
              'bodyText': '来自第二个邮箱的消息',
            },
          },
        ],
      );
      await show(tester, state);
      expect(find.text('收到的聊天消息'), findsOneWidget);
      expect(find.text('来自第二个邮箱的消息'), findsOneWidget);

      state.accounts = state.accounts.where((a) => a.id != 'second').toList();
      state.clearError();
      await tester.pumpAndSettle();

      expect(find.text('收到的聊天消息'), findsOneWidget);
      expect(find.text('来自第二个邮箱的消息'), findsNothing);
    },
  );

  testWidgets(
    'reply goes only to contact, never inherits original CC or Reply-To targets',
    (tester) async {
      final sent = <Json>[];
      final summary = {
        ...messageJson,
        'cc': [
          {'email': 'other@example.test', 'name': 'Other'},
        ],
        'replyTo': [
          {'email': 'helpdesk@example.test', 'name': ''},
        ],
      };
      final entry = {
        ...incomingEntryJson,
        'conversationId': contactId,
        'summary': summary,
        'detail': {...incomingDetailJson, 'summary': summary},
      };
      final state = testState(
        withAccount: true,
        conversationFixtures: [contact()],
        entryFixtures: [entry],
        onSend: sent.add,
      );
      await show(tester, state);
      await tester.enterText(getInput(), '只给当前联系人');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '发送'));
      await tester.pumpAndSettle();
      expect(sent.single['to'], ['sender@example.test']);
      expect(sent.single['cc'], isEmpty);
      expect(sent.single['accountId'], 'account');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'sender switch preserves a separate draft for each account and routes SMTP correctly',
    (tester) async {
      final sent = <Json>[];
      final state = testState(
        withAccount: true,
        accountFixtures: [accountJson, secondAccount],
        conversationFixtures: [contact()],
        onSend: sent.add,
      );
      await show(tester, state);
      await tester.enterText(getInput(), '第一个邮箱的草稿');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byTooltip('展开邮件选项'));
      await tester.pumpAndSettle();
      await sender(tester, 'second@example.test');
      expect(tester.widget<TextField>(getInput()).controller!.text, isEmpty);
      await tester.enterText(getInput(), '第二个邮箱发出');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '发送'));
      await tester.pumpAndSettle();
      expect(sent.single['accountId'], 'second');
      expect(sent.single['from'], 'second@example.test');
      expect(
        sent.single.containsKey('inReplyTo'),
        isFalse,
      ); // no message in this mailbox
      await sender(tester, 'alice@example.test');
      expect(tester.widget<TextField>(getInput()).controller!.text, '第一个邮箱的草稿');
      expect(
        (await state.storage.cached(
          state.scope,
          draftKey('account'),
        ))['bodyText'],
        '第一个邮箱的草稿',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'opening an existing address uses one contact and honors the chosen sending mailbox',
    (tester) async {
      final sent = <Json>[];
      final state = testState(
        withAccount: true,
        accountFixtures: [accountJson, secondAccount],
        conversationFixtures: [contact()],
        onSend: sent.add,
      );
      await show(tester, state);
      await tester.tap(find.byTooltip('新建对话'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('second@example.test').last);
      await tester.pumpAndSettle();
      final address = find.widgetWithText(TextField, '对方的邮箱地址');
      await tester.enterText(address, 'one@example.test,two@example.test');
      await tester.tap(find.text('开始对话'));
      await tester.pumpAndSettle();
      expect(find.text('请填写一位联系人的邮箱地址'), findsOneWidget);
      await tester.enterText(address, ' SENDER@EXAMPLE.TEST ');
      await tester.tap(find.text('开始对话'));
      await tester.pumpAndSettle();
      await tester.enterText(getInput(), '用选定邮箱继续');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, '发送'));
      await tester.pumpAndSettle();
      expect(sent.single['accountId'], 'second');
      expect(sent.single['to'], ['sender@example.test']);
      expect(state.conversations, hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'legacy ambiguous submission retains its exact request and blocks a fresh send',
    (tester) async {
      final sent = <Json>[];
      final storage = LegacyDraftStorage();
      final state = testState(
        storage: storage,
        withAccount: true,
        conversationFixtures: [
          contact(
            legacy: {
              'account': ['missing', 'ordinary', 'old-group'],
            },
          ),
        ],
        sendStatus: 'UNKNOWN',
        onSend: sent.add,
      );
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await storage.cache(state.scope, 'chat-draft:ordinary', {
        'accountId': 'account',
        'bodyText': '普通旧草稿',
      });
      final submitted = {
        'requestId': 'original-request',
        'accountId': 'account',
        'from': 'alice@example.test',
        'to': ['sender@example.test'],
        'cc': ['other@example.test'],
        'bodyText': '旧多人邮件',
        'subject': '旧主题',
      };
      await state.storage.cache(state.scope, 'chat-draft:old-group', {
        'accountId': 'account',
        'from': 'alice@example.test',
        'bodyText': '旧多人邮件',
        'subject': '旧主题',
        'status': 'UNKNOWN',
        'requestId': 'original-request',
        'submitted': submitted,
      });
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.pumpAndSettle();
      await tester.tap(find.text('测试发件人'));
      await tester.pumpAndSettle();
      expect(storage.reads, isEmpty);
      expect(storage.batches, [
        ['chat-draft:missing', 'chat-draft:ordinary', 'chat-draft:old-group'],
      ]);
      expect(tester.widget<TextField>(getInput()).enabled, isFalse);
      final saved = await state.storage.cached(
        state.scope,
        draftKey('account'),
      );
      expect(saved['requestId'], 'original-request');
      expect(saved['submitted'], submitted);
      expect(
        await state.storage.cached(state.scope, 'chat-draft:old-group'),
        isNull,
      );
      await tester.tap(find.text('查询发送状态'));
      await tester.pumpAndSettle();
      expect(sent, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );
}
