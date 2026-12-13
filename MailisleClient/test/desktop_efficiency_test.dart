import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mailisle/ui/desktop_efficiency.dart';
import 'package:mailisle/ui/mail_shell.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

void main() {
  testWidgets(
    'MailShell shows hover quick actions, right-click context menu, and resizable split handles',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final calls = <String>[];
      final state = testState(
        withAccount: true,
        onMailAction: (request) async {
          calls.add('${request.method} ${request.url.path}');
          return jsonResponse(true);
        },
      );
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

      // 1. Hover over the mail row -> quick action buttons appear
      final rowFinder = find.text('跨平台邮件测试');
      expect(rowFinder, findsOneWidget);
      final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await pointer.addPointer(location: Offset.zero);
      addTearDown(pointer.removePointer);
      await pointer.moveTo(tester.getCenter(rowFinder));
      await tester.pumpAndSettle();

      final starBtn = find.byTooltip('添加星标 (S)');
      expect(starBtn, findsOneWidget);
      expect(find.byTooltip('归档 (E)'), findsOneWidget);
      await tester.tap(starBtn);
      await tester.pumpAndSettle();
      expect(calls, contains('PATCH /api/v1/messages/opaque-id/starred'));
      expect(state.messages.first.starred, isTrue);

      // 2. Right-click opens full context menu
      await tester.tapAt(
        tester.getCenter(rowFinder),
        buttons: kSecondaryButton,
      );
      await tester.pumpAndSettle();
      expect(find.text('回复全部'), findsOneWidget);
      expect(find.text('移动到文件夹…'), findsOneWidget);
      expect(find.text('设置标签…'), findsOneWidget);
      expect(find.text('移入垃圾箱'), findsOneWidget);
      // Dismiss context menu
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      // 3. Drag SplitPaneHandle to resize sidebar & list pane
      final handles = find.byType(SplitPaneHandle);
      expect(handles, findsNWidgets(2));
      final beforeSidebar = tester.getTopLeft(handles.first).dx;
      await tester.drag(handles.first, const Offset(80, 0));
      await tester.pumpAndSettle();
      final afterSidebar = tester.getTopLeft(handles.first).dx;
      expect(afterSidebar, greaterThan(beforeSidebar + 20));
    },
  );

  testWidgets(
    'MailShell supports J/S/T/? keyboard shortcuts without firing while typing in search',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final calls = <String>[];
      final state = testState(
        withAccount: true,
        onInboxMessage: (_) async => jsonResponse(incomingDetailJson),
        onMailAction: (request) async {
          calls.add('${request.method} ${request.url.path}');
          if (request.url.path.endsWith('/translate')) {
            final body = jsonDecode(request.body) as Map<String, dynamic>;
            return jsonResponse({
              'translatedSubject': 'Cross-Platform Mail Test',
              'translatedText': 'Translated chat message',
              'detectedSourceLang': 'zh',
              'targetLang': body['targetLang'] ?? 'en',
              'provider': 'gateway',
              'truncated': false,
            });
          }
          return jsonResponse(true);
        },
      );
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

      // Press J to select & open first email
      await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
      await tester.pumpAndSettle();
      expect(state.selectedMessageId, 'opaque-id');

      // Press S to toggle star
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.pumpAndSettle();
      expect(calls, contains('PATCH /api/v1/messages/opaque-id/starred'));
      expect(state.messages.first.starred, isTrue);

      // Press T to trigger in-place translation on open MessageReader
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pumpAndSettle();
      expect(calls, contains('POST /api/v1/translate'));
      expect(find.text('Cross-Platform Mail Test'), findsOneWidget);

      // Focus search input and verify typing 's' does NOT toggle star again
      await tester.tap(find.byType(TextField).first);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.pumpAndSettle();
      expect(
        calls.where((c) => c.endsWith('/starred')).length,
        1,
      );

      // Escape unfocuses search, then top-bar keyboard icon opens shortcuts sheet
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.keyboard_alt_outlined));
      await tester.pumpAndSettle();
      expect(find.text('键盘快捷键'), findsOneWidget);
      expect(find.text('归档当前邮件（可撤销）'), findsOneWidget);
    },
  );

  testWidgets(
    'MailShell displays snippet preview, sidebar unread badges, compact toggle, and reader font scale',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final state = testState(
        withAccount: true,
        onInboxList: (_) async => jsonResponse({
          'messages': [
            {
              ...messageJson,
              'unread': true,
              'snippet': '这是来自服务端的两行邮件摘要预览，用于快速浏览内容。',
            },
          ],
          'failures': [],
        }),
        onInboxMessage: (_) async => jsonResponse(incomingDetailJson),
      );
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

      // 1. Snippet preview is shown in list row
      expect(
        find.text('这是来自服务端的两行邮件摘要预览，用于快速浏览内容。'),
        findsOneWidget,
      );

      // 2. Sidebar unread badge shows '1' for Unified Inbox and account
      expect(find.text('1'), findsAtLeastNWidgets(2));

      // 3. Toggle compact list density and verify state persists
      expect(state.compactList, isFalse);
      await tester.tap(find.byTooltip('切换为紧凑视图'));
      await tester.pumpAndSettle();
      expect(state.compactList, isTrue);
      expect(find.byTooltip('切换为舒适视图'), findsOneWidget);

      // 4. Open email and adjust reader font scale to Large (115%)
      await tester.tap(find.text('跨平台邮件测试'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('调整阅读字号'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('大 (115%)'));
      await tester.pumpAndSettle();
      expect(state.readerFontScale, closeTo(1.15, 0.001));
    },
  );
}
