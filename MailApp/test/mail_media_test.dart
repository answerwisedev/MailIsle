import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:ffi' show Abi;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mailisle/api_client.dart';
import 'package:mailisle/app_state.dart';
import 'package:mailisle/mail_media.dart';
import 'package:mailisle/main.dart';
import 'package:mailisle/models.dart';
import 'package:mailisle/ui/attachment_preview.dart';
import 'package:mailisle/ui/chat_bubble.dart';
import 'package:mailisle/ui/chat_media.dart';
import 'package:mailisle/ui/chat_text.dart';
import 'package:mailisle/ui/mail_html_body.dart';
import 'package:mailisle/ui/message_reader.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:provider/provider.dart';

import 'support/fakes.dart';

const pixel =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPwywsCAAIcAQ9JQx6gAAAAAElFTkSuQmCC';
const photo = MailAttachment('2', '照片.png', 'image/png', 68);
const textFile = MailAttachment('3', '说明.txt', 'text/plain', 20);
const pdfFile = MailAttachment('4', '预览.pdf', 'application/pdf', 650);

class _TrackedPreviewLifetime extends Fake implements Future<void> {
  final _closed = Completer<void>();
  int listeners = 0;

  void close() => _closed.complete();

  @override
  Future<R> then<R>(FutureOr<R> Function(void) onValue, {Function? onError}) {
    listeners++;
    return _closed.future.then(onValue, onError: onError).whenComplete(() {
      listeners--;
    });
  }

  @override
  Stream<void> asStream() {
    final stream = StreamController<void>(
      onListen: () => listeners++,
      onCancel: () => listeners--,
    );
    unawaited(_closed.future.then((_) => stream.close()));
    return stream.stream;
  }
}

class _TrackedAttachments extends ListBase<MailAttachment> {
  _TrackedAttachments(this.items);
  final List<MailAttachment> items;
  int reads = 0;

  @override
  int get length => items.length;
  @override
  set length(int value) => throw UnsupportedError('read-only');
  @override
  MailAttachment operator [](int index) {
    reads++;
    return items[index];
  }

  @override
  void operator []=(int index, MailAttachment value) =>
      throw UnsupportedError('read-only');
}

MailDetail detail({
  String html = '',
  List<MailAttachment> files = const [],
  int contentVersion = 0,
}) => MailDetail(
  MailSummary.fromJson(messageJson),
  const [],
  const [],
  '查看附件',
  html,
  files,
  '<test@example.test>',
  contentVersion: contentVersion,
);

