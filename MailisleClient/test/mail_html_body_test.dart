import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:html/parser.dart' as html;
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/mail_html_body.dart';

import 'support/fakes.dart';

void main() {
  group('normalizeMailHtmlForFlutter', () {
    test('strips nested 3-column spacer tables while preserving data tables', () {
      const sample = '''
<div id="cTMail-Wrap" style="max-width:660px;margin:auto;">
  <table style="width:100%;border-collapse:collapse">
    <tbody>
      <tr>
        <td style="width:3%;max-width:30px;"></td>
        <td style="max-width:600px;">
          <div id="cTMail-inner" style="background-color:#fff;">
            <table style="width:100%;border-collapse:collapse">
              <tbody>
                <tr>
                  <td style="width:3.2%;max-width:30px;"></td>
                  <td style="max-width:480px;text-align:left;">
                    <h1>自动续费成功通知</h1>
                    <p>尊敬的腾讯云用户，您好！</p>
                    <table id="details" style="border-collapse:collapse;width:100%">
                      <tbody style="display:block;width:100%;overflow:auto">
                        <tr></tr>
                        <tr>
                          <td style="border:1px solid #e6e9ef;background:rgba(242,244,248,0.6);">子产品</td>
                          <td style="border:1px solid #e6e9ef;width:100%">轻量应用服务器</td>
                        </tr>
                        <tr>
                          <td style="border:1px solid #e6e9ef;background:rgba(242,244,248,0.6);">服务内容</td>
                          <td style="border:1px solid #e6e9ef;width:100%"></td>
                        </tr>
                      </tbody>
                    </table>
                  </td>
                  <td style="width:3.2%;max-width:30px;"></td>
                </tr>
              </tbody>
            </table>
          </div>
        </td>
        <td style="width:3%;max-width:30px;"></td>
      </tr>
    </tbody>
  </table>
</div>
''';

      final normalized = normalizeMailHtmlForFlutter(sample);
      final fragment = html.parseFragment(normalized);
      final tables = fragment.querySelectorAll('table');
      expect(tables, hasLength(3));

      // Outer and inner layout tables now each have a single content column.
      final outerCells = tables[0].querySelector('tr')!.children;
      expect(outerCells, hasLength(1));
      expect(outerCells.single.attributes['style'], contains('padding-left:20px'));
      expect(outerCells.single.attributes['style'], contains('padding-right:20px'));

      final innerCells = tables[1].querySelector('tr')!.children;
      expect(innerCells, hasLength(1));
      expect(innerCells.single.attributes['style'], contains('padding-left:20px'));
      expect(innerCells.single.attributes['style'], contains('padding-right:20px'));

      // Nested data table keeps both columns, drops empty <tr>, and removes display:block on <tbody>.
      final detailTable = fragment.querySelector('#details')!;
      final detailTbody = detailTable.querySelector('tbody')!;
      expect(detailTbody.attributes['style'] ?? '', isNot(contains('display:block')));
      final detailRows = detailTbody.querySelectorAll('tr');
      expect(detailRows, hasLength(2));
      expect(detailRows[0].children, hasLength(2));
      expect(detailRows[1].children, hasLength(2));
    });

    test('strips nbsp spacer columns without stripping colored accent bars', () {
      const sample = '''
<table width="100%">
  <tr>
    <td width="16">&nbsp;</td>
    <td>正文内容</td>
    <td width="16">&nbsp;</td>
  </tr>
</table>
<table id="accent" width="100%">
  <tr>
    <td width="4" bgcolor="#00a4ff"></td>
    <td>带色条的内容</td>
  </tr>
</table>
''';

      final normalized = normalizeMailHtmlForFlutter(sample);
      final fragment = html.parseFragment(normalized);
      final tables = fragment.querySelectorAll('table');
      expect(tables[0].querySelector('tr')!.children, hasLength(1));
      expect(
        tables[0].querySelector('td')!.attributes['style'],
        contains('padding-left:16px'),
      );
      expect(
        tables[1].querySelector('tr')!.children,
        hasLength(2),
      );
    });

    test('handles tables mixing full-width colspan banner rows with spacer rows', () {
      const sample = '''
<table width="100%">
  <tr>
    <td colspan="3">Banner</td>
  </tr>
  <tr>
    <td width="20"></td>
    <td>Body Content</td>
    <td width="20"></td>
  </tr>
</table>
''';

      final normalized = normalizeMailHtmlForFlutter(sample);
      final fragment = html.parseFragment(normalized);
      final rows = fragment.querySelectorAll('tr');
      expect(rows, hasLength(2));
      expect(rows[0].children, hasLength(1));
      expect(rows[0].children.single.attributes.containsKey('colspan'), isFalse);
      expect(rows[1].children, hasLength(1));
      expect(
        rows[1].children.single.attributes['style'],
        contains('padding-left:20px'),
      );
    });

    test('returns html without tables unchanged', () {
      const plain = '<div><p>Hello MailIsle</p></div>';
      expect(identical(normalizeMailHtmlForFlutter(plain), plain), isTrue);
    });
  });

  testWidgets('MailHtmlBody renders nested spacer-table email without squishing text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final mail = MailDetail.fromJson({
      ...incomingDetailJson,
      'bodyHtml': '''
<div style="max-width:660px;margin:auto;background-color:#f7f8fa;">
  <table style="width:100%;border-collapse:collapse">
    <tbody>
      <tr>
        <td style="width:3%;max-width:30px;"></td>
        <td style="max-width:600px;">
          <div style="background-color:#fff;">
            <table style="width:100%;border-collapse:collapse">
              <tbody>
                <tr>
                  <td style="width:3.2%;max-width:30px;"></td>
                  <td style="max-width:480px;text-align:left;">
                    <h1 style="font-size:20px;">自动续费成功通知</h1>
                    <p style="font-size:14px;">尊敬的腾讯云用户，您好！您的腾讯云账号有1个资源自动续费成功。</p>
                  </td>
                  <td style="width:3.2%;max-width:30px;"></td>
                </tr>
              </tbody>
            </table>
          </div>
        </td>
        <td style="width:3%;max-width:30px;"></td>
      </tr>
    </tbody>
  </table>
</div>
''',
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 800),
                child: MailHtmlBody(mail: mail),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final titleFinder = find.text('自动续费成功通知', findRichText: true);
    expect(titleFinder, findsOneWidget);
    // Previously squished to ~73px (3 lines tall); with spacer columns removed it fits on 1 line.
    final titleSize = tester.getSize(titleFinder);
    expect(titleSize.width, greaterThan(140));
    expect(titleSize.height, lessThan(50));
  });
}
