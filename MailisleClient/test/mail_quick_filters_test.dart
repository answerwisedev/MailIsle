import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mailisle/ui/mail_shell.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

void main() {
  testWidgets('mail view combines text, unread, and starred filters', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final state = testState(
      withAccount: true,
      onInboxList: (_) async => jsonResponse({
        'messages': [
          {...messageJson, 'id': 'unread', 'subject': '普通未读'},
          {
            ...messageJson,
            'id': 'starred',
            'subject': '已读收藏',
            'unread': false,
            'starred': true,
          },
          {
            ...messageJson,
            'id': 'both',
            'subject': '未读且收藏',
            'starred': true,
            'to': [
              {'name': '项目协调', 'email': 'team@example.test'},
            ],
          },
        ],
        'failures': [],
      }),
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await state.loadInbox();
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: const MaterialApp(home: MailShell()),
      ),
    );

    await tester.tap(find.widgetWithText(FilterChip, '仅收藏'));
    await tester.pumpAndSettle();
    expect(find.text('普通未读'), findsNothing);
    expect(find.text('已读收藏'), findsOneWidget);
    expect(find.text('未读且收藏'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilterChip, '仅未读'));
    await tester.pumpAndSettle();
    expect(find.text('已读收藏'), findsNothing);
    expect(find.text('未读且收藏'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'TEAM@EXAMPLE.TEST');
    await tester.pumpAndSettle();
    expect(find.text('未读且收藏'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'missing@example.test');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的邮件'), findsOneWidget);
    await tester.tap(find.text('清除筛选'));
    await tester.pumpAndSettle();
    expect(find.text('普通未读'), findsOneWidget);
    expect(find.text('已读收藏'), findsOneWidget);
    expect(find.text('未读且收藏'), findsOneWidget);
  });
}