void main() {
  testWidgets('external images share one deadline across headers and body', (
    tester,
  ) async {
    final headers = Completer<http.StreamedResponse>();
    final body = StreamController<List<int>>.broadcast();
    var aborted = false;
    final mail = detail(
      html: '<img src="https://images.example.test/photo.png">',
    );
    final session = MailMediaSession(
      mail,
      loadAttachment: (_) async => Uint8List(0),
    );
    Object? failure;
    final loaded = http.runWithClient(
      () => session
          .image(mailImages(mail).single, allowExternal: true)
          .then<void>((_) {}, onError: (Object error) => failure = error),
      () => MockClient.streaming((request, _) {
        if (request case http.AbortableRequest(:final abortTrigger?)) {
          unawaited(abortTrigger.then((_) => aborted = true));
        }
        return headers.future;
      }),
    );
    try {
      await tester.pump(const Duration(seconds: 10));
      headers.complete(http.StreamedResponse(body.stream, 200));
      await tester.pump();
      body.add([1]);
      await tester.pump(const Duration(seconds: 10));
      body.add([2]);
      await tester.pump(const Duration(seconds: 5));
      expect(
        failure,
        isA<ApiFailure>().having((e) => e.message, 'message', contains('超时')),
      );
      expect(aborted, isTrue);
    } finally {
      final closing = body.close();
      await tester.pump();
      await closing;
      await loaded;
    }
  });

  test('image-free bodies retain standalone attachments and legacy image tags still work', () {
    expect(mailImages(MailDetail.fromJson(incomingDetailJson)), isEmpty);
    expect(
      mailImages(detail(html: '<p>没有图片</p>', files: [photo])).single.attachment,
      same(photo),
    );
    final legacy = mailImages(
      detail(html: '<IMAGE SRC="https://example.test/photo.png">'),
    );
    expect(legacy.single.source, 'https://example.test/photo.png');
    expect(legacy.single.external, isTrue);
  });

  test('collects visible embedded and attached images once, excluding tracking pixels', () {
    const logo = MailAttachment(
      '1',
      'logo.png',
      'image/png',
      68,
      contentId: 'logo@test',
      inline: true,
    );
    const hidden = MailAttachment(
      '5',
      'tracking.png',
      'image/png',
      68,
      contentId: 'pixel@test',
      inline: true,
    );
    final mail = detail(
      html:
          '''<img src="cid:logo@test"><img src="cid:logo@test">
      <div style="display:none"><img src="cid:pixel@test"></div>
      <img src="https://example.test/pixel" width="1"><img src="HTTPS://example.test/real" alt="详情">
      <img src="data:image/png;base64,$pixel"><img src="file:///secret.png"><img src="javascript:bad">
      ''',
      files: [logo, hidden, photo, textFile],
    );
    final images = mailImages(mail);
    expect(images.map((i) => i.attachment?.part), ['1', null, null, '2']);
    expect(images.where((i) => i.external).single.label, '详情');
    expect(mailImages(mail), same(images));
  });

  test('the chat body shares sanitized HTML while legacy image visibility still applies', () {
    const source = '''<div><p>查看附件</p><table><tbody><tr><td>
      <img src="https://example.test/photo.png" alt="预览">
      <div style="display:none"><img src="https://example.test/hidden.png"></div>
      </td></tr></tbody></table></div>''';
    final mail = detail(html: source, contentVersion: mailContentVersion);
    late List<MailImageAsset> images;
    final document = mailBodyDocument(
      mail,
      onParsedHtml: (fragment) {
        images = mailImages(mail, parsedHtml: fragment);
      },
    );
    expect(document.text, '查看附件');
    expect(images.single.source, 'https://example.test/photo.png');
    expect(images.single.label, '预览');
    expect(mailImages(mail), same(images));

    final legacy = detail(
      html: '<body style="display:none"><img src="https://example.test/hidden.png"></body>',
    );
    mailBodyDocument(
      legacy,
      onParsedHtml: (fragment) {
        expect(fragment.querySelectorAll('img'), hasLength(1));
        expect(mailImages(legacy, parsedHtml: fragment), isEmpty);
      },
    );
  });

  testWidgets('the HTML reader detects external images during rendering', (
    tester,
  ) async {
    final files = _TrackedAttachments([photo]);
    Future<void> render(String source) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MailHtmlBody(
              mail: detail(html: source, files: files),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await render('<img src="https://example.test/photo.png" alt="外部图">');
    expect(find.text('显示外部图片'), findsOneWidget);
    expect(find.text('外部图片：外部图'), findsOneWidget);
    expect(files.reads, 0);

    await render('<img src="https://example.test/pixel" width="1">');
    expect(find.text('显示外部图片'), findsNothing);
  });

  testWidgets('allowing external images keeps the parsed mail body', (
    tester,
  ) async {
    var downloads = 0;
    final state = AppState(MemoryStorage())
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient((_) async => jsonResponse(true)),
      );
    addTearDown(state.dispose);
    final mail = detail(
      html: '<p>正文一直可见</p><img src="https://example.test/img" alt="配图">',
    );
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          home: Scaffold(body: MailHtmlBody(mail: mail)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final html = find.byType(HtmlWidget);
    final before = tester.widget<HtmlWidget>(html).rebuildTriggers;
    final body = find.text('正文一直可见', findRichText: true);
    expect(body, findsOneWidget);
    final renderedBody = tester.widget(body);
    expect(downloads, 0);

    await http.runWithClient(
      () async {
        await tester.tap(find.text('显示外部图片'));
        await tester.pumpAndSettle();
      },
      () => MockClient((_) async {
        downloads++;
        return http.Response.bytes(base64Decode(pixel), 200);
      }),
    );
    expect(downloads, 1);
    expect(find.byType(Image), findsOneWidget);
    expect(tester.widget(body), same(renderedBody));
    expect(tester.widget<HtmlWidget>(html).rebuildTriggers, before);
  });

  testWidgets('resizing the HTML reader keeps its parsed body', (tester) async {
    final state = AppState(MemoryStorage())
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient((_) async => jsonResponse(true)),
      );
    addTearDown(state.dispose);
    final mail = detail(
      html: '<p>正文内容</p><div><img src="data:image/png;base64,$pixel"></div>',
    );
    tester.view.physicalSize = const Size(400, 600);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: MaterialApp(
          home: Scaffold(body: MailHtmlBody(mail: mail)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final body = find.text('正文内容', findRichText: true);
    InlineSpan parsedBody() => tester.widget<RichText>(body).text;
    final before = parsedBody();
    int? decodeWidth() =>
        (tester.widget<Image>(find.byType(Image)).image as ResizeImage).width;
    expect(decodeWidth(), 400);

    tester.view.physicalSize = const Size(280, 600);
    await tester.pumpAndSettle();
    expect(parsedBody(), same(before));
    expect(decodeWidth(), 280);

    tester.view.physicalSize = const Size(560, 1200);
    tester.view.devicePixelRatio = 2;
    await tester.pumpAndSettle();
    expect(parsedBody(), same(before));
    expect(decodeWidth(), 560);
  });

  testWidgets(
    'the HTML reader limits eager image downloads and cancels on close',
    (tester) async {
      final requests = <String, Completer<http.StreamedResponse>>{};
      final aborted = <String>[];
      final state = AppState(MemoryStorage())
        ..authenticated = true
        ..api = ApiClient(
          'https://mail.example.test',
          client: MockClient.streaming((request, _) {
            final part = request.url.pathSegments.last;
            final response = requests[part] =
                Completer<http.StreamedResponse>();
            final abort = (request as http.AbortableRequest).abortTrigger!;
            unawaited(
              abort.then((_) {
                if (response.isCompleted) return;
                aborted.add(part);
                response.completeError(
                  http.RequestAbortedException(request.url),
                );
              }),
            );
            return response.future;
          }),
        );
      addTearDown(state.dispose);
      final files = [
        for (var i = 0; i < 6; i++)
          MailAttachment(
            '$i',
            'photo-$i.png',
            'image/png',
            68,
            contentId: 'photo-$i@test',
            inline: true,
          ),
      ];
      final mail = detail(
        html:
            '<p>正文可先阅读</p>'
            '${files.map((file) => '<img src="cid:${file.contentId}">').join()}',
        files: files,
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: MaterialApp(
            home: Scaffold(body: MailHtmlBody(mail: mail)),
          ),
        ),
      );
      expect(find.text('正文可先阅读', findRichText: true), findsOneWidget);
      expect(requests.keys, ['0', '1', '2', '3']);

      requests['0']!.complete(
        http.StreamedResponse(Stream.value(base64Decode(pixel)), 200),
      );
      await tester.pump();
      expect(requests.keys, ['0', '1', '2', '3', '4']);
      expect(find.byType(Image), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      expect(aborted, unorderedEquals(['1', '2', '3', '4']));
      expect(requests.keys, ['0', '1', '2', '3', '4']);
    },
  );

  test('many inline images share one scan of the attachment list', () {
    const count = 20;
    final files = _TrackedAttachments([
      textFile,
      for (var i = 0; i < count; i++)
        MailAttachment(
          '$i',
          '$i.png',
          'image/png',
          68,
          contentId: 'photo-$i@test',
        ),
    ]);
    final mail = detail(
      html: List.generate(count, (i) => '<img src="cid:photo-$i@test">').join(),
      files: files,
    );

    expect(
      mailImages(mail).map((i) => i.attachment?.part),
      List.generate(count, (i) => '$i'),
    );
    final reads = files.length * 2;
    expect(files.reads, reads);
    expect(inlineMailAttachment(mail, 'CID:photo-19@test')?.part, '19');
    expect(inlineMailAttachment(mail, 'cid://['), isNull);
    expect(inlineMailAttachment(mail, 'cid:'), isNull);
    expect(files.reads, reads);
  });

  test('file classification and safe names retain useful names and block executable hand-off', () {
    expect(attachmentKind(pdfFile), AttachmentKind.pdf);
    expect(
      mailImageFile(
        const MailImageAsset('https://example.test/photo', label: '旅行'),
        Uint8List.fromList([255, 216, 255]),
      ).name,
      '旅行.jpg',
    );
    expect(
      mailImageFile(
        const MailImageAsset('data:image/png;base64,'),
        base64Decode(pixel),
      ).mime,
      'image/png',
    );
    expect(
      attachmentKind(
        const MailAttachment('x', 'scan.v2.PDF', 'application/octet-stream', 5),
      ),
      AttachmentKind.pdf,
    );
    expect(
      attachmentKind(
        const MailAttachment('x', 'README', 'Text/Plain; charset=UTF-8', 5),
      ),
      AttachmentKind.text,
    );
    expect(attachmentKind(photo), AttachmentKind.image);
    expect(attachmentKind(textFile), AttachmentKind.text);
    expect(
      canOpenAttachment(
        const MailAttachment('x', 'report.docx', 'application/octet-stream', 5),
      ),
      isTrue,
    );
    expect(
      canOpenAttachment(
        const MailAttachment('x', 'run.exe', 'application/octet-stream', 5),
      ),
      isFalse,
    );
    expect(safeAttachmentName('../folder/说明.txt'), '.._folder_说明.txt');
    expect(safeAttachmentName('..'), 'attachment');
    expect(safeAttachmentName('a\u0000b:照片.png'), 'a_b_照片.png');
  });

  test(
    'thumbnail, full image and file actions share a single attachment fetch',
    () async {
      var calls = 0;
      final session = MailMediaSession(
        detail(files: [photo]),
        loadAttachment: (_) async {
          calls++;
          return base64Decode(pixel);
        },
      );
      final results = await Future.wait([
        session.file(photo),
        session.image(MailImageAsset('cid:photo', attachment: photo)),
      ]);
      expect(calls, 1);
      expect(identical(results.first, results.last), isTrue);
      expect(await session.file(photo), results.first);
      expect(calls, 1);
    },
  );

  test(
    'different copies of a mail share a pending download for the same locator',
    () async {
      final response = Completer<http.Response>();
      final requests = <String>[];
      final state = AppState(MemoryStorage())
        ..authenticated = true
        ..api = ApiClient(
          'https://mail.example.test',
          client: MockClient((request) {
            requests.add(request.url.path);
            return response.future;
          }),
        );
      addTearDown(state.dispose);
      final first = state.mediaSession(detail(files: [photo])).file(photo);
      final second = state.mediaSession(detail(files: [photo])).file(photo);
      const relocated = MailAttachment(
        '2',
        '照片.png',
        'image/png',
        68,
        downloadMessageId: 'stored-message',
      );
      final other = state
          .mediaSession(detail(files: [relocated]))
          .file(relocated);
      await Future<void>.delayed(Duration.zero);
      response.complete(http.Response.bytes([1, 2, 3], 200));
      final results = await Future.wait([first, second, other]);
      expect(requests, [
        '/api/v1/messages/${messageJson['id']}/attachments/2',
        '/api/v1/messages/stored-message/attachments/2',
      ]);
      expect(results.first, same(results[1]));
    },
  );

  test('embedded images preserve data URI decoding and reuse bytes', () async {
    final session = MailMediaSession(
      detail(),
      loadAttachment: (_) async => throw StateError('unexpected download'),
    );
    for (final source in [
      'data:image/png;base64,aGk=',
      'DATA:image/png;base64,aGk',
      'data:image/png;base64,%61Gk%3D',
      'data:image/png;base64,-w==',
    ]) {
      final asset = MailImageAsset(source);
      expect(
        await session.image(asset),
        UriData.parse(source).contentAsBytes(),
      );
    }
    await expectLater(
      session.image(const MailImageAsset('data:image/png;BASE64,aGk=')),
      throwsFormatException,
    );

    final asset = MailImageAsset('data:image/png;base64,${'A' * (512 * 1024)}');
    final pending = session.image(asset);
    expect(session.image(asset), same(pending));
    final bytes = await pending;
    expect(bytes.length, 384 * 1024);
    expect(bytes.first, 0);
    expect(bytes.last, 0);
    expect(
      session.cachedImagePreview(asset, allowExternal: false),
      same(bytes),
    );
  });

  test(
    'external images require explicit loading and retry after a failure',
    () async {
      var calls = 0;
      const asset = MailImageAsset('https://example.test/image.png');
      final session = MailMediaSession(
        detail(),
        loadAttachment: (_) async => Uint8List(0),
        loadExternal: (_) async {
          calls++;
          if (calls == 1) throw const ApiFailure('offline');
          return base64Decode(pixel);
        },
      );
      await expectLater(session.image(asset), throwsA(isA<ApiFailure>()));
      expect(calls, 0);
      await expectLater(
        session.image(asset, allowExternal: true),
        throwsA(isA<ApiFailure>()),
      );
      expect(
        await session.image(asset, allowExternal: true),
        base64Decode(pixel),
      );
      expect(session.cachedImagePreview(asset, allowExternal: false), isNull);
      expect(
        session.cachedImagePreview(asset, allowExternal: true),
        base64Decode(pixel),
      );
      expect(calls, 2);
    },
  );

  test(
    'saving first shares a pending attachment download with preview',
    () async {
      final response = Completer<Uint8List>();
      var calls = 0;
      final session = MailMediaSession(
        detail(files: [photo]),
        loadAttachment: (_) {
          calls++;
          return response.future;
        },
      );
      final save = session.fileForSave(photo);
      final duplicate = session.fileForSave(photo);
      final preview = session.file(photo);
      expect(calls, 1);

      final bytes = Uint8List(6 * 1024 * 1024);
      response.complete(bytes);
      for (final result in await Future.wait([save, duplicate, preview])) {
        expect(result, same(bytes));
      }
      expect(await session.fileForSave(photo), same(bytes));
      expect(calls, 1);
    },
  );

  test('a shared preview keeps its limit after saving closes', () async {
    final saveLifetime = Completer<void>();
    final previewLifetime = Completer<void>();
    final response = Completer<Uint8List>();
    final request = MailAttachmentRequest((_) => response.future);
    var downloads = 0;
    final session = MailMediaSession.withAttachmentRequests(
      detail(files: [photo]),
      (_) {
        downloads++;
        return request;
      },
    );

    final save = session.fileForSave(photo, lifetime: saveLifetime)..ignore();
    final preview = session.file(photo, until: previewLifetime.future)
      ..ignore();
    expect(downloads, 1);
    expect(request.rejectPreviewSize(maxMailMediaBytes + 1), isNull);

    saveLifetime.complete();
    await Future<void>.delayed(Duration.zero);
    expect(request.cancelled, isFalse);
    expect(
      request.rejectPreviewSize(maxMailMediaBytes + 1),
      isA<MailPreviewLimitExceeded>(),
    );
    final bytes = Uint8List(3);
    response.complete(bytes);
    expect(await preview, same(bytes));
    expect(await save, same(bytes));
    previewLifetime.complete();
  });

  test('a failed save-only download is retried on the next attempt', () async {
    var calls = 0;
    final bytes = Uint8List(3);
    final session = MailMediaSession(
      detail(files: [photo]),
      loadAttachment: (_) async {
        if (++calls == 1) throw const ApiFailure('offline');
        return bytes;
      },
    );
    await expectLater(session.fileForSave(photo), throwsA(isA<ApiFailure>()));
    expect(await session.fileForSave(photo), same(bytes));
    expect(await session.fileForSave(photo), same(bytes));
    expect(await session.file(photo), same(bytes));
    expect(calls, 2);
  });

  test(
    'save-only reuse is limited to the most recent preview-sized file',
    () async {
      final requests = <String>[];
      final session = MailMediaSession(
        detail(files: [photo, textFile, pdfFile]),
        loadAttachment: (file) async {
          requests.add(file.part);
          return Uint8List(file == pdfFile ? maxMailMediaBytes + 1 : 3);
        },
      );

      await session.fileForSave(photo);
      await session.fileForSave(textFile);
      await session.fileForSave(textFile);
      final savedPhoto = await session.fileForSave(photo);
      final oversized = await session.fileForSave(pdfFile);
      expect(oversized.length, maxMailMediaBytes + 1);
      expect(await session.fileForSave(pdfFile), isNot(same(oversized)));
      expect(session.cachedFilePreview(photo), same(savedPhoto));
      expect(await session.file(photo), same(savedPhoto));
      expect(requests, [
        photo.part,
        textFile.part,
        photo.part,
        pdfFile.part,
        pdfFile.part,
      ]);
    },
  );

  test(
    'media cap rejects oversized files and does not keep failed futures',
    () async {
      var calls = 0;
      final session = MailMediaSession(
        detail(),
        loadAttachment: (_) async {
          calls++;
          return Uint8List(calls == 1 ? maxMailMediaBytes + 1 : 1);
        },
      );
      final preview = session.file(photo);
      final save = session.fileForSave(photo);
      await expectLater(preview, throwsA(isA<ApiFailure>()));
      expect((await save).length, maxMailMediaBytes + 1);
      expect(calls, 1);
      expect((await session.file(photo)).length, 1);
      expect(calls, 2);
    },
  );

  for (final saving in [false, true]) {
    test(
      'streamed previews stop at the size limit unless saving ($saving)',
      () async {
        final listening = Completer<void>();
        var cancelled = false, requests = 0;
        final body = StreamController<List<int>>(
          sync: true,
          onListen: listening.complete,
          onCancel: () => cancelled = true,
        );
        final state = AppState(MemoryStorage())
          ..authenticated = true
          ..api = ApiClient(
            'https://mail.example.test',
            client: MockClient.streaming((_, _) async {
              requests++;
              return http.StreamedResponse(body.stream, 200);
            }),
          );
        addTearDown(state.dispose);
        final session = state.mediaSession(detail(files: [photo]));
        final preview = expectLater(
          session.file(photo),
          throwsA(
            isA<ApiFailure>().having(
              (e) => e.message,
              'message',
              contains('预览限制'),
            ),
          ),
        );
        try {
          await listening.future;
          body.add(Uint8List(maxMailMediaBytes));
          final save = saving ? session.fileForSave(photo) : null;
          body.add([1]);
          await Future<void>.delayed(Duration.zero);
          expect(cancelled, !saving);
          if (save != null) {
            await body.close();
            final bytes = await save;
            expect(bytes.length, maxMailMediaBytes + 1);
            expect(bytes.last, 1);
          } else {
            await preview;
          }
          expect(requests, 1);
        } finally {
          await body.close();
          await preview;
        }
      },
    );
  }

  test(
    'an oversized preview stops before reading bytes and hands off to saving',
    () async {
      var cancelled = false, requests = 0;
      late final MailMediaSession session;
      late final Future<List<Uint8List>> saves;
      final body = StreamController<List<int>>.broadcast(
        onCancel: () {
          cancelled = true;
          saves = Future.wait([
            session.fileForSave(photo),
            session.fileForSave(photo),
          ])..ignore();
        },
      );
      final state = AppState(MemoryStorage())
        ..authenticated = true
        ..api = ApiClient(
          'https://mail.example.test',
          client: MockClient.streaming((_, _) async {
            final stream = switch (++requests) {
              1 => body.stream,
              2 => Stream.value(Uint8List(maxMailMediaBytes + 1)),
              _ => Stream.value([42]),
            };
            return http.StreamedResponse(
              stream,
              200,
              contentLength: maxMailMediaBytes + 1,
              headers: {if (requests == 3) 'content-encoding': 'gzip'},
            );
          }),
        );
      addTearDown(state.dispose);
      session = state.mediaSession(detail(files: [photo]));
      final preview = session.file(photo)..ignore();
      try {
        await expectLater(
          preview.timeout(const Duration(seconds: 2)),
          throwsA(isA<MailPreviewLimitExceeded>()),
        );
        expect(cancelled, isTrue);
        final [saved, duplicate] = await saves;
        expect(saved.length, maxMailMediaBytes + 1);
        expect(duplicate, same(saved));
        expect(await session.file(photo), [42]);
        expect(requests, 3);
      } finally {
        await body.close();
      }
    },
  );

  test('an oversized preview detaches from the still-open reader', () async {
    final lifetime = _TrackedPreviewLifetime();
    addTearDown(lifetime.close);
    final response = Completer<Uint8List>();
    final session = MailMediaSession(
      detail(),
      loadAttachment: (_) => response.future,
    );
    final preview = session.file(photo, until: lifetime);
    expect(lifetime.listeners, 1);
    response.complete(Uint8List(maxMailMediaBytes + 1));
    await expectLater(preview, throwsA(isA<ApiFailure>()));
    expect(session.cachedFilePreview(photo), isNull);
    expect(lifetime.listeners, 0);
  });

  test(
    'text handles Unicode BOMs and rejects binary or unsupported encoding',
    () {
      expect(
        decodeAttachmentText(Uint8List.fromList(utf8.encode('\ufeff中文说明'))),
        '中文说明',
      );
      expect(
        decodeAttachmentText(
          Uint8List.fromList([255, 254, 0x2d, 0x4e, 0x87, 0x65]),
        ),
        '中文',
      );
      const text = '文🙂';
      for (final endian in [Endian.little, Endian.big]) {
        final data = ByteData(2 + (text.length + 1) * 2);
        data.setUint16(1, 0xfeff, endian);
        for (final (index, unit) in text.codeUnits.indexed) {
          data.setUint16(3 + index * 2, unit, endian);
        }
        final view = data.buffer.asUint8List(1, data.lengthInBytes - 2);
        expect(decodeAttachmentText(view), text);
      }
      expect(
        () => decodeAttachmentText(Uint8List.fromList([0, 1, 2])),
        throwsFormatException,
      );
      expect(
        () => decodeAttachmentText(Uint8List.fromList([0xff, 0xaa])),
        throwsFormatException,
      );
    },
  );

  test('large text previews decode a prefix and keep Unicode boundaries', () {
    final ascii = Uint8List(2 * 1024 * 1024)
      ..fillRange(0, 2 * 1024 * 1024, 0x61);
    ascii.last = 0xff;
    expect(() => decodeAttachmentText(ascii), throwsFormatException);
    expect(decodeAttachmentTextPreview(ascii), (
      text: 'a' * 200000,
      truncated: true,
    ));
    expect(ascii.last, 0xff);

    final chinese = '字' * 199999;
    final utf8Bytes = Uint8List.fromList(
      utf8.encode('\ufeff$chinese🙂${'尾' * 20}'),
    );
    expect(decodeAttachmentTextPreview(utf8Bytes), (
      text: chinese,
      truncated: true,
    ));

    final units = '$chinese🙂${'尾' * 20}'.codeUnits;
    final utf16 = ByteData((units.length + 1) * 2)..setUint16(0, 0xfeff);
    for (final (index, unit) in units.indexed) {
      utf16.setUint16((index + 1) * 2, unit);
    }
    expect(decodeAttachmentTextPreview(utf16.buffer.asUint8List()), (
      text: chinese,
      truncated: true,
    ));
    expect(
      decodeAttachmentTextPreview(Uint8List.fromList(utf8.encode('$chinese字')))
          .truncated,
      isFalse,
    );
  });

  Future<void> media(
    WidgetTester tester,
    MailDetail mail,
    MailMediaSession session, {
    double width = 390,
  }) async {
    tester.view.physicalSize = Size(width, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: ChatMailMedia(mail: mail, session: session),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'expanded chat images stay visible through an attachment refresh',
    (tester) async {
      final files = _TrackedAttachments([
        for (var i = 0; i < 7; i++)
          MailAttachment('photo-$i', '图 $i.png', 'image/png', 68),
        textFile,
      ]);
      final mail = detail(files: files);
      final bytes = base64Decode(pixel);
      final session = MailMediaSession(
        mail,
        loadAttachment: (_) async => bytes,
      );
      await media(tester, mail, session);
      final reads = files.reads;
      expect(reads, greaterThan(0));
      expect(find.byType(MailImageView), findsNWidgets(6));
      final more = find.text('显示其余 1 张图片');
      await tester.ensureVisible(more);
      await tester.tap(more);
      await tester.pumpAndSettle();
      expect(find.byType(MailImageView), findsNWidgets(7));
      expect(files.reads, reads);

      final refreshed = detail(
        files: [
          const MailAttachment(
            'photo-0',
            '图 0.png',
            'image/png',
            68,
            downloadMessageId: 'updated-locator',
          ),
          ...files.items.skip(1),
        ],
      );
      await media(
        tester,
        refreshed,
        MailMediaSession(refreshed, loadAttachment: (_) async => bytes),
      );
      expect(find.byType(MailImageView), findsNWidgets(7));
      expect(more, findsNothing);
      final readsAfterRefresh = files.reads;

      await tester.pumpWidget(const SizedBox.shrink());
      await media(tester, mail, session);
      expect(find.byType(MailImageView), findsNWidgets(6));
      expect(find.text(textFile.name), findsOneWidget);
      expect(files.reads, readsAfterRefresh);
    },
  );

  testWidgets('chat refresh downloads only attachments whose addresses change', (
    tester,
  ) async {
    final bytes = base64Decode(pixel);
    final requests = <String>[];
    final state = testState(
      withAccount: true,
      attachmentBytes: bytes,
      onAttachmentRequest: (request) => requests.add(request.url.path),
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    const second = MailAttachment('second', '第二张.png', 'image/png', 68);
    const embedded = MailImageAsset('data:image/png;base64,$pixel');

    Future<MailDetail> render({
      required bool unread,
      bool reverse = false,
      String? locator,
    }) async {
      final mail = MailDetail.fromJson({
        ...incomingDetailJson,
        'summary': {...messageJson, 'unread': unread},
        'bodyHtml':
            '<img src="${embedded.source}">'
            '<img src="https://images.example.test/logo.png">',
        'attachments': [
          for (final file in reverse ? [second, photo] : [photo, second])
            {
              'part': file.part,
              'name': file.name,
              'size': file.size,
              'contentType': file.contentType,
              'downloadMessageId': file == photo ? locator : null,
            },
        ],
      });
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: MaterialApp(
            home: Scaffold(body: ChatMailMedia(mail: mail)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(MailImageView), findsNWidgets(3));
      return mail;
    }

    final before = await render(unread: true);
    expect(requests, hasLength(2));
    final embeddedBytes = state
        .mediaSession(before)
        .cachedImagePreview(embedded, allowExternal: false);
    expect(embeddedBytes, isNotNull);
    final catalog = mailImages(before);
    final metadataOnly = await render(unread: false);
    expect(mailImages(metadataOnly), same(catalog));
    expect(requests, hasLength(2));
    final after = await render(unread: false, reverse: true);
    expect(requests, hasLength(2));
    final thumbnails = tester.widgetList<MailImageView>(
      find.byType(MailImageView),
    );
    expect(thumbnails.map((view) => view.image.attachment?.part), [
      null,
      second.part,
      photo.part,
    ]);
    final saved = await state
        .mediaSession(after)
        .fileForSave(after.attachments.last);
    expect(
      saved,
      same(await state.mediaSession(before).file(before.attachments.first)),
    );
    expect(requests, hasLength(2));

    final refreshed = await render(
      unread: false,
      reverse: true,
      locator: 'new-attachment-locator',
    );
    expect(requests, hasLength(3));
    expect(requests.last, contains('/new-attachment-locator/attachments/'));
    expect(
      state.mediaSession(refreshed).cachedFilePreview(refreshed.attachments.first),
      same(state.mediaSession(after).cachedFilePreview(after.attachments.first)),
    );
    expect(
      state
          .mediaSession(refreshed)
          .cachedImagePreview(embedded, allowExternal: false),
      same(embeddedBytes),
    );
  });

  testWidgets('archiving a sent mail reuses its cached attachment', (
    tester,
  ) async {
    const local = 'local:sent-fixture';
    var messageLocator = local;
    String? attachmentLocator = local;
    final downloads = <String>[];
    Json sentEntry() {
      final summary = {...outgoingSummaryJson, 'id': messageLocator};
      return {
        ...outgoingEntryJson,
        'summary': summary,
        'detail': {
          ...outgoingEntryJson['detail'] as Json,
          'summary': summary,
          'attachments': [
            {
              'part': photo.part,
              'name': photo.name,
              'size': photo.size,
              'contentType': photo.contentType,
              'downloadMessageId': attachmentLocator,
            },
          ],
        },
      };
    }

    final state = testState(
      withAccount: true,
      attachmentBytes: base64Decode(pixel),
      onAttachmentRequest: (request) =>
          downloads.add(request.url.pathSegments[3]),
      onConversationMessages: (_) async => jsonResponse([sentEntry()]),
    );
    addTearDown(state.dispose);
    await state.start();
    await state.authenticate('tester', 'fixture-password');
    await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
    await tester.tap(find.text('测试发件人'));
    await tester.pumpAndSettle();
    expect(downloads, [local]);

    Future<void> refresh() async {
      await tester.tap(find.byTooltip('刷新对话'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(ChatMailMedia),
          matching: find.byType(Image),
        ),
        findsOneWidget,
      );
    }

    messageLocator = 'archived-message';
    await refresh();
    expect(downloads, [local]);

    attachmentLocator = null;
    await refresh();
    expect(downloads, [local, 'archived-message']);

    messageLocator = 'relocated-message';
    await refresh();
    expect(downloads, [local, 'archived-message', 'relocated-message']);
  });

  testWidgets('scrolling releases unused thumbnail downloads', (tester) async {
    final requests = <String>[];
    final aborted = <String>[];
    final responses = <Completer<http.StreamedResponse>>[];
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) {
          final id = request.url.pathSegments[3];
          final response = Completer<http.StreamedResponse>();
          requests.add(id);
          responses.add(response);
          final abort = (request as http.AbortableRequest).abortTrigger!;
          unawaited(
            abort.then((_) {
              if (!response.isCompleted) {
                aborted.add(id);
                response.completeError(
                  http.RequestAbortedException(request.url),
                );
              }
            }),
          );
          return response.future;
        }),
      );
    addTearDown(state.dispose);
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    MailDetail mail(String id) => MailDetail(
      MailSummary.fromJson({...messageJson, 'id': id}),
      const [],
      const [],
      '',
      null,
      const [photo],
      null,
    );
    final first = mail('first'), last = mail('last');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView.builder(
            controller: scroll,
            itemExtent: 200,
            itemCount: 12,
            itemBuilder: (_, index) => switch (index) {
              0 => ChatMailMedia(
                mail: first,
                session: state.mediaSession(first),
              ),
              11 => ChatMailMedia(
                mail: last,
                session: state.mediaSession(last),
              ),
              _ => const SizedBox.shrink(),
            },
          ),
        ),
      ),
    );
    await tester.pump();
    expect(requests, ['first']);

    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump();
    expect(requests, ['first', 'last']);
    expect(aborted, ['first']);

    final saving = state.mediaSession(last).fileForSave(photo);
    scroll.jumpTo(0);
    await tester.pump();
    expect(requests, ['first', 'last', 'first']);
    expect(aborted, ['first']);
    final bytes = base64Decode(pixel);
    responses[1].complete(http.StreamedResponse(Stream.value(bytes), 200));
    responses[2].complete(http.StreamedResponse(Stream.value(bytes), 200));
    expect(await saving, bytes);
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final html in [false, true]) {
    testWidgets('cached mail images build on the first frame ($html)', (
      tester,
    ) async {
      const file = MailAttachment(
        'inline',
        '图片.png',
        'image/png',
        68,
        contentId: 'photo@test',
        inline: true,
      );
      final mail = detail(html: '<img src="cid:photo@test">', files: [file]);
      var downloads = 0;
      final state = testState(
        withAccount: true,
        attachmentBytes: base64Decode(pixel),
        onAttachmentRequest: (_) => downloads++,
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final session = state.mediaSession(mail);
      await session.file(file);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: MaterialApp(
            home: Scaffold(
              body: html
                  ? MailHtmlBody(mail: mail)
                  : MailImageView(
                      session: session,
                      image: const MailImageAsset(
                        'cid:photo@test',
                        attachment: file,
                      ),
                    ),
            ),
          ),
        ),
      );
      expect(find.byType(Image), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('正在加载图片…'), findsNothing);
      expect(downloads, 1);
    });
  }

  testWidgets('chat thumbnails decode at the displayed pixel size', (
    tester,
  ) async {
    const widePng =
        'iVBORw0KGgoAAAANSUhEUgAAAZAAAADIAQAAAADubopPAAAAIUlEQVR4nO3BMQEAAADCoPVPbQ0PoAAAAAAAAAAAAIAXAyfYAAEIK90SAAAAAElFTkSuQmCC';
    final bytes = base64Decode(widePng);
    final mail = detail(
      files: [photo, const MailAttachment('other', '第二张.png', 'image/png', 80)],
    );
    var downloads = 0;
    final session = MailMediaSession(
      mail,
      loadAttachment: (_) async {
        downloads++;
        return bytes;
      },
    );
    await media(tester, mail, session);
    Future<Iterable<(int, int)?>> decodedSizes() async {
      await tester.runAsync(
        () async => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();
      return tester.widgetList<RawImage>(find.byType(RawImage)).map((widget) {
        final image = widget.image;
        return image == null ? null : (image.width, image.height);
      });
    }

    expect(await decodedSizes(), [(160, 80), (160, 80)]);
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2;
    await tester.pump();
    expect(await decodedSizes(), [(320, 160), (320, 160)]);
    expect(downloads, 2);
  });

  testWidgets(
    'chat throttles thumbnail downloads and drops queued work on close',
    (tester) async {
      final files = List.generate(
        8,
        (i) => MailAttachment('$i', '图片 $i.png', 'image/png', 68),
      );
      final mail = detail(files: files);
      final responses = <String, Completer<Uint8List>>{};
      final retry = Completer<Uint8List>();
      var retryRequests = 0;
      final session = MailMediaSession(
        mail,
        loadAttachment: (file) {
          if (file.part == '0' && responses.containsKey('0')) {
            retryRequests++;
            return retry.future;
          }
          expect(responses.containsKey(file.part), isFalse);
          final response = Completer<Uint8List>();
          responses[file.part] = response;
          return response.future;
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ChatMailMedia(mail: mail, session: session),
            ),
          ),
        ),
      );
      expect(responses.keys, ['0', '1', '2', '3']);
      await tester.tap(find.text('显示其余 2 张图片'));
      await tester.pump();
      expect(responses.keys, ['0', '1', '2', '3']);

      final saving = session.fileForSave(files.last);
      expect(responses.keys, ['0', '1', '2', '3', '7']);
      final preview = session.file(files[6]);
      expect(responses.keys, ['0', '1', '2', '3', '7', '6']);
      final bytes = base64Decode(pixel);
      responses['7']!.complete(bytes);
      responses['6']!.complete(bytes);
      expect(await saving, bytes);
      expect(await preview, bytes);
      await tester.pump();
      expect(find.byType(Image), findsNWidgets(2));
      responses['0']!.completeError(const ApiFailure('测试下载失败'));
      await tester.pump();
      expect(responses.keys, ['0', '1', '2', '3', '7', '6', '4']);

      await tester.tap(find.text('图片加载失败，点击重试'));
      await tester.pump();
      expect(retryRequests, 1);
      retry.complete(bytes);
      await tester.pump();
      expect(find.byType(Image), findsNWidgets(3));
      expect(responses.keys, ['0', '1', '2', '3', '7', '6', '4']);

      await tester.pumpWidget(const SizedBox.shrink());
      for (final part in ['1', '2', '3', '4']) {
        responses[part]!.complete(bytes);
      }
      await tester.pump();
      expect(responses.keys, ['0', '1', '2', '3', '7', '6', '4']);
      expect(tester.takeException(), isNull);
    },
  );

  test('cancelled thumbnails free a slot before the loader returns', () async {
    final files = List.generate(
      5,
      (i) => MailAttachment('$i', '图片 $i.png', 'image/png', 68),
    );
    final lifetimes = [for (final _ in files) Completer<void>()];
    final responses = <String, Completer<Uint8List>>{};
    final session = MailMediaSession(
      detail(files: files),
      loadAttachment: (file) =>
          (responses[file.part] = Completer<Uint8List>()).future,
    );
    final previews = [
      for (final (i, file) in files.indexed)
        session.thumbnail(
          MailImageAsset('attachment:${file.part}', attachment: file),
          allowExternal: false,
          lifetime: lifetimes[i],
        )..ignore(),
    ];
    final bytes = base64Decode(pixel);
    try {
      expect(responses.keys, ['0', '1', '2', '3']);
      lifetimes.first.complete();
      await Future<void>.delayed(Duration.zero);
      expect(responses['0']!.isCompleted, isFalse);
      expect(responses.keys, ['0', '1', '2', '3', '4']);
      responses['4']!.complete(bytes);
      expect(await previews.last, same(bytes));
      await expectLater(
        previews.first,
        throwsA(isA<ApiFailure>().having((e) => e.message, 'message', '请求已取消')),
      );
      responses['0']!.completeError(const ApiFailure('旧请求已结束'));
      await Future<void>.delayed(Duration.zero);
    } finally {
      for (final lifetime in lifetimes) {
        if (!lifetime.isCompleted) lifetime.complete();
      }
      for (final response in responses.values) {
        if (!response.isCompleted) response.complete(bytes);
      }
    }
  });

  test('saving a thumbnail frees its slot without a new request', () async {
    final files = List.generate(
      6,
      (i) => MailAttachment('$i', '图片 $i.png', 'image/png', 68),
    );
    final lifetimes = [for (final _ in files) Completer<void>()];
    final responses = <String, Completer<Uint8List>>{};
    final session = MailMediaSession(
      detail(files: files),
      loadAttachment: (file) {
        expect(responses.containsKey(file.part), isFalse);
        return (responses[file.part] = Completer<Uint8List>()).future;
      },
    );
    final previews = [
      for (final (index, file) in files.indexed)
        session.thumbnail(
          MailImageAsset('attachment:${file.part}', attachment: file),
          allowExternal: false,
          lifetime: lifetimes[index],
        )..ignore(),
    ];
    final bytes = base64Decode(pixel);
    try {
      expect(responses.keys, ['0', '1', '2', '3']);
      final saving = session.fileForSave(files.first);
      lifetimes.first.complete();
      await Future<void>.delayed(Duration.zero);
      expect(responses['0']!.isCompleted, isFalse);
      expect(responses.keys, ['0', '1', '2', '3', '4']);

      responses['0']!.complete(bytes);
      expect(await saving, same(bytes));
      expect(await previews.first, same(bytes));
      expect(responses.keys, ['0', '1', '2', '3', '4']);

      responses['4']!.complete(bytes);
      expect(await previews[4], same(bytes));
      expect(responses.keys, ['0', '1', '2', '3', '4', '5']);
    } finally {
      for (final lifetime in lifetimes) {
        if (!lifetime.isCompleted) lifetime.complete();
      }
      for (final response in responses.values) {
        if (!response.isCompleted) response.complete(bytes);
      }
    }
  });

  test('thumbnail drain skips a reader closed in the same turn', () async {
    final files = List.generate(
      6,
      (i) => MailAttachment('$i', '图片 $i.png', 'image/png', 68),
    );
    final lifetimes = [for (final _ in files) Completer<void>()];
    final responses = <String, Completer<Uint8List>>{};
    final session = MailMediaSession(
      detail(files: files),
      loadAttachment: (file) =>
          (responses[file.part] = Completer<Uint8List>()).future,
    );
    for (final (index, file) in files.indexed) {
      session
          .thumbnail(
            MailImageAsset('attachment:${file.part}', attachment: file),
            allowExternal: false,
            lifetime: lifetimes[index],
          )
          .ignore();
    }
    final bytes = base64Decode(pixel);
    try {
      expect(responses.keys, ['0', '1', '2', '3']);
      responses['0']!.complete(bytes);
      // Close the reader after completion has been posted to the queue.
      await Future<void>.value();
      lifetimes[4].complete();
      await Future<void>.delayed(Duration.zero);
      expect(responses.keys, ['0', '1', '2', '3', '5']);
    } finally {
      for (final lifetime in lifetimes) {
        if (!lifetime.isCompleted) lifetime.complete();
      }
      for (final response in responses.values) {
        if (!response.isCompleted) response.complete(bytes);
      }
    }
  });

  testWidgets('retrying an unreadable image replaces its cached download', (
    tester,
  ) async {
    var downloads = 0;
    final repaired = Completer<Uint8List>();
    final session = MailMediaSession(
      detail(files: [photo]),
      loadAttachment: (_) async =>
          ++downloads == 1 ? Uint8List.fromList([1, 2, 3]) : repaired.future,
    );
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: AttachmentPreview(session: session, attachment: photo),
        ),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();
      expect(find.text('图片暂时无法预览，可重新加载或保存后打开'), findsOneWidget);
      expect(downloads, 1);

      await tester.tap(find.text('重新加载'));
      await tester.pump();
      expect(downloads, 2);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      final bytes = base64Decode(pixel);
      repaired.complete(bytes);
      await tester.pumpAndSettle();
      expect(find.text('图片暂时无法预览，可重新加载或保存后打开'), findsNothing);
      expect(find.byType(Image), findsOneWidget);
      expect(await session.fileForSave(photo), same(bytes));
    } finally {
      if (!repaired.isCompleted) repaired.complete(base64Decode(pixel));
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets(
    'image preview starts at viewport resolution and sharpens after zoom',
    (tester) async {
      const widePng =
          'iVBORw0KGgoAAAANSUhEUgAAAZAAAADIAQAAAADubopPAAAAIUlEQVR4nO3BMQEAAADCoPVPbQ0PoAAAAAAAAAAAAIAXAyfYAAEIK90SAAAAAElFTkSuQmCC';
      final bytes = base64Decode(widePng);
      var downloads = 0;
      final mail = detail(files: [photo]);
      final session = MailMediaSession(
        mail,
        loadAttachment: (_) async {
          downloads++;
          return bytes;
        },
      );
      await media(tester, mail, session, width: 320);
      await tester.tap(find.byType(Image));
      await tester.pumpAndSettle();
      final image = find.descendant(
        of: find.byType(AttachmentPreview),
        matching: find.byType(Image),
      );
      final initial = tester.widget<Image>(image);
      expect((initial.image as ResizeImage).width, 320);
      expect(initial.gaplessPlayback, isTrue);
      Future<int?> decodedWidth() async {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pumpAndSettle();
        return tester
            .widget<RawImage>(
              find.descendant(of: image, matching: find.byType(RawImage)),
            )
            .image
            ?.width;
      }

      expect(await decodedWidth(), 320);

      final viewer = tester.widget<InteractiveViewer>(
        find.byType(InteractiveViewer),
      );
      viewer.transformationController!.value = Matrix4.diagonal3Values(2, 2, 1);
      viewer.onInteractionEnd?.call(ScaleEndDetails());
      await tester.pumpAndSettle();
      final zoomed = tester.widget<Image>(image).image as ResizeImage;
      expect(zoomed.width, 3200);
      expect(await decodedWidth(), 400);
      expect((zoomed.imageProvider as MemoryImage).bytes, same(bytes));
      expect(downloads, 1);
    },
  );

  testWidgets(
    'images in chat open a zoomable in-app preview using the same bytes',
    (tester) async {
      var requests = 0;
      final mail = detail(files: [photo]);
      final session = MailMediaSession(
        mail,
        loadAttachment: (_) async {
          requests++;
          return base64Decode(pixel);
        },
      );
      await media(tester, mail, session);
      await tester.runAsync(
        () async => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsOneWidget);
      await tester.tap(find.byType(Image));
      await tester.pumpAndSettle();
      expect(find.byType(AttachmentPreview), findsOneWidget);
      expect(find.byType(InteractiveViewer), findsOneWidget);
      await tester.runAsync(
        () async => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();
      final decoded = tester.widget<RawImage>(
        find.descendant(
          of: find.byType(AttachmentPreview),
          matching: find.byType(RawImage),
        ),
      );
      expect(decoded.image, isNotNull);
      expect(
        decoded.image!.width,
        1,
      ); // Small images are not needlessly upscaled.
      expect(find.byTooltip('保存附件'), findsOneWidget);
      expect(requests, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'original mail reuses image bytes from chat when viewing and saving',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final requests = <List<String>>[];
      var saveRequests = 0;
      const fileSelector = MethodChannel('plugins.flutter.io/file_selector');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(fileSelector, (call) async {
        expect(call.method, 'getSavePath');
        expect(call.arguments['suggestedName'], 'logo.png');
        saveRequests++;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(fileSelector, null));
      final summary = {...messageJson, 'unread': false};
      final state = testState(
        withAccount: true,
        entryFixtures: [
          {
            ...incomingEntryJson,
            'summary': summary,
            'detail': {
              ...incomingDetailJson,
              'summary': summary,
              'bodyHtml':
                  '<p>内嵌图</p><img src="cid:logo@test">'
                  '<img src="data:image/png;base64,$pixel">',
              'attachments': [
                {
                  'part': '1',
                  'name': 'logo.png',
                  'contentType': 'image/png',
                  'size': 68,
                  'contentId': 'logo@test',
                  'inline': false,
                  'downloadMessageId': 'actual-locator',
                },
              ],
            },
          },
        ],
        attachmentBytes: base64Decode(pixel),
        onAttachmentRequest: (request) =>
            requests.add(request.url.pathSegments),
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      await tester.pumpWidget(MailIsleApp(state: state, autoSync: false));
      await tester.tap(find.text('测试发件人'));
      await tester.pumpAndSettle();
      final thumbnails = find.descendant(
        of: find.byType(ChatMailMedia),
        matching: find.byType(Image),
      );
      expect(thumbnails, findsNWidgets(2));
      final thumbnail =
          tester.widget<Image>(thumbnails.last).image as ResizeImage;
      final embeddedBytes = (thumbnail.imageProvider as MemoryImage).bytes;
      expect(requests, [
        ['api', 'v1', 'messages', 'actual-locator', 'attachments', '1'],
      ]);

      await tester.tap(find.text('原始邮件'));
      await tester.pumpAndSettle();
      final originals = find.descendant(
        of: find.byType(MessageReader),
        matching: find.byType(Image),
      );
      expect(originals, findsNWidgets(2));
      final embedded =
          tester.widget<Image>(originals.last).image as ResizeImage;
      expect(
        (embedded.imageProvider as MemoryImage).bytes,
        same(embeddedBytes),
      );
      expect(requests, hasLength(1));
      await tester.tap(find.byTooltip('下载或保存附件'));
      await tester.pumpAndSettle();
      expect(saveRequests, 1);
      expect(requests, hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );

  test('removing an account aborts only its shared attachment downloads', () async {
    final release = Completer<void>();
    final started = <String>[], aborted = <String>[];
    final other = {...accountJson, 'id': 'kept'};
    final bytes = base64Decode(pixel);
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..accounts = [
        MailAccount.fromJson(accountJson),
        MailAccount.fromJson(other),
      ]
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          final path = request.url.pathSegments;
          if (path.last == 'accounts' || path.last == 'conversations') {
            final response = jsonResponse(path.last == 'accounts' ? [other] : []);
            return http.StreamedResponse(Stream.value(response.bodyBytes), 200);
          }
          final id = path[3];
          started.add(id);
          final abort = (request as http.AbortableRequest).abortTrigger!;
          await Future.any<void>([
            abort.then((_) => aborted.add(id)),
            release.future,
          ]);
          if (aborted.contains(id)) {
            throw http.RequestAbortedException(request.url);
          }
          return http.StreamedResponse(Stream.value(bytes), 200);
        }),
      );
    addTearDown(state.dispose);
    MailDetail mail(String id) => MailDetail(
      MailSummary.fromJson({...messageJson, 'accountId': id, 'id': id}),
      const [],
      const [],
      '',
      null,
      const [photo],
      null,
    );
    final preview = state.mediaSession(mail('account')).file(photo)..ignore();
    final save = state.mediaSession(mail('account')).fileForSave(photo)..ignore();
    final kept = state.mediaSession(mail('kept')).fileForSave(photo)..ignore();
    try {
      await Future<void>.delayed(Duration.zero);
      expect(started, ['account', 'kept']);
      await state.refresh(sync: false);
      expect(aborted, ['account']);
      final removed = throwsA(
        isA<ApiFailure>().having((e) => e.message, 'message', '此邮箱连接已移除'),
      );
      await Future.wait([
        expectLater(preview, removed),
        expectLater(save, removed),
      ]);
    } finally {
      release.complete();
    }
    expect(await kept, bytes);
    expect(started, ['account', 'kept']);
  });

  test('ending a session aborts a shared attachment download', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    var requests = 0, aborted = false;
    final state = AppState(MemoryStorage())
      ..authenticated = true
      ..api = ApiClient(
        'https://mail.example.test',
        client: MockClient.streaming((request, _) async {
          requests++;
          if (!started.isCompleted) started.complete();
          final abort = (request as http.AbortableRequest).abortTrigger!;
          await Future.any<void>([
            abort.then((_) => aborted = true),
            release.future,
          ]);
          if (aborted) throw http.RequestAbortedException(request.url);
          return http.StreamedResponse(Stream.value(base64Decode(pixel)), 200);
        }),
      );
    addTearDown(state.dispose);
    final preview = state.mediaSession(detail(files: [photo])).file(photo);
    final save = state.mediaSession(detail(files: [photo])).fileForSave(photo);
    final sessionEnded = throwsA(
      isA<ApiFailure>().having((e) => e.message, 'message', '登录状态已改变'),
    );
    final failures = Future.wait([
      expectLater(preview, sessionEnded),
      expectLater(save, sessionEnded),
    ]);
    try {
      await started.future;
      expect(requests, 1);
      await state.logout(remote: false);
      await Future<void>.delayed(Duration.zero);
      expect(aborted, isTrue);
      await failures;
    } finally {
      release.complete();
      await failures;
    }
  });

  test(
    'relogin creates a fresh attachment session for the same mail object',
    () async {
      var requests = 0;
      final bytes = base64Decode(pixel);
      final state = testState(
        withAccount: true,
        attachmentBytes: bytes,
        onAttachmentRequest: (_) => requests++,
      );
      addTearDown(state.dispose);
      await state.start();
      await state.authenticate('tester', 'fixture-password');
      final mail = detail(files: [photo]);
      final first = state.mediaSession(mail);
      expect(await first.file(photo), bytes);
      expect(state.mediaSession(mail), same(first));

      await state.logout(remote: false);
      await state.authenticate('tester', 'fixture-password');
      final second = state.mediaSession(mail);
      expect(second, isNot(same(first)));
      expect(await second.file(photo), bytes);
      expect(requests, 2);
    },
  );

  testWidgets(
    'showing external images keeps the initial attachment thumbnails',
    (tester) async {
      final files = [
        for (var i = 0; i < 7; i++)
          MailAttachment('photo-$i', '图 $i.png', 'image/png', 68),
      ];
      final mail = detail(
        html: [
          for (var i = 0; i < 7; i++)
            '<img src="https://example.test/image-$i.png">',
        ].join(),
        files: files,
      );
      final bytes = base64Decode(pixel);
      final downloads = <MailAttachment>[];
      var externalDownloads = 0;
      final session = MailMediaSession(
        mail,
        loadAttachment: (file) async {
          downloads.add(file);
          return bytes;
        },
        loadExternal: (_) async {
          externalDownloads++;
          return bytes;
        },
      );
      await media(tester, mail, session);
      final attachments = find.byWidgetPredicate(
        (widget) => widget is MailImageView && widget.image.attachment != null,
      );
      expect(attachments, findsNWidgets(6));
      expect(downloads, files.take(6));
      expect(externalDownloads, 0);

      await tester.tap(find.text('加载 7 张外部图片'));
      await tester.pumpAndSettle();
      expect(attachments, findsNWidgets(6));
      expect(downloads, files.take(6));
      expect(externalDownloads, 6);

      final more = find.text('显示其余 2 张图片');
      await tester.ensureVisible(more);
      await tester.tap(more);
      await tester.pumpAndSettle();
      expect(attachments, findsNWidgets(7));
      expect(downloads, files);
      expect(externalDownloads, 7);
    },
  );

  testWidgets(
    'remote image consent works inside chat, without navigating to original',
    (tester) async {
      var requests = 0;
      final downloads = <String>[];
      const broken = MailAttachment('broken', '坏图.png', 'image/png', 68);
      final mail = detail(
        html: '<img src="https://example.test/image.png">',
        files: [photo, broken],
      );
      final session = MailMediaSession(
        mail,
        loadAttachment: (file) async {
          downloads.add(file.part);
          if (file == broken) throw const ApiFailure('下载失败');
          return base64Decode(pixel);
        },
        loadExternal: (_) async {
          requests++;
          return base64Decode(pixel);
        },
      );
      await media(tester, mail, session);
      expect(requests, 0);
      expect(downloads, [photo.part, broken.part]);
      expect(find.byType(Image), findsOneWidget);
      final thumbnail = find.byWidgetPredicate(
        (widget) => widget is MailImageView && widget.image.attachment == photo,
      );
      final previous = tester.state(thumbnail);
      await tester.tap(find.text('加载 1 张外部图片'));
      await tester.pumpAndSettle();
      await tester.runAsync(
        () async => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();
      expect(requests, 1);
      expect(downloads, [photo.part, broken.part]);
      expect(tester.state(thumbnail), same(previous));
      expect(find.byType(Image), findsNWidgets(2));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'actual chat bubble opens text attachment through authenticated API, not original callback',
    (tester) async {
      var requests = 0, originals = 0;
      final state = testState(
        withAccount: true,
        attachmentBytes: utf8.encode('这是附件中的中文正文'),
        onAttachmentRequest: (request) {
          requests++;
          expect(request.headers['Authorization'], 'Bearer test-session');
        },
      );
      await state.start();
      await state.authenticate('tester', 'test-password-long');
      final mail = detail(files: [textFile]);
      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: state,
          child: MaterialApp(
            home: Scaffold(
              body: ChatBubble(
                entry: ChatEntry.fromJson(incomingEntryJson),
                future: Future.value(mail),
                onOriginal: () => originals++,
                onRetry: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(requests, 0);
      final text = find.text('这是附件中的中文正文');
      await tester.tap(find.text('说明.txt'));
      await tester.pumpAndSettle();
      expect(text, findsOneWidget);
      final firstPreview = tester.widget<Text>(text).data;
      expect(find.byType(SelectionArea), findsOneWidget);
      expect(originals, 0);
      expect(requests, 1);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(ChatBubble), findsOneWidget);
      await tester.tap(find.text('说明.txt'));
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(text).data, same(firstPreview));
      expect(requests, 1);
      expect(tester.takeException(), isNull);
    },
  );

  for (final saveFirst in [false, true]) {
    testWidgets(
      'cached attachment text is visible on the first frame ($saveFirst)',
      (tester) async {
        const text = '已下载的附件正文';
        var downloads = 0;
        final session = MailMediaSession(
          detail(files: [textFile]),
          loadAttachment: (_) async {
            downloads++;
            return Uint8List.fromList(utf8.encode(text));
          },
        );
        await (saveFirst
            ? session.fileForSave(textFile)
            : session.file(textFile));
        await tester.pumpWidget(
          MaterialApp(
            home: AttachmentPreview(session: session, attachment: textFile),
          ),
        );
        expect(find.text(text), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(downloads, 1);
      },
    );
  }

  testWidgets(
    'an attachment starts downloading before the preview route builds',
    (tester) async {
      final response = Completer<Uint8List>();
      var downloads = 0;
      final mail = detail(files: [textFile]);
      final session = MailMediaSession(
        mail,
        loadAttachment: (_) {
          downloads++;
          return response.future;
        },
      );
      await media(tester, mail, session);
      expect(downloads, 0);

      await tester.tap(find.text(textFile.name));
      expect(downloads, 1);
      expect(find.byType(AttachmentPreview), findsNothing);
      response.completeError(const ApiFailure('预览下载超时'));
      await tester.idle();
      await tester.pumpAndSettle();

      expect(find.text('预览下载超时'), findsOneWidget);
      expect(downloads, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'closing an attachment preview cancels only its unused download',
    (tester) async {
      final responses = <Completer<http.StreamedResponse>>[];
      final aborted = <int>[];
      final state = AppState(MemoryStorage())
        ..authenticated = true
        ..api = ApiClient(
          'https://mail.example.test',
          client: MockClient.streaming((request, _) {
            final index = responses.length;
            final response = Completer<http.StreamedResponse>();
            responses.add(response);
            final abort = (request as http.AbortableRequest).abortTrigger!;
            unawaited(
              abort.then((_) {
                if (!response.isCompleted) {
                  aborted.add(index);
                  response.completeError(
                    http.RequestAbortedException(request.url),
                  );
                }
              }),
            );
            return response.future;
          }),
        );
      addTearDown(state.dispose);
      final mail = detail(files: [textFile]);
      await media(tester, mail, state.mediaSession(mail));

      Future<void> openPreview() async {
        await tester.tap(find.text(textFile.name));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(AttachmentPreview), findsOneWidget);
      }

      Future<void> closePreview(
        List<int> expectedAborts, {
        VoidCallback? duringExit,
        bool textWasVisible = false,
      }) async {
        await tester.pageBack();
        await tester.pump();
        expect(
          find.byType(AttachmentPreview, skipOffstage: false),
          findsOneWidget,
        );
        expect(aborted, expectedAborts);
        duringExit?.call();
        await tester.pump(const Duration(milliseconds: 10));
        expect(find.text('附件下载失败，请检查网络后重试', skipOffstage: false), findsNothing);
        expect(
          find.text('完整附件', skipOffstage: false),
          textWasVisible ? findsOneWidget : findsNothing,
        );
        await tester.pumpAndSettle();
        expect(find.byType(AttachmentPreview), findsNothing);
      }

      await openPreview();
      expect(responses, hasLength(1));
      await closePreview([0]);

      await openPreview();
      expect(responses, hasLength(2));
      responses.last.completeError(http.ClientException('fixture offline'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('重新加载'));
      await tester.pump();
      expect(responses, hasLength(3));
      await closePreview([0, 2]);

      await openPreview();
      expect(responses, hasLength(4));
      final saving = state
          .mediaSession(detail(files: [textFile]))
          .fileForSave(textFile);
      final bytes = Uint8List.fromList(utf8.encode('完整附件'));
      await closePreview(
        [0, 2],
        duringExit: () => responses.last.complete(
          http.StreamedResponse(Stream.value(bytes), 200),
        ),
      );
      expect(await saving, bytes);
      await openPreview();
      expect(find.text('完整附件'), findsOneWidget);
      await closePreview([0, 2], textWasVisible: true);
      expect(responses, hasLength(4));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final preview in [false, true]) {
    testWidgets(
      'an unfinished save stops after ${preview ? 'preview' : 'reader'} pop',
      (tester) async {
        final response = Completer<http.StreamedResponse>();
        var downloads = 0, saveDialogs = 0;
        var aborted = false;
        const fileSelector = MethodChannel('plugins.flutter.io/file_selector');
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(fileSelector, (_) async {
          saveDialogs++;
          return null;
        });
        addTearDown(
          () => messenger.setMockMethodCallHandler(fileSelector, null),
        );
        final state = AppState(MemoryStorage())
          ..authenticated = true
          ..api = ApiClient(
            'https://mail.example.test',
            client: MockClient.streaming((request, _) {
              downloads++;
              final abort = (request as http.AbortableRequest).abortTrigger!;
              unawaited(
                abort.then((_) {
                  if (response.isCompleted) return;
                  aborted = true;
                  response.completeError(
                    http.RequestAbortedException(request.url),
                  );
                }),
              );
              return response.future;
            }),
          );
        addTearDown(state.dispose);
        final mail = detail(files: [textFile]);
        await tester.pumpWidget(
          ChangeNotifierProvider<AppState>.value(
            value: state,
            child: MaterialApp(
              home: Builder(
                builder: (context) => TextButton(
                  onPressed: () {
                    if (preview) {
                      showAttachmentPreview(
                        context,
                        state.mediaSession(mail),
                        attachment: textFile,
                      );
                    } else {
                      Navigator.push(
                        context,
                        MaterialPageRoute<void>(
                          builder: (_) => Scaffold(
                            appBar: AppBar(),
                            body: MessageReader(future: Future.value(mail)),
                          ),
                        ),
                      );
                    }
                  },
                  child: const Text('打开'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.byTooltip(preview ? '保存附件' : '下载或保存附件'));
        await tester.pump();
        expect(downloads, 1);

        await tester.pageBack();
        await tester.pump();
        expect(
          find.byType(
            preview ? AttachmentPreview : MessageReader,
            skipOffstage: false,
          ),
          findsOneWidget,
        );
        await tester.pumpAndSettle();
        expect(aborted, isTrue);
        expect(saveDialogs, 0);
      },
      variant: const TargetPlatformVariant({TargetPlatform.macOS}),
    );
  }

  testWidgets(
    'saving after a preview error retries the download and restores the preview',
    (tester) async {
      var downloads = 0, saveDialogs = 0;
      final retry = Completer<Uint8List>();
      const fileSelector = MethodChannel('plugins.flutter.io/file_selector');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(fileSelector, (call) async {
        expect(call.method, 'getSavePath');
        expect(call.arguments['suggestedName'], textFile.name);
        saveDialogs++;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(fileSelector, null));
      final session = MailMediaSession(
        detail(files: [textFile]),
        loadAttachment: (_) async {
          if (++downloads == 1) throw const ApiFailure('附件下载超时');
          return retry.future;
        },
      );
      await tester.pumpWidget(
        MaterialApp(
          home: AttachmentPreview(session: session, attachment: textFile),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('附件下载超时'), findsOneWidget);

      await tester.tap(find.byTooltip('保存附件'));
      await tester.pump();
      expect(downloads, 2);
      expect(find.text('附件下载超时'), findsNothing);
      expect(saveDialogs, 0);
      retry.complete(Uint8List.fromList(utf8.encode('重试取回的正文')));
      await tester.pumpAndSettle();
      expect(downloads, 2);
      expect(saveDialogs, 1);
      expect(find.text('重试取回的正文'), findsOneWidget);
      expect(find.text('附件下载超时'), findsNothing);

      await tester.tap(find.byTooltip('保存附件'));
      await tester.pumpAndSettle();
      expect(downloads, 2);
      expect(saveDialogs, 2);
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );

  testWidgets(
    'saving an oversized attachment keeps its preview limit visible',
    (tester) async {
      var downloads = 0, saveDialogs = 0;
      final fullFile = Uint8List(maxMailMediaBytes + 1);
      final saving = Completer<Uint8List>();
      const fileSelector = MethodChannel('plugins.flutter.io/file_selector');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(fileSelector, (call) async {
        expect(call.method, 'getSavePath');
        expect(call.arguments['suggestedName'], textFile.name);
        saveDialogs++;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(fileSelector, null));
      final session = MailMediaSession(
        detail(files: [textFile]),
        loadAttachment: (_) async =>
            ++downloads == 1 ? fullFile : saving.future,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: AttachmentPreview(session: session, attachment: textFile),
        ),
      );
      await tester.pumpAndSettle();
      final limit = find.textContaining('文件超过预览限制');
      expect(limit, findsOneWidget);
      try {
        await tester.tap(find.byTooltip('保存附件'));
        await tester.pump();
        expect(downloads, 2);
        expect(limit, findsOneWidget);
        expect(find.text('重新加载'), findsNothing);
        expect(saveDialogs, 0);
      } finally {
        saving.complete(fullFile);
        await tester.pumpAndSettle();
      }
      expect(saveDialogs, 1);
      expect(limit, findsOneWidget);
      expect(downloads, 2);
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );

  testWidgets(
    'unsupported office file offers open/save without opening original mail',
    (tester) async {
      var downloads = 0, saveDialogs = 0;
      const fileSelector = MethodChannel('plugins.flutter.io/file_selector');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(fileSelector, (call) async {
        expect(call.method, 'getSavePath');
        expect(call.arguments['suggestedName'], '会议.docx');
        saveDialogs++;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(fileSelector, null));
      const file = MailAttachment(
        '5',
        '会议.docx',
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
        123,
      );
      final mail = detail(files: [file]);
      final session = MailMediaSession(
        mail,
        loadAttachment: (_) async {
          downloads++;
          return Uint8List.fromList([1, 2, 3]);
        },
      );
      await media(tester, mail, session);
      await tester.tap(find.text('会议.docx'));
      await tester.pumpAndSettle();
      expect(find.text('此类型暂不支持内嵌预览'), findsOneWidget);
      expect(find.text('用其他应用打开'), findsOneWidget);
      expect(find.byTooltip('保存附件'), findsOneWidget);
      expect(downloads, 0);
      for (var attempt = 0; attempt < 2; attempt++) {
        await tester.tap(find.byTooltip('保存附件'));
        await tester.pumpAndSettle();
      }
      expect(downloads, 1);
      expect(saveDialogs, 2);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.macOS}),
  );

  testWidgets('media layout remains usable at narrow widths with large text', (
    tester,
  ) async {
    final mail = detail(files: [photo, textFile]);
    final session = MailMediaSession(
      mail,
      loadAttachment: (_) async => base64Decode(pixel),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.8)),
          child: Scaffold(
            body: SizedBox(
              width: 160,
              child: ChatMailMedia(mail: mail, session: session),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('PDF attachment opens and renders locally with PDFium', (
    tester,
  ) async {
    Pdfrx.cacheDirectoryPath = Directory.systemTemp.path;
    // flutter test generates the native asset in its hook outputs; PDFium's
    // JIT fallback still reads dart run's older native_assets.yaml.
    // Use the already downloaded host library, without shipping a test binary.
    if (Platform.isMacOS || Platform.isLinux || Platform.isWindows) {
      final platform = Platform.isMacOS
          ? 'mac'
          : Platform.isLinux
          ? 'linux'
          : 'win';
      final library = Platform.isMacOS
          ? 'libpdfium.dylib'
          : Platform.isLinux
          ? 'libpdfium.so'
          : 'pdfium.dll';
      final arch = switch (Abi.current()) {
        Abi.macosArm64 || Abi.linuxArm64 || Abi.windowsArm64 => 'arm64',
        Abi.linuxArm => 'arm',
        Abi.linuxIA32 || Abi.windowsIA32 => 'x86',
        _ => 'x64',
      };
      final outputs = Directory('.dart_tool/hooks_runner/pdfium_dart')
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('/output.json'));
      for (final output in outputs) {
        final metadata = jsonDecode(output.readAsStringSync()) as Map;
        for (final asset in metadata['assets'] as List? ?? []) {
          final encoding = asset['encoding'] as Map;
          if (encoding['id'] == 'package:pdfium_dart/libpdfium' &&
              (encoding['file'] as String).endsWith(
                '/$platform-$arch/$library',
              ) &&
              File(encoding['file'] as String).existsSync()) {
            Pdfrx.pdfiumModulePath = encoding['file'] as String;
          }
        }
      }
    }
    final bytes = File('test/fixtures/preview.pdf').readAsBytesSync();
    final mail = detail(files: [pdfFile]);
    final download = Completer<Uint8List>();
    var downloads = 0;
    final session = MailMediaSession(
      mail,
      loadAttachment: (_) {
        downloads++;
        return download.future;
      },
    );
    await media(tester, mail, session);
    await tester.tap(find.text('预览.pdf'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    try {
      expect(find.byType(PdfViewer), findsNothing);
      expect(Pdfrx.loadAsset, isNotNull);
    } finally {
      download.complete(bytes);
    }
    // Native decoding is asynchronous outside the widget fake clock.
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () async => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump(const Duration(milliseconds: 100));
      final viewer = tester
          .widgetList<PdfViewer>(find.byType(PdfViewer))
          .firstOrNull;
      if (viewer == null) continue;
      if (viewer.controller!.isReady) break;
    }
    final viewer = tester.widget<PdfViewer>(find.byType(PdfViewer));
    expect(viewer.controller!.isReady, isTrue);
    expect(viewer.controller!.pageCount, 1);
    await tester.runAsync(() async {
      final document = await PdfDocument.openData(bytes);
      expect(document.pages.length, 1);
      final rendered = await document.pages.first.render();
      expect(rendered, isNotNull);
      expect(rendered!.pixels, isNotEmpty);
      rendered.dispose();
      await document.dispose();
    });
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      MaterialApp(
        home: AttachmentPreview(session: session, attachment: pdfFile),
      ),
    );
    expect(find.byType(PdfViewer), findsOneWidget);
    expect(downloads, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}
