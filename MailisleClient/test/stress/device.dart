import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/models.dart';

import '../support/fakes.dart';

void main() {
  test(
    'Flutter follows Web moves and invalidates the Web trash snapshot',
    () async {
      final env = Platform.environment;
      File marker(String name) => File('${env['STRESS_DIR']!}/$name');
      Future<void> wait(String name) async {
        for (var i = 0; i < 2400; i++) {
          if (await marker(name).exists()) return;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        fail('Timed out waiting for $name');
      }

      final url = 'http://127.0.0.1:${env['STRESS_PORT']!}';
      final api = ApiClient(url);
      final login = await api.request(
        'POST',
        '/auth/login',
        body: {'username': 'tester', 'password': env['STRESS_AUTH']},
      ) as Json;
      api.token = login['token'] as String;
      final accounts = await api.request('GET', '/accounts') as List;
      final state = AppState(MemoryStorage())
        ..serverUrl = url
        ..ownerId = login['owner']['id'] as String
        ..api = api
        ..authenticated = true
        ..accounts = accounts.cast<Json>().map(MailAccount.fromJson).toList();
      addTearDown(state.dispose);
      final account = state.accounts.single.id;
      await state.selectMailbox(account);
      await state.loadConversations();
      expect(state.unreadCountForAccount(account), 1100);
      final before = (await state.waitForChanges(null))!;
      await marker('ready').create();
      final event = (await state.waitForChanges(before.revision))!;
      await wait('archived');
      expect(state.applyConversationChanges(event.delta), isTrue);
      expect(state.unreadCountForAccount(account), 1050);
      // A stale Flutter selection must never trash a different UID after Web moved the page.
      final stale = await state.batchMailAction(state.messages, 'TRASH');
      expect(stale.succeeded, isEmpty);
      expect(stale.failed, hasLength(50));
      await state.loadInbox(cached: true, force: true);
      expect(state.messages, hasLength(50));
      final trashed = state.messages.map((m) => m.subject).toList();
      final moved = await state.batchMailAction(state.messages, 'TRASH');
      expect(moved.succeeded, hasLength(50));
      await marker('trashed').create();
      await wait('previewed');
      await state.loadInbox(cached: true, force: true);
      trashed.add(state.messages.first.subject);
      await marker('trash-subjects').writeAsString(trashed.join('\n'));
      await state.trashMessage(state.messages.first);
      await state.selectMailbox(account, 'Trash');
      expect((await state.trashPreview(account))['count'], 51);
      final revision = (await state.waitForChanges(null))!.revision;
      await marker('extra').create();
      await wait('emptied');
      final deletion = (await state.waitForChanges(revision))!;
      expect(deletion.revision, greaterThan(revision));
      if (!state.applyConversationChanges(deletion.delta)) {
        await state.loadConversations();
      }
      await state.loadInbox(force: true);
      expect(state.messages, isEmpty);
      expect(state.unreadCountForAccount(account), 999);
      await marker('confirmed').create();
      await wait('done');
      await state.selectMailbox(account, 'Archive');
      expect(state.messages, hasLength(50));
      await state.loadConversations();
      expect(state.unreadCountForAccount(account), 999);

      await state.selectMailbox(account);
      await state.loadInbox(cached: true, force: true);
      final target = state.messages.first;
      await marker('target').writeAsString(target.id);
      await marker('selected').create();
      await wait('race');
      final at = int.parse(await marker('start').readAsString());
      await Future<void>.delayed(
        Duration(milliseconds: at - DateTime.now().millisecondsSinceEpoch),
      );
      final raced = await state.batchMailAction([target], 'ARCHIVE');
      expect(raced.succeeded.length + raced.failed.length, 1);
      await marker('successes')
          .writeAsString(raced.succeeded.length.toString());
      await marker('finished').create();
      final checkpoint = (await state.waitForChanges(null))!.revision;
      await marker('flutter-paused').create();
      await wait('offline');
      await expectLater(
        state.waitForChanges(checkpoint),
        throwsA(isA<ApiFailure>()),
      );
      await marker('flutter-offline').create();
      await wait('reconnect');
      final reconnect = (await state.waitForChanges(checkpoint))!;
      expect(reconnect.revision, greaterThan(checkpoint));
      expect(reconnect.delta, isNull);
      await wait('web-online');
      await marker('fail-conversations').create();
      await expectLater(
        state.refreshChangedConversations(reconnect.delta),
        throwsA(isA<ApiFailure>()),
      );
      final replay = (await state.waitForChanges(checkpoint))!;
      expect(replay.revision, greaterThanOrEqualTo(reconnect.revision));
      await state.refreshChangedConversations(replay.delta);
      await marker('fail-messages').create();
      await expectLater(
        state.refreshChangedInbox(),
        throwsA(isA<ApiFailure>()),
      );
      await state.refreshChangedInbox();
      expect(state.unreadCountForAccount(account), 1618);
      final uncertain = state.messages.first;
      await marker('uncertain-id').writeAsString(uncertain.id);
      await marker('lose-batch-ack').create();
      await expectLater(
        state.batchMailAction([uncertain], 'ARCHIVE'),
        throwsA(isA<ApiFailure>()),
      );
      await marker('ack-lost').create();
      final recovery = (await state.waitForChanges(reconnect.revision))!;
      if (!state.applyConversationChanges(recovery.delta)) {
        await state.loadConversations();
      }
      await state.loadInbox(cached: true, force: true);
      expect(state.messages.any((m) => m.id == uncertain.id), isFalse);
      expect(state.unreadCountForAccount(account), 1617);
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
