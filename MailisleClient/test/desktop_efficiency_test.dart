import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/mail_media.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/platform/desktop_clipboard.dart';
import 'package:mailisle/platform/desktop_file_drop.dart';
import 'package:mailisle/platform/desktop_keyboard.dart';
import 'package:mailisle/ui/compose_dialog.dart';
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
      await state.setSingleKeyShortcuts(true);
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
      await state.setSingleKeyShortcuts(true);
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
      await state.setSingleKeyShortcuts(true);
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

  testWidgets(
    'MailShell supports Pin (P), Snooze (B), AI Summary, and AI Reply Draft',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final calls = <String>[];
      final state = testState(
        withAccount: true,
        onInboxList: (_) async => jsonResponse({
          'messages': [
            {...messageJson, 'id': 'msg-1', 'subject': '普通邮件一'},
            {...messageJson, 'id': 'msg-2', 'subject': '重要待办二'},
          ],
          'failures': [],
        }),
        onInboxMessage: (_) async => jsonResponse(incomingDetailJson),
        onMailAction: (request) async {
          calls.add('${request.method} ${request.url.path}');
          if (request.url.path.endsWith('/ai/summarize')) {
            return jsonResponse({
              'summary': '确认下周三产品评审会议。',
              'keyPoints': ['时间：下周三 14:00'],
              'actionItems': ['准备 Demo 演示'],
              'provider': 'ai-gateway',
              'cached': false,
            });
          }
          if (request.url.path.endsWith('/ai/reply-draft')) {
            return jsonResponse({
              'draftText': '收到，下周三 14:00 准时参加并演示 Demo。',
              'provider': 'ai-gateway',
            });
          }
          return jsonResponse(true);
        },
      );
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await state.setSingleKeyShortcuts(true);
      await state.loadInbox();

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: const MaterialApp(home: MailShell()),
        ),
      );
      await tester.pumpAndSettle();

      // Open second message, pin it with P -> floats to top
      await tester.tap(find.text('重要待办二'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await tester.pumpAndSettle();
      expect(calls, contains('PATCH /api/v1/messages/msg-2/pin'));
      expect(state.isMessagePinned('msg-2'), isTrue);
      expect(
        tester.getTopLeft(find.text('重要待办二')).dy,
        lessThan(tester.getTopLeft(find.text('普通邮件一')).dy),
      );

      // AI Summary button on MessageReader
      await tester.tap(find.byTooltip('AI 一键摘要'));
      await tester.pumpAndSettle();
      expect(calls, contains('POST /api/v1/ai/summarize'));
      expect(find.text('确认下周三产品评审会议。'), findsOneWidget);
      expect(find.text('准备 Demo 演示'), findsOneWidget);

      // AI Reply Draft populates Quick Reply box (let Pin SnackBar dismiss first)
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('AI 帮我拟回复'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('礼貌确认收到并配合'));
      await tester.pumpAndSettle();
      expect(calls, contains('POST /api/v1/ai/reply-draft'));
      expect(find.text('收到，下周三 14:00 准时参加并演示 Demo。'), findsOneWidget);

      // Snooze msg-2 via B shortcut -> hides from Inbox and shows Snoozed chip
      await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
      await tester.pumpAndSettle();
      await tester.tap(find.text('3 小时后'));
      await tester.pumpAndSettle();
      expect(calls, contains('PATCH /api/v1/messages/msg-2/snooze'));
      expect(state.activeSnoozedCount, 1);
      expect(find.text('稍后提醒 (1)'), findsOneWidget);
    },
  );

  testWidgets(
    'Single-key shortcuts default off to prevent Windows double-click compose popup, and guard synthetic Ctrl+C even when enabled',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() {
        debugNativeControlOrMetaOverride = null;
        debugNativeAltOverride = null;
      });

      final state = testState(
        withAccount: true,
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

      // 1. Default state: single-key shortcuts are OFF, so bare 'C' never opens Compose
      expect(state.singleKeyShortcuts, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.pumpAndSettle();
      expect(find.byType(ComposeDialog), findsNothing);

      // ArrowDown still works out of the box when single-key shortcuts are OFF
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(state.selectedMessageId, 'opaque-id');

      // Ctrl+N still opens Compose out of the box
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.byType(ComposeDialog), findsOneWidget);
      await tester.tap(find.byTooltip('保存草稿并关闭'));
      await tester.pumpAndSettle();
      expect(find.byType(ComposeDialog), findsNothing);

      // 2. Enable single-key shortcuts via the Keyboard Shortcuts dialog switch
      await tester.tap(find.byIcon(Icons.keyboard_alt_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();
      expect(state.singleKeyShortcuts, isTrue);
      await tester.tap(find.text('知道了'));
      await tester.pumpAndSettle();

      // 3. Double-clicking an email list item followed by synthetic keyC (as
      //    injected by Windows text-capture tools sending Ctrl+C) must NOT open Compose
      final rowCenter = tester.getCenter(find.text('跨平台邮件测试').first);
      await tester.tapAt(rowCenter);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tapAt(rowCenter);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.pumpAndSettle();
      expect(find.byType(ComposeDialog), findsNothing);

      // 4. Even outside the post-double-click window, native Win32 Ctrl state
      //    blocks bare 'C' from opening Compose
      await tester.pump(const Duration(milliseconds: 800));
      debugNativeControlOrMetaOverride = true;
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.pumpAndSettle();
      expect(find.byType(ComposeDialog), findsNothing);
      debugNativeControlOrMetaOverride = null;

      // 5. Control-character & non-ASCII IME helper checks
      expect(isDisallowedSingleKeyCharacter('\x03'), isTrue);
      expect(isDisallowedSingleKeyCharacter('的'), isTrue);
      expect(isDisallowedSingleKeyCharacter('c'), isFalse);
      expect(isDisallowedSingleKeyCharacter(null), isFalse);
    },
  );

  testWidgets(
    'Desktop sidebar exposes quick views & tools, and ComposeDialog pastes clipboard screenshot attachments',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() {
        debugReadClipboardAttachmentsOverride = null;
        debugHasNativeClipboardMediaOverride = null;
      });

      final state = testState(withAccount: true);
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await state.loadInbox();

      debugReadClipboardAttachmentsOverride = () async => [
        (name: 'screenshot-test.png', bytes: Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10])),
      ];
      debugHasNativeClipboardMediaOverride = true;

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: const MaterialApp(home: MailShell()),
        ),
      );
      await tester.pumpAndSettle();

      // Sidebar exposes quick views and previously hidden tools
      expect(find.text('星标邮件'), findsOneWidget);
      expect(find.text('已发送'), findsOneWidget);
      expect(find.text('草稿箱'), findsOneWidget);
      expect(find.text('标签 / 规则 / 模板'), findsOneWidget);
      expect(find.text('AI / MCP 接入'), findsOneWidget);

      // Open Compose and paste clipboard screenshot via button
      await tester.tap(find.text('写邮件'));
      await tester.pumpAndSettle();
      expect(find.byType(ComposeDialog), findsOneWidget);
      await tester.tap(find.text('粘贴截图'));
      await tester.pumpAndSettle();
      expect(find.textContaining('screenshot-test.png'), findsOneWidget);
    },
  );

  test(
    'Offline search supports quotes, negation, date bounds, filename, and attachmentKind detects DOCX/XLSX',
    () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      final recentAt = now - const Duration(days: 2).inMilliseconds;
      final oldAt = now - const Duration(days: 45).inMilliseconds;
      final state = testState(
        withAccount: true,
        onInboxList: (_) async => jsonResponse({
          'messages': [
            {
              ...messageJson,
              'id': 's1',
              'subject': 'Q2 Quarterly Invoice',
              'from': {'name': 'Stripe Billing', 'email': 'billing@stripe.com'},
              'receivedAt': recentAt,
              'attachmentNames': ['invoice-2026.pdf'],
              'snippet': 'Your quarterly invoice is attached.',
            },
            {
              ...messageJson,
              'id': 's2',
              'subject': 'Weekly Digest Promo',
              'from': {'name': 'No Reply', 'email': 'noreply@promo.test'},
              'receivedAt': oldAt,
              'attachmentNames': ['banner.png'],
              'snippet': 'Special offer inside.',
            },
          ],
          'failures': [],
        }),
      );
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await state.loadInbox();

      final hits = await state.searchOfflineCachedMessages(
        query: '"quarterly invoice" filename:pdf newer_than:7d -from:noreply',
      );
      expect(hits.map((m) => m.id).toList(), ['s1']);

      final oldHits = await state.searchOfflineCachedMessages(
        query: 'older_than:30d -filename:pdf',
      );
      expect(oldHits.map((m) => m.id).toList(), ['s2']);

      expect(
        attachmentKind(
          const MailAttachment(
            '1',
            'report.docx',
            'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
            1024,
            inline: false,
          ),
        ),
        AttachmentKind.document,
      );
      expect(
        attachmentKind(
          const MailAttachment(
            '2',
            'budget.xlsx',
            'application/octet-stream',
            2048,
            inline: false,
          ),
        ),
        AttachmentKind.document,
      );
    },
  );

  test('mentionsForgottenAttachment catches missing files and ignores quoted replies', () {
    expect(mentionsForgottenAttachment('合同', '请查收附件中的PDF。', false), isTrue);
    expect(
      mentionsForgottenAttachment('Report', 'Please find attached the deck.', false),
      isTrue,
    );
    expect(mentionsForgottenAttachment('合同', '请查收附件。', true), isFalse);
    expect(
      mentionsForgottenAttachment(
        'Re: Sync',
        '好的，准时参加。\n\n—— 原始邮件 ——\n> 请看附件材料',
        false,
      ),
      isFalse,
    );
  });

  testWidgets(
    'MailShell Command Palette (Ctrl+K), Smart Views, Compose file drop, Markdown toolbar, and forgotten-attachment guard work',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final state = testState(
        withAccount: true,
        onMailAction: (request) async {
          if (request.url.path.endsWith('/saved-searches')) {
            return jsonResponse([
              {
                'id': 'sv-1',
                'name': '近30天PDF',
                'query': 'filename:pdf newer_than:30d',
                'icon': 'attachment',
                'createdAt': 1000,
              },
            ]);
          }
          return jsonResponse(true);
        },
      );
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      await state.loadInbox();
      await state.loadSavedSearches();

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: const MaterialApp(home: MailShell()),
        ),
      );
      await tester.pumpAndSettle();

      // Sidebar displays synced Smart Views
      expect(find.text('智能视图'), findsOneWidget);
      expect(find.text('近30天PDF'), findsOneWidget);

      // Open Command Palette via button and filter for Smart View
      await tester.tap(find.byTooltip('命令面板 (⌘/Ctrl+K)'));
      await tester.pumpAndSettle();
      expect(find.text('MailIsle 命令面板'), findsOneWidget);
      await tester.enterText(
        find.byWidgetPredicate(
          (w) =>
              w is TextField &&
              w.decoration?.hintText?.contains('输入命令') == true,
        ),
        'PDF',
      );
      await tester.pumpAndSettle();
      expect(find.text('filename:pdf newer_than:30d'), findsOneWidget);

      // Close Command Palette & open Compose
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.tap(find.text('写邮件'));
      await tester.pumpAndSettle();
      expect(find.byType(ComposeDialog), findsOneWidget);

      // Fill recipient and mention attachment without attaching -> guard triggers
      await tester.enterText(
        find.widgetWithText(TextFormField, '收件人'),
        'bob@example.com',
      );
      await tester.enterText(
        find.byWidgetPredicate(
          (w) =>
              w is TextField &&
              w.decoration?.hintText?.contains('写下你的消息') == true,
        ),
        '请查收附件中的最新方案。',
      );
      await tester.tap(find.text('发送邮件'));
      await tester.pumpAndSettle();
      expect(find.text('似乎忘记添加附件？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // Verify external-domain banner appeared for example.com recipient
      expect(find.textContaining('外部域名收件人'), findsOneWidget);

      // Simulate native file drag-and-drop -> attaches file cleanly
      debugSimulateDesktopFileDrop([
        (name: 'proposal.pdf', bytes: Uint8List.fromList([0x25, 0x50, 0x44, 0x46])),
      ]);
      await tester.pumpAndSettle();
      expect(find.textContaining('proposal.pdf'), findsOneWidget);

      // Enable Rich Formatting -> Markdown toolbar & live HTML Preview toggle appear
      await tester.ensureVisible(find.text('富文本排版'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('富文本排版'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('粗体 (**文字**)'), findsOneWidget);
      await tester.ensureVisible(find.text('预览排版'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('预览排版'));
      await tester.pumpAndSettle();
      expect(find.text('返回编辑'), findsOneWidget);

      // Ctrl+Enter triggers send confirmation dialog from ComposeDialog
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.text('发送这封邮件？'), findsOneWidget);
      await tester.tap(find.text('继续编辑'));
      await tester.pumpAndSettle();

      // Schedule Send dialog displays timezone badge and Next Monday / Custom presets
      await tester.ensureVisible(find.text('定时发送'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('定时发送'));
      await tester.pumpAndSettle();
      expect(find.textContaining('UTC'), findsWidgets);
      expect(find.text('下周一 09:00'), findsOneWidget);
      expect(find.text('自定义日期与时间…'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    },
  );

  test(
    'detectExternalRecipients flags external work domains, ignores freemail, and extractSlashTemplateQuery parses trailing /',
    () {
      final ext = detectExternalRecipients(
        'alice@acme.com',
        ['bob@acme.com', 'partner@other.io', 'vendor@cloud.dev'],
      );
      expect(ext.count, 2);
      expect(ext.domains, ['other.io', 'cloud.dev']);

      expect(
        detectExternalRecipients('me@gmail.com', ['friend@qq.com']).count,
        0,
      );
      expect(extractSlashTemplateQuery('/inv'), 'inv');
      expect(extractSlashTemplateQuery('Hi Bob,\n/thanks'), 'thanks');
      expect(extractSlashTemplateQuery('https://mailisle.com/docs'), isNull);
    },
  );

  testWidgets(
    'Sidebar right-click menus support Mark All Read, New Folder, and Delete Custom Folder',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final state = testState(
        withAccount: true,
        onFolderList: (_) async => jsonResponse([
          {'path': 'INBOX', 'name': '收件箱', 'role': 'inbox', 'inTrash': false},
          {'path': 'Archive', 'name': '归档', 'role': 'archive', 'inTrash': false},
          {'path': 'Projects', 'name': '项目资料', 'role': null, 'inTrash': false},
          {'path': 'Trash', 'name': '垃圾箱', 'role': 'trash', 'inTrash': true},
        ]),
        onMailAction: (request) async {
          if (request.url.path.endsWith('/conversations/seen')) {
            return jsonResponse({'marked': 1, 'remaining': 0, 'failures': []});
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

      // 1. Right-click Unified Inbox -> shows Mark All Read & Refresh
      final unifiedTile = find.text('统一收件箱').first;
      await tester.tapAt(
        tester.getCenter(unifiedTile),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      expect(find.text('一键全部已读'), findsOneWidget);
      expect(find.text('刷新收件箱'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      // 2. Select mailbox so folders load, then right-click Mailbox row -> New Folder
      final mailboxTile = find
          .descendant(
            of: find.byType(ListTile),
            matching: find.text(state.accounts.first.name),
          )
          .first;
      await tester.tap(mailboxTile);
      await tester.pumpAndSettle();
      await tester.tapAt(
        tester.getCenter(mailboxTile),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      expect(find.text('此邮箱一键已读'), findsOneWidget);
      expect(find.text('新建文件夹…'), findsOneWidget);
      expect(find.text('编辑邮箱设置…'), findsOneWidget);
      await tester.tap(find.text('新建文件夹…'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.hintText == '输入文件夹名称',
        ),
        'Invoices',
      );
      await tester.tap(find.text('创建'));
      await tester.pumpAndSettle();
      expect(
        state.folders.any((f) => f['name'] == 'Invoices'),
        isTrue,
      );

      // 3. Right-click custom folder '项目资料' -> Delete Folder removes it
      final customFolder = find.text('项目资料');
      await tester.ensureVisible(customFolder);
      await tester.pumpAndSettle();
      expect(customFolder, findsOneWidget);
      await tester.tapAt(
        tester.getCenter(customFolder),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      expect(find.text('此文件夹一键已读'), findsOneWidget);
      expect(find.text('删除文件夹…'), findsOneWidget);
      await tester.tap(find.text('删除文件夹…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(
        state.folders.any((f) => f['path'] == 'Projects'),
        isFalse,
      );

      // 4. Right-click Trash folder -> exposes Empty Trash (and not Delete Folder)
      final trashFolder = find.text('垃圾箱');
      await tester.ensureVisible(trashFolder);
      await tester.pumpAndSettle();
      expect(trashFolder, findsOneWidget);
      await tester.tapAt(
        tester.getCenter(trashFolder),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      expect(find.text('清空垃圾箱…'), findsOneWidget);
      expect(find.text('删除文件夹…'), findsNothing);
    },
  );
}
