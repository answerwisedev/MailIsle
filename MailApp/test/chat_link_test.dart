import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/chat_bubble.dart';
import 'package:mailisle/ui/chat_link_text.dart';
import 'package:mailisle/ui/chat_text.dart';

import 'support/fakes.dart';

void main() {
  test('HTML link labels preserve their own URLs across whitespace and repeated labels', () {
    final document = chatBodyDocument('', '''
      <p>开始 😀 <a href="https://one.example/view?a=1&amp;b=2">查看<strong>详情</strong></a></p>
      <p>其他文字 <a href="https://two.example/view">查看详情</a></p>
    ''');
    expect(document.links, hasLength(2));
    expect(
      document.links.map((l) => document.text.substring(l.start, l.end)),
      everyElement('查看详情'),
    );
    expect(
      document.links.first.uri.toString(),
      'https://one.example/view?a=1&b=2',
    );
    expect(document.links.last.uri.host, 'two.example');
    expect(document.text, '开始 😀 查看详情\n\n其他文字 查看详情');
  });
  test(
    'plain URLs recognise punctuation, balanced parentheses and www addresses',
    () {
      final document = chatBodyDocument(
        '参见（https://example.test/a_(b)）。\n'
        'WWW.example.test/docs, mailto:hello@example.test\n'
        'https://example.test/report_(v2)).',
        null,
      );
      expect(document.links.map((l) => l.uri.toString()), [
        'https://example.test/a_(b)',
        'https://www.example.test/docs',
        'mailto:hello@example.test',
        'https://example.test/report_(v2)',
      ]);
    },
  );
  test('HTML destinations take precedence over a URL-shaped label and hidden links are ignored', () {
    final document = chatBodyDocument(
      '',
      '''<a href="https://actual.example/destination">https://label.example</a>
      <div style="display:none"><a href="https://hidden.example">隐藏链接</a></div>''',
    );
    expect(document.links, hasLength(1));
    expect(document.links.single.uri.host, 'actual.example');
    expect(document.text, 'https://label.example');
  });
  test('preview links match full-body links across every cutoff', () {
    final document = chatBodyDocument('', '''
      <p>见 https://one.test/a_(b)). 再看
      <a href="https://actual.test">https://label.test/long-label</a>，
      以及 www.other.test/path。</p>
    ''');
    for (var end = 0; end <= document.text.length; end++) {
      expect(
        document.linksThrough(end),
        document.links.where((l) => l.end <= end),
      );
    }
  });
  test('unsafe protocols, embedded credentials and control characters are not actionable', () {
    for (final value in [
      'javascript:alert(1)',
      'file:///tmp/test',
      'data:text/html,x',
      '//example.test',
      'https://user:secret@example.test',
      'https://example.test/%0aInjected',
      'mailto:invalid',
    ]) {
      expect(mailLinkUri(value), isNull, reason: value);
    }
    final document = chatBodyDocument(
      '',
      '<a href="javascript:alert(1)">文字保留</a>',
    );
    expect(document.text, '文字保留');
    expect(document.links, isEmpty);
  });
  test('links in preformatted text and many rows retain valid offsets', () {
    final code = chatBodyDocument(
      '',
      '<pre>  read <a href="https://example.test/code">docs</a>\n  next();</pre>',
    );
    expect(code.text, '  read docs\n  next();');
    expect(
      code.text.substring(code.links.single.start, code.links.single.end),
      'docs',
    );

    final source = List.generate(
      300,
      (i) => '<p>第 $i 行 <a href="https://example.test/$i">打开 $i</a></p>',
    ).join('\n');
    final document = chatBodyDocument('', source);
    expect(document.links, hasLength(300));
    for (var i = 0; i < document.links.length; i++) {
      final link = document.links[i];
      expect(document.text.substring(link.start, link.end), '打开 $i');
      expect(link.uri.path, '/$i');
    }
  });

  Offset linkPoint(WidgetTester tester, int start, int end) {
    final editable = tester
        .state<EditableTextState>(find.byType(EditableText))
        .renderEditable;
    final box = editable
        .getBoxesForSelection(
          TextSelection(baseOffset: start, extentOffset: end),
        )
        .first;
    return editable.localToGlobal(box.toRect().center);
  }

  testWidgets(
    'click opens the matching link while long press keeps selection and copy',
    (tester) async {
      final document = chatBodyDocument(
        '',
        '<p>请阅读 <a href="https://example.test/docs">MailIsle docs</a></p>',
      );
      final opened = <Uri>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 360,
                child: ChatLinkText(
                  text: document.text,
                  links: document.links,
                  onOpen: (uri) async => opened.add(uri),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final link = document.links.single;
      final point = linkPoint(tester, link.start, link.start + 4);
      await tester.tapAt(point);
      await tester.pumpAndSettle();
      expect(opened, [Uri.parse('https://example.test/docs')]);
      await tester.longPressAt(point);
      await tester.pumpAndSettle();
      expect(opened, hasLength(1));
      final controller = tester
          .widget<EditableText>(find.byType(EditableText))
          .controller;
      final selected = controller.selection.textInside(controller.text);
      expect(selected, isNotEmpty);
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'];
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.tap(find.text('Copy'));
      await tester.pumpAndSettle();
      expect(copied, selected);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'quote links appear on expansion and stay mapped to the original destination',
    (tester) async {
      final detail = MailDetail.fromJson({
        ...incomingDetailJson,
        'bodyText': '',
        'bodyHtml': '<p>收到</p><p>&gt; <a href="https://example.test/quote">查看原文</a></p>',
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 400,
                child: ChatBubble(
                  entry: ChatEntry.fromJson(incomingEntryJson),
                  future: Future.value(detail),
                  onOriginal: () {},
                  onRetry: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<ChatLinkText>(find.byType(ChatLinkText)).links,
        isEmpty,
      );
      await tester.tap(find.text('展开完整正文'));
      await tester.pumpAndSettle();
      final rich = tester.widget<ChatLinkText>(find.byType(ChatLinkText));
      expect(rich.links.single.uri.toString(), 'https://example.test/quote');
      expect(
        rich.text.substring(rich.links.single.start, rich.links.single.end),
        '查看原文',
      );
      final spans = tester
          .widget<SelectableText>(find.byType(SelectableText))
          .textSpan!
          .children!
          .whereType<TextSpan>();
      expect(
        spans.where((span) => span.recognizer is TapGestureRecognizer),
        hasLength(1),
      );
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'a partly truncated link becomes clickable only after expanding the body',
    (tester) async {
      final prefix = List.filled(1595, '字').join();
      final detail = MailDetail.fromJson({
        ...incomingDetailJson,
        'bodyText': '',
        'bodyHtml':
            '<p>$prefix<a href="https://example.test/full">这里是被折叠的完整链接文字</a></p>',
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: SizedBox(
                width: 400,
                child: ChatBubble(
                  entry: ChatEntry.fromJson(incomingEntryJson),
                  future: Future.value(detail),
                  onOriginal: () {},
                  onRetry: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<ChatLinkText>(find.byType(ChatLinkText)).links,
        isEmpty,
      );
      await tester.ensureVisible(find.text('展开完整正文'));
      await tester.tap(find.text('展开完整正文'));
      await tester.pumpAndSettle();
      final expanded = tester.widget<ChatLinkText>(find.byType(ChatLinkText));
      expect(expanded.links.single.uri.toString(), 'https://example.test/full');
      expect(
        expanded.text.substring(
          expanded.links.single.start,
          expanded.links.single.end,
        ),
        '这里是被折叠的完整链接文字',
      );
      expect(tester.takeException(), isNull);
    },
  );
}
