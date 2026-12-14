import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/ui/hub_dialogs.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

void main() {
  testWidgets('Attachments Hub lists attachments and filters by type', (
    tester,
  ) async {
    String? requestedType;
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient((request) async {
          if (request.url.path.endsWith('/attachments')) {
            requestedType = request.url.queryParameters['type'];
            return jsonResponse({
              'items': [
                {
                  'messageId': 'm-1',
                  'downloadMessageId': 'm-1',
                  'accountId': 'a-1',
                  'accountName': 'Work',
                  'subject': 'Q4 Report',
                  'from': {'name': 'Alice', 'email': 'alice@example.test'},
                  'receivedAt': 1700000000000,
                  'part': '1',
                  'name': 'Q4-Summary.pdf',
                  'contentType': 'application/pdf',
                  'size': 204800,
                  'category': 'pdf',
                  'needsDetail': false,
                },
              ],
              'total': 1,
              'hasMore': false,
              'counts': {'all': 1, 'pdf': 1, 'image': 0},
            });
          }
          return jsonResponse({});
        }),
      );
    addTearDown(state.dispose);

    String? openedId;
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () => showAttachmentsHubDialog(
                  context,
                  onOpenMessage: (id) async => openedId = id,
                ),
                child: const Text('Open Hub'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open Hub'));
    await tester.pumpAndSettle();

    expect(find.text('附件中心'), findsOneWidget);
    expect(find.text('Q4-Summary.pdf'), findsOneWidget);
    expect(requestedType, 'all');

    await tester.tap(find.text('PDF (1)'));
    await tester.pumpAndSettle();
    expect(requestedType, 'pdf');

    await tester.tap(find.byTooltip('打开原邮件'));
    await tester.pumpAndSettle();
    expect(openedId, 'm-1');
  });

  testWidgets('Subscriptions Hub renders newsletters and triggers 1-click unsubscribe', (
    tester,
  ) async {
    var unsubscribed = false;
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient((request) async {
          if (request.url.path.endsWith('/subscriptions')) {
            return jsonResponse({
              'items': [
                {
                  'senderEmail': 'newsletter@tech.example',
                  'senderName': 'Tech Weekly',
                  'domain': 'tech.example',
                  'messageCount': 5,
                  'unreadCount': 2,
                  'latestReceivedAt': 1700000000000,
                  'latestSubject': 'Issue #42',
                  'sampleMessageId': 'n-1',
                  'canUnsubscribe': true,
                  'oneClickUnsubscribe': true,
                  'unsubscribeUrl': 'https://tech.example/unsub',
                  'accountIds': ['a-1'],
                },
              ],
              'totalSenders': 1,
              'totalMessages': 5,
            });
          }
          if (request.url.path.endsWith('/subscriptions/unsubscribe')) {
            unsubscribed = true;
            return jsonResponse({
              'status': 'UNSUBSCRIBED',
              'message': '已通过 RFC 8058 一键退订',
            });
          }
          return jsonResponse({});
        }),
      );
    addTearDown(state.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () => showSubscriptionsHubDialog(context),
                child: const Text('Open Subs'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open Subs'));
    await tester.pumpAndSettle();

    expect(find.text('订阅管理中心'), findsOneWidget);
    expect(find.text('Tech Weekly'), findsOneWidget);
    expect(find.text('一键退订'), findsOneWidget);

    await tester.tap(find.text('一键退订'));
    await tester.pumpAndSettle();
    expect(unsubscribed, isTrue);
    expect(find.text('已通过 RFC 8058 一键退订'), findsOneWidget);
  });
}
