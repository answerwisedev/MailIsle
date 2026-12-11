import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/chat_bubble.dart';
import 'package:mailisle/ui/chat_text.dart';

import 'support/fakes.dart';

const templateHtml = '''
<div>
  <p>通知</p>
  <div>
    <div>权限更新</div>
    <table>
      <tbody>
        <tr>
          <td>路径</td>
          <td>example/project</td>
        </tr>
        <tr>
          <td>角色</td>
          <td>维护者</td>
        </tr>
      </tbody>
    </table>
  </div>
</div>
''';
const cachedHtmlText = '''

  通知


     权限更新


          路径
          example/project


          角色
          维护者


''';

void main() {
  test(
    'cached HTML source whitespace becomes readable paragraphs and table rows',
    () {
      expect(
        chatBodyText(cachedHtmlText, templateHtml),
        '通知\n\n权限更新\n路径  example/project\n角色  维护者',
      );
    },
  );
  test('plain text keeps paragraphs and meaningful indentation while dropping empty padding', () {
    expect(
      chatBodyText('\r\n \t\r\n第一段\r\n\r\n\r\n第二段\r\n  code();\r\n\r\n', null),
      '第一段\n\n第二段\n  code();',
    );
    expect(chatBodyText('\n\u00a0\n\u200b\n', null), isEmpty);
  });
  test(
    'distinct plain MIME alternatives retain their own words and formatting',
    () {
      expect(
        chatBodyText('纯文本说明\n  保留缩进\n\n谢谢', '<p>HTML 版本另有内容</p>'),
        '纯文本说明\n  保留缩进\n\n谢谢',
      );
    },
  );
  test('HTML inline text entities explicit breaks and preformatted code survive conversion', () {
    expect(
      chatBodyText('', '<div>A<b>B</b>&nbsp;C<br>D<br><br>E</div>'),
      'AB C\nD\n\nE',
    );
    expect(
      chatBodyText('', '<p>代码</p><pre>  if (ready) {\n    send();\n  }</pre>'),
      '代码\n\n  if (ready) {\n    send();\n  }',
    );
  });

  test('body conversion is reused and hides preheader links', () {
    final mail = MailDetail.fromJson({
      ...incomingDetailJson,
      'bodyText': '隐藏预览\n正文',
      'bodyHtml':
          '<div hidden><a href="https://hidden.example">隐藏预览</a></div>'
          '<p><a href="https://visible.example">正文</a></p>',
    });
    final document = mailBodyDocument(mail);
    expect(document.text, '正文');
    expect(document.links, [
      ChatLink(0, 2, Uri.parse('https://visible.example')),
    ]);
    expect(mailBodyDocument(mail), same(document));

    final refreshed = MailDetail.fromJson({
      ...incomingDetailJson,
      'bodyText': '更新的正文',
    });
    expect(refreshed.summary.id, mail.summary.id);
    expect(mailBodyDocument(refreshed).text, '更新的正文');
  });

  Future<void> bubble(WidgetTester tester, String body, {String? html}) async {
    final detail = MailDetail.fromJson({
      ...incomingDetailJson,
      'bodyText': body,
      'bodyHtml': html,
    });
    final entry = ChatEntry.fromJson(incomingEntryJson);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 400,
              child: SingleChildScrollView(
                child: ChatBubble(
                  entry: entry,
                  future: Future.value(detail),
                  onOriginal: () {},
                  onRetry: () {},
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'HTML notification bubbles fit their content without source-sized blank areas',
    (tester) async {
      await bubble(tester, cachedHtmlText, html: templateHtml);
      expect(
        find.text('通知\n\n权限更新\n路径  example/project\n角色  维护者'),
        findsOneWidget,
      );
      expect(tester.getSize(find.byType(ChatBubble)).height, lessThan(280));
      expect(find.text('展开完整正文'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a body at the preview limit does not expand for multi-unit characters',
    (tester) async {
      final text = List.filled(1600, '🙂').join();
      await bubble(tester, text);
      expect(find.text(text), findsOneWidget);
      expect(find.text('展开完整正文'), findsNothing);
    },
  );

  testWidgets(
    'expanding quotes restores their words without restoring padded empty lines',
    (tester) async {
      final padding = List.filled(40, '\n').join();
      await bubble(tester, '$padding回复正文\n\n$padding  > 引用正文$padding');
      expect(find.text('回复正文'), findsOneWidget);
      expect(tester.getSize(find.byType(ChatBubble)).height, lessThan(240));
      await tester.tap(find.text('展开完整正文'));
      await tester.pumpAndSettle();
      expect(find.text('回复正文\n\n  > 引用正文'), findsOneWidget);
      expect(tester.getSize(find.byType(ChatBubble)).height, lessThan(320));
      expect(tester.takeException(), isNull);
    },
  );
}
