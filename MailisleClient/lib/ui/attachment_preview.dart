import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../app_state.dart';
import '../mail_media.dart';
import '../models.dart';
import '../platform/attachment_files.dart' as platform;
import 'pdf_attachment_body.dart' deferred as pdf;
import 'theme.dart';

final _textPreviews = Expando<({String? text, bool truncated})>();
Future<void>? _pdfPreparation;
bool _pdfPrepared = false;

Future<void>? _preparePdf() {
  // A warmed-up engine needs no asynchronous readiness check.
  if (_pdfPrepared) return null;
  return _pdfPreparation ??= pdf
      .loadLibrary()
      .then((_) => pdf.preparePdfAttachment())
      .then<void>((_) {
        _pdfPrepared = true;
      })
      .whenComplete(() {
        _pdfPreparation = null;
      });
}

({String? text, bool truncated}) _decodeTextPreview(Uint8List bytes) {
  try {
    return decodeAttachmentTextPreview(bytes);
  } on FormatException {
    return (text: null, truncated: false);
  }
}

Future<bool> saveMailAttachment(
  BuildContext context,
  Uint8List bytes,
  String name,
  String mime,
) async {
  final filename = safeAttachmentName(name);
  if (!kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform.name == 'ohos')) {
    final file = XFile.fromData(bytes, name: filename, mimeType: mime);
    final box = context.findRenderObject() as RenderBox?;
    await SharePlus.instance.share(
      ShareParams(
        files: [file],
        fileNameOverrides: [filename],
        sharePositionOrigin: box == null
            ? null
            : box.localToGlobal(Offset.zero) & box.size,
      ),
    );
    return true;
  }
  final savedPath = await platform.saveAttachmentBytes(bytes, filename, mime);
  if (savedPath == null) return false;
  if (context.mounted) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 4),
        content: Text(trLocale('已保存：$filename', 'Saved: $filename')),
        action: kIsWeb
            ? null
            : SnackBarAction(
                label: trLocale('打开', 'Open'),
                onPressed: () {
                  unawaited(
                    platform.openSavedFile(savedPath, mime).catchError((_) {}),
                  );
                },
              ),
      ),
    );
  }
  return true;
}

Future<void> showAttachmentPreview(
  BuildContext context,
  MailMediaSession session, {
  MailAttachment? attachment,
  MailImageAsset? image,
  bool allowExternal = false,
}) {
  final closed = Completer<void>();
  void close() {
    if (!closed.isCompleted) closed.complete();
  }

  final bytes = _previewDownload(
    session,
    attachment,
    image,
    allowExternal,
    closed.future,
  );
  bytes?.ignore();
  final route = MaterialPageRoute<void>(
    builder: (_) => AttachmentPreview(
      session: session,
      attachment: attachment,
      image: image,
      allowExternal: allowExternal,
      initialBytes: bytes,
      downloadLifetime: closed,
    ),
  );
  unawaited(route.completed.whenComplete(close));
  return Navigator.push(context, route).whenComplete(close);
}

Future<Uint8List>? _previewDownload(
  MailMediaSession session,
  MailAttachment? attachment,
  MailImageAsset? image,
  bool allowExternal,
  Future<void> until,
) {
  if (image != null) {
    return session.image(image, allowExternal: allowExternal, until: until);
  }
  if (attachment == null ||
      attachmentKind(attachment) == AttachmentKind.other ||
      attachmentKind(attachment) == AttachmentKind.document) {
    return null;
  }
  return session.file(attachment, until: until);
}

class AttachmentPreview extends StatefulWidget {
  const AttachmentPreview({
    super.key,
    required this.session,
    this.attachment,
    this.image,
    this.allowExternal = false,
    this.initialBytes,
    this.downloadLifetime,
  }) : assert(attachment != null || image != null);
  final MailMediaSession session;
  final MailAttachment? attachment;
  final MailImageAsset? image;
  final bool allowExternal;
  final Future<Uint8List>? initialBytes;
  final Completer<void>? downloadLifetime;
  @override
  State<AttachmentPreview> createState() => _AttachmentPreviewState();
}

