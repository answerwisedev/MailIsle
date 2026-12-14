import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/offline_outbox.dart';

import 'support/fakes.dart';

void main() {
  test(
    'Offline outbox persists, flushes queued mail with original requestId, and never auto-resends ambiguous results',
    () async {
      final storage = MemoryStorage();
      final sentRequestIds = <String>[];
      var sendMode = 'SENT';

      AppState buildState() => AppState(storage)
        ..authenticated = true
        ..ownerId = 'owner-1'
        ..api = ApiClient(
          'https://mail.example.test',
          client: MockClient((request) async {
            if (request.url.path.endsWith('/send')) {
              final body = jsonDecode(request.body) as Json;
              sentRequestIds.add(body['requestId'] as String);
              if (sendMode == 'SENT') {
                return jsonResponse({
                  'requestId': body['requestId'],
                  'status': 'SENT',
                  'sentCopySaved': false,
                });
              }
              if (sendMode == 'UNKNOWN') {
                return jsonResponse({
                  'requestId': body['requestId'],
                  'status': 'UNKNOWN',
                  'sentCopySaved': false,
                });
              }
              return http.Response('Gateway timeout', 504);
            }
            if (request.url.path.contains('/send/req-ambiguous')) {
              return jsonResponse({
                'requestId': 'req-ambiguous',
                'status': 'SENT',
                'sentCopySaved': false,
              });
            }
            return jsonResponse({});
          }),
        );

      final s1 = buildState();
      addTearDown(s1.dispose);
      await s1.enqueueOfflineMail(
        const OfflineOutboxItem(
          requestId: 'req-ok-1',
          accountId: 'acc-1',
          from: 'me@example.test',
          to: ['alice@example.test'],
          subject: 'Offline hello',
          bodyText: 'Sent while offline',
          createdAt: 1700000000000,
        ),
      );
      expect(s1.offlineOutbox, hasLength(1));

      // Reload into a fresh AppState sharing the same storage
      final s2 = buildState();
      addTearDown(s2.dispose);
      await s2.loadOfflineOutbox();
      expect(s2.offlineOutbox.single.requestId, 'req-ok-1');

      final flushed = await s2.flushOfflineOutbox();
      expect(flushed, 1);
      expect(sentRequestIds, ['req-ok-1']);
      expect(s2.offlineOutbox, isEmpty);

      // Ambiguous result must move to needsConfirmation and NEVER auto-retry
      sendMode = 'UNKNOWN';
      await s2.enqueueOfflineMail(
        const OfflineOutboxItem(
          requestId: 'req-ambiguous',
          accountId: 'acc-1',
          from: 'me@example.test',
          to: ['bob@example.test'],
          subject: 'Careful SMTP',
          bodyText: 'Do not double send',
          createdAt: 1700000001000,
        ),
      );
      await s2.flushOfflineOutbox();
      expect(
        s2.offlineOutbox.single.status,
        OfflineOutboxStatus.needsConfirmation,
      );
      expect(sentRequestIds, ['req-ok-1', 'req-ambiguous']);

      // Subsequent flush must NOT resend req-ambiguous!
      await s2.flushOfflineOutbox();
      expect(sentRequestIds, ['req-ok-1', 'req-ambiguous']);

      // Explicit status check resolves SENT safely
      final verified = await s2.verifyOutboxItemStatus('req-ambiguous');
      expect(verified, 'SENT');
      expect(s2.offlineOutbox, isEmpty);
    },
  );

  test(
    'Offline cached body opens and offline local search matches cached body text when server is unreachable',
    () async {
      final storage = MemoryStorage();
      final state = AppState(storage)
        ..authenticated = true
        ..ownerId = 'owner-1'
        ..accounts = [MailAccount.fromJson(accountJson)]
        ..messages = [MailSummary.fromJson(messageJson)]
        ..api = ApiClient(
          'https://mail.example.test',
          client: MockClient(
            (_) async => throw http.ClientException('offline'),
          ),
        );
      addTearDown(state.dispose);

      // Seed cached disk body for the message
      await storage.cache(state.scope, 'body:${state.messages.single.id}', {
        'summary': messageJson,
        'to': [
          {'name': 'Alice', 'email': 'alice@example.test'},
        ],
        'cc': [],
        'bodyText': 'Secret offline quarterly budget phrase 9941',
        'bodyHtml': null,
        'attachments': [],
        'contentVersion': 2,
      });

      final detail = await state.openMessage(state.messages.single);
      expect(detail.bodyText, contains('9941'));
      expect(state.offline, isTrue);

      final hits = await state.searchLocalMessages(query: '9941');
      expect(hits, hasLength(1));
      expect(hits.single.id, state.messages.single.id);

      final misses = await state.searchLocalMessages(query: 'nonexistent-xyz');
      expect(misses, isEmpty);
    },
  );
}