class _AttachmentPreviewState extends State<AttachmentPreview> {
  late final _downloadLifetime = widget.downloadLifetime ?? Completer<void>();
  Future<Uint8List>? _bytes;
  Future<Json>? _documentPreview;
  String? _documentCopyText;
  Uint8List? _initialData, _displayedBytes;
  bool _busy = false;
  bool _previewTooLarge = false;
  bool _highResolution = false;
  bool _pdfShown = false;
  final _transform = TransformationController();
  late final Future<void>? _pdfReady;
  MailAttachment? get _file => widget.attachment ?? widget.image?.attachment;
  String get _name =>
      _file?.name ??
      (widget.image!.label.isEmpty
          ? trLocale('邮件图片.png', 'mail-image.png')
          : widget.image!.label);
  String get _mime => _file?.contentType ?? 'image/png';
  AttachmentKind get _kind =>
      widget.image != null ? AttachmentKind.image : attachmentKind(_file!);
  @override
  void initState() {
    super.initState();
    if (_kind == AttachmentKind.pdf) {
      _pdfReady = _preparePdf();
      _pdfReady?.ignore();
    }
    _load(prestarted: widget.initialBytes);
    final image = widget.image;
    _initialData = image != null
        ? widget.session.cachedImagePreview(
            image,
            allowExternal: widget.allowExternal,
          )
        : (_kind == AttachmentKind.other || _kind == AttachmentKind.document)
        ? null
        : widget.session.cachedFilePreview(_file!);
  }

  void _loadDocumentPreview() {
    final file = _file;
    if (file == null) return;
    AppState? state;
    try {
      state = Provider.of<AppState>(context, listen: false);
    } catch (_) {
      state = null;
    }
    if (state == null) return;
    final msgId = file.downloadMessageId ?? widget.session.mail.summary.id;
    _documentPreview = state.api.attachmentPreview(msgId, file.part).then((data) {
      _documentCopyText = data['text'] as String?;
      return data;
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_kind == AttachmentKind.document && _documentPreview == null) {
      _loadDocumentPreview();
    }
  }

  void _load({Future<Uint8List>? prestarted}) {
    final bytes =
        prestarted ??
        _previewDownload(
          widget.session,
          widget.attachment,
          widget.image,
          widget.allowExternal,
          _downloadLifetime.future,
        );
    if (identical(_bytes, bytes)) return;
    _bytes = bytes;
    _previewTooLarge = false;
    unawaited(
      bytes?.then<void>(
        (_) {},
        onError: (Object error) {
          if (identical(_bytes, bytes)) {
            _previewTooLarge = error is MailPreviewLimitExceeded;
          }
        },
      ),
    );
  }

  @override
  void dispose() {
    if (!_downloadLifetime.isCompleted) _downloadLifetime.complete();
    _transform.dispose();
    super.dispose();
  }

  Future<void> _action(bool open) async {
    if (_busy) return;
    final file = _file;
    setState(() {
      _busy = true;
      if (file == null || !_previewTooLarge) _load();
    });
    try {
      final bytes = await (file != null
          ? widget.session.fileForSave(file, lifetime: _downloadLifetime)
          : _bytes!);
      if (!mounted || ModalRoute.of(context)?.isActive == false) return;
      final imageFile = file == null
          ? mailImageFile(widget.image!, bytes)
          : null;
      final name = imageFile?.name ?? _name, mime = imageFile?.mime ?? _mime;
      if (open) {
        await platform.openAttachmentBytes(bytes, name, mime);
      } else {
        await saveMailAttachment(context, bytes, name, mime);
      }
    } catch (error) {
      if (mounted && ModalRoute.of(context)?.isActive != false) {
        showError(context, error);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _imageFailure(Uint8List bytes) {
    final image =
        widget.image ??
        MailImageAsset('attachment:${_file!.part}', attachment: _file);
    final canRetry = image.attachment != null || image.external;
    return DefaultTextStyle.merge(
      style: const TextStyle(color: Colors.white),
      child: _failure(
        canRetry
            ? trLocale(
                '图片暂时无法预览，可重新加载或保存后打开',
                'Image preview unavailable. Reload or save to open.',
              )
            : trLocale(
                '此图片格式暂不能预览，请保存后打开',
                'This image format cannot be previewed. Save to open.',
              ),
        onRetry: canRetry
            ? () {
                widget.session.invalidateImagePreview(image, bytes);
                setState(() {
                  _initialData = null;
                  _load();
                });
              }
            : null,
      ),
    );
  }

  Widget _failure(String message, {VoidCallback? onRetry}) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.description_outlined, size: 44, color: muted),
          const SizedBox(height: 14),
          Text(message, textAlign: TextAlign.center),
          const SizedBox(height: 12),
          if (onRetry != null)
            TextButton(
              onPressed: _busy ? null : onRetry,
              child: Text(trLocale('重新加载', 'Reload')),
            ),
          if (_file != null && canOpenAttachment(_file!) && !kIsWeb)
            TextButton.icon(
              onPressed: _busy ? null : () => _action(true),
              icon: const Icon(Icons.open_in_new),
              label: Text(trLocale('用其他应用打开', 'Open with another app')),
            ),
          TextButton.icon(
            onPressed: _busy ? null : () => _action(false),
            icon: const Icon(Icons.download),
            label: Text(trLocale('保存附件', 'Save attachment')),
          ),
        ],
      ),
    ),
  );
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(_name, maxLines: 1, overflow: TextOverflow.ellipsis),
      actions: [
        if (_kind == AttachmentKind.image)
          IconButton(
            onPressed: () => _transform.value = Matrix4.identity(),
            tooltip: trLocale('还原大小', 'Reset zoom'),
            icon: const Icon(Icons.fit_screen),
          ),
        if (_kind == AttachmentKind.document)
          IconButton(
            onPressed: () async {
              final text = _documentCopyText;
              if (text == null || text.isEmpty) return;
              await Clipboard.setData(ClipboardData(text: text));
              if (!context.mounted) return;
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                SnackBar(
                  behavior: SnackBarBehavior.floating,
                  content: Text(trLocale('已复制文档文本', 'Copied document text')),
                ),
              );
            },
            tooltip: trLocale('复制全文', 'Copy extracted text'),
            icon: const Icon(Icons.copy_outlined),
          ),
        if (_file != null && canOpenAttachment(_file!) && !kIsWeb)
          IconButton(
            onPressed: _busy ? null : () => _action(true),
            tooltip: trLocale('用其他应用打开', 'Open with another app'),
            icon: const Icon(Icons.open_in_new),
          ),
        IconButton(
          onPressed: _busy ? null : () => _action(false),
          tooltip: trLocale('保存附件', 'Save attachment'),
          icon: _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.download_outlined),
        ),
      ],
    ),
    body: FutureBuilder<Uint8List>(
      key: ObjectKey(_bytes),
      future: _bytes,
      initialData: _initialData,
      builder: (context, snapshot) {
        final active = ModalRoute.of(context)?.isActive != false;
        // A shared save can finish while this preview animates out.
        if (active) _displayedBytes = snapshot.data;
        final bytes = _displayedBytes;
        if (snapshot.connectionState == ConnectionState.done &&
            snapshot.hasError &&
            active) {
          final error = snapshot.error;
          if (error is MailPreviewLimitExceeded && _file != null) {
            return _failure(
              trLocale('$error，可保存后查看', '$error. Save to view.'),
            );
          }
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text('${snapshot.error}', textAlign: TextAlign.center),
                ),
                TextButton(
                  onPressed: () {
                    setState(_load);
                  },
                  child: Text(trLocale('重新加载', 'Reload')),
                ),
              ],
            ),
          );
        }
        final kind = _kind;
        if (kind == AttachmentKind.document) {
          return _buildDocumentPreview(context);
        }
        if (bytes == null && kind != AttachmentKind.other) {
          return const Center(child: CircularProgressIndicator());
        }
        switch (kind) {
          case AttachmentKind.image:
            return ColoredBox(
              color: const Color(0xFF1F2528),
              child: SizedBox.expand(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    const maxSize = 3200;
                    final density = MediaQuery.devicePixelRatioOf(context)
                        .clamp(1.0, double.infinity);
                    int decodeSize(double size) => _highResolution
                        ? maxSize
                        : (size * density).ceil().clamp(1, maxSize);
                    return InteractiveViewer(
                      transformationController: _transform,
                      minScale: .5,
                      maxScale: 8,
                      onInteractionEnd: (_) {
                        if (!_highResolution &&
                            _transform.value.getMaxScaleOnAxis() > 1) {
                          setState(() => _highResolution = true);
                        }
                      },
                      child: Center(
                        child: Image(
                          image: ResizeImage(
                            MemoryImage(bytes!),
                            width: decodeSize(constraints.maxWidth),
                            height: decodeSize(constraints.maxHeight),
                            policy: ResizeImagePolicy.fit,
                          ),
                          fit: BoxFit.contain,
                          gaplessPlayback: true,
                          errorBuilder: (_, error, stack) =>
                              _imageFailure(bytes),
                        ),
                      ),
                    );
                  },
                ),
              ),
            );
          case AttachmentKind.pdf:
            Widget unavailable() => _failure(
              trLocale(
                'PDF 暂时无法预览，可保存或用其他应用打开',
                'PDF preview unavailable. Save or open with another app.',
              ),
            );
            return FutureBuilder<void>(
              future: _pdfReady,
              builder: (context, readiness) {
                if (readiness.hasError) return unavailable();
                if ((_pdfReady != null &&
                        readiness.connectionState != ConnectionState.done) ||
                    (!_pdfShown && ModalRoute.of(context)?.isActive == false)) {
                  return const Center(child: CircularProgressIndicator());
                }
                _pdfShown = true;
                return pdf.PdfAttachmentBody(
                  bytes: bytes!,
                  sourceName:
                      'mail:${widget.session.mail.summary.id}:${_file!.part}',
                  onUnavailable: unavailable,
                );
              },
            );
          case AttachmentKind.text:
            final (:text, :truncated) = _textPreviews[bytes!] ??=
                _decodeTextPreview(bytes);
            if (text == null) {
              return _failure(
                trLocale(
                  '此文本编码暂不支持，可保存或用其他应用打开',
                  'Unsupported text encoding. Save or open with another app.',
                ),
              );
            }
            return SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: SelectionArea(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (truncated)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Text(
                          trLocale(
                            '仅预览前 20 万字，保存后可查看完整文件。',
                            'Showing first 200,000 characters. Save to view the full file.',
                          ),
                          style: const TextStyle(color: muted),
                        ),
                      ),
                    Text(
                      text,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 14,
                        height: 1.6,
                      ),
                    ),
                  ],
                ),
              ),
            );
          case AttachmentKind.document:
            return _buildDocumentPreview(context);
          case AttachmentKind.other:
            return _failure(
              trLocale(
                '此类型暂不支持内嵌预览',
                'Inline preview is not supported for this file type',
              ),
            );
        }
      },
    ),
  );

  Widget _buildDocumentPreview(BuildContext context) {
    final future = _documentPreview;
    if (future == null) {
      return _failure(
        trLocale(
          '离线状态下无法在线解析 Office 文档，可保存后用其他应用打开',
          'Office preview requires server connection. Save or open with another app.',
        ),
      );
    }
    return FutureBuilder<Json>(
      future: future,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snap.hasError || snap.data == null) {
          return _failure(
            trLocale(
              '文档预览加载失败：${snap.error ?? ''}',
              'Failed to preview document: ${snap.error ?? ''}',
            ),
            onRetry: () => setState(() {
              _documentPreview = null;
              _loadDocumentPreview();
            }),
          );
        }
        final data = snap.data!;
        final format = (data['format'] as String? ?? 'text').toLowerCase();
        final text = data['text'] as String? ?? '';
        final truncated = data['truncated'] == true;
        final note = data['note'] as String?;
        if (text.isEmpty) {
          return _failure(
            note?.isNotEmpty == true
                ? note!
                : trLocale('文档中未提取到可显示的文本内容', 'No extractable text found in document'),
          );
        }
        if (format == 'xlsx') {
          return _buildSpreadsheetView(context, text, truncated: truncated);
        }
        return SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: SelectionArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (truncated)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(
                      trLocale(
                        '文档内容较长，仅预览前 32,000 字；保存附件可查看完整原文件。',
                        'Preview truncated at 32,000 characters. Save attachment to view full file.',
                      ),
                      style: const TextStyle(color: muted, fontSize: 12),
                    ),
                  ),
                Text(
                  text,
                  style: const TextStyle(fontSize: 14, height: 1.65),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildSpreadsheetView(
    BuildContext context,
    String text, {
    required bool truncated,
  }) {
    final sections = <({String title, List<List<String>> rows})>[];
    String currentTitle = trLocale('工作表', 'Sheet');
    var currentRows = <List<String>>[];
    for (final line in text.split('\n')) {
      if (line.startsWith('## ')) {
        if (currentRows.isNotEmpty) {
          sections.add((title: currentTitle, rows: currentRows));
          currentRows = <List<String>>[];
        }
        currentTitle = line.substring(3).trim();
      } else if (line.trim().isNotEmpty) {
        currentRows.add(line.split('\t'));
      }
    }
    if (currentRows.isNotEmpty) {
      sections.add((title: currentTitle, rows: currentRows));
    }
    if (sections.isEmpty) {
      return SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: SelectionArea(child: Text(text)),
      );
    }
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (truncated)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              trLocale(
                '表格内容较长，已截断预览；保存附件可查看完整原文件。',
                'Spreadsheet preview truncated. Save attachment to view full file.',
              ),
              style: const TextStyle(color: muted, fontSize: 12),
            ),
          ),
        for (final section in sections) ...[
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 8),
            child: Text(
              section.title,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: accentColor(context),
              ),
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Table(
              defaultColumnWidth: const IntrinsicColumnWidth(),
              border: TableBorder.all(color: borderLine(context)),
              children: [
                for (var r = 0; r < section.rows.length; r++)
                  TableRow(
                    decoration: r == 0
                        ? BoxDecoration(color: subtleBg(context))
                        : null,
                    children: [
                      for (final cell in section.rows[r])
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          child: SelectableText(
                            cell,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: r == 0
                                  ? FontWeight.w700
                                  : FontWeight.w400,
                            ),
                          ),
                        ),
                    ],
                  ),
              ],
            ),
          ),
          const SizedBox(height: 16),
        ],
      ],
    );
  }
}
