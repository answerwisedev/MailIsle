import 'dart:async';
import 'dart:convert';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute, kIsWeb;
import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;
import 'package:http/http.dart' as http;

import 'api_client.dart';
import 'locale.dart';
import 'models.dart';

const maxMailMediaBytes = 10 * 1024 * 1024;
MailPreviewLimitExceeded get _previewLimitExceeded =>
    MailPreviewLimitExceeded();
const _backgroundEmbeddedImageThreshold = 256 * 1024;
// The HTML parser also accepts the legacy <image> spelling.
final _imageTag = RegExp(
  r'<(?:img|image)(?=[\t\n\f\r />]|$)',
  caseSensitive: false,
);
final _mailDataImage = RegExp(
  r'^data:image/(png|jpeg|gif|webp);base64,',
  caseSensitive: false,
);
final _externalImageScheme = RegExp(r'^https?:', caseSensitive: false);
final _hiddenImageStyle = RegExp(
  r'(display\s*:\s*none|visibility\s*:\s*hidden)',
  caseSensitive: false,
);
final _tinyImageStyle = RegExp(
  r'(?:^|;)\s*(?:width|height)\s*:\s*(?:0|1)(?:px)?\s*(?:;|$)',
  caseSensitive: false,
);
final _imageCatalogs = Expando<List<MailImageAsset>>();
final _cidSource = RegExp(r'^cid:', caseSensitive: false);
final _inlineAttachments = Expando<Map<String, MailAttachment>>();

enum AttachmentKind { image, pdf, text, document, other }

String _attachmentExtension(String name) =>
    name.substring(name.lastIndexOf('.') + 1).toLowerCase();

AttachmentKind attachmentKind(MailAttachment file) {
  final contentType = file.contentType;
  final separator = contentType.indexOf(';');
  final mime =
      (separator < 0 ? contentType : contentType.substring(0, separator))
          .toLowerCase();
  final extension = _attachmentExtension(file.name);
  if (const {
        'image/png',
        'image/jpeg',
        'image/gif',
        'image/webp',
        'image/bmp',
      }.contains(mime) ||
      const {'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp'}.contains(extension)) {
    return AttachmentKind.image;
  }
  if (mime == 'application/pdf' || extension == 'pdf') {
    return AttachmentKind.pdf;
  }
  if (mime == 'application/vnd.openxmlformats-officedocument.wordprocessingml.document' ||
      mime == 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' ||
      extension == 'docx' ||
      extension == 'xlsx') {
    return AttachmentKind.document;
  }
  if (mime.startsWith('text/') ||
      const {
        'txt',
        'md',
        'csv',
        'tsv',
        'json',
        'xml',
        'log',
        'yaml',
        'yml',
        'ics',
        'vcf',
      }.contains(extension) ||
      mime == 'application/json' ||
      mime == 'application/xml') {
    return AttachmentKind.text;
  }
  return AttachmentKind.other;
}

String safeAttachmentName(String value) {
  final name = value.replaceAll(RegExp(r'[\x00-\x1f\x7f/\\:]'), '_').trim();
  return name.isEmpty || name == '.' || name == '..'
      ? 'attachment'
      : name.characters.take(150).toString();
}

String attachmentSize(int size) => size < 0
    ? trLocale('大小未知', 'Unknown size')
    : size < 1024
    ? '$size B'
    : size < 1024 * 1024
    ? '${(size / 1024).toStringAsFixed(1)} KB'
    : '${(size / 1024 / 1024).toStringAsFixed(1)} MB';
bool canOpenAttachment(MailAttachment file) => const {
  'pdf',
  'png',
  'jpg',
  'jpeg',
  'gif',
  'webp',
  'bmp',
  'txt',
  'md',
  'csv',
  'json',
  'doc',
  'docx',
  'xls',
  'xlsx',
  'ppt',
  'pptx',
  'rtf',
  'odt',
  'ods',
  'odp',
}.contains(_attachmentExtension(file.name));

class MailImageAsset {
  const MailImageAsset(this.source, {this.label = '', this.attachment});
  final String source, label;
  final MailAttachment? attachment;
  bool get external => isExternalMailImage(source);
  String get key => attachment?.part ?? source;
}

({String name, String mime}) mailImageFile(
  MailImageAsset image,
  Uint8List bytes,
) {
  final (extension, mime) = switch (bytes) {
    [0xff, 0xd8, 0xff, ...] => ('jpg', 'image/jpeg'),
    [0x89, 0x50, 0x4e, 0x47, ...] => ('png', 'image/png'),
    [0x47, 0x49, 0x46, ...] => ('gif', 'image/gif'),
    [0x42, 0x4d, ...] => ('bmp', 'image/bmp'),
    [0x52, 0x49, 0x46, 0x46, _, _, _, _, 0x57, 0x45, 0x42, 0x50, ...] => (
      'webp',
      'image/webp',
    ),
    _ => ('bin', 'application/octet-stream'),
  };
  final label = image.label.trim().isEmpty
      ? trLocale('邮件图片', 'Email image')
      : image.label;
  final name =
      label.toLowerCase().endsWith('.$extension') ||
          (extension == 'jpg' && label.toLowerCase().endsWith('.jpeg'))
      ? label
      : '$label.$extension';
  return (name: safeAttachmentName(name), mime: mime);
}

bool isExternalMailImage(String source) {
  if (!_externalImageScheme.hasMatch(source)) return false;
  final uri = Uri.tryParse(source);
  return uri != null &&
      uri.hasAuthority &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty;
}

bool isMailDataImage(String source) => _mailDataImage.hasMatch(source);

Uint8List _decodeEmbeddedImage(String source) {
  final match = _mailDataImage.firstMatch(source);
  if (match == null) {
    throw ApiFailure(trLocale('图片地址不可用', 'Image URL is unavailable'));
  }
  const marker = 'base64,';
  if (source.startsWith(marker, match.end - marker.length)) {
    try {
      return base64.decoder.convert(source, match.end);
    } on FormatException {
      // The URI parser also handles escaped payloads and missing padding.
    }
  }
  return UriData.parse(source).contentAsBytes();
}

bool isHiddenMailImage(dom.Element image) {
  dom.Element? element = image;
  while (element != null) {
    if (element.attributes.containsKey('hidden') ||
        _hiddenImageStyle.hasMatch(element.attributes['style'] ?? '')) {
      return true;
    }
    element = element.parent;
  }
  for (final name in ['width', 'height']) {
    final number = double.tryParse(image.attributes[name] ?? '');
    if (number != null && number <= 1) return true;
  }
  return _tinyImageStyle.hasMatch(image.attributes['style'] ?? '');
}

List<dom.Element> _mailImageElements(
  String? source,
  dom.DocumentFragment? parsedHtml,
) => source == null || !_imageTag.hasMatch(source)
    ? const []
    : parsedHtml?.querySelectorAll('img') ??
          html.parse(source).getElementsByTagName('img');

List<MailImageAsset> mailImages(
  MailDetail mail, {
  dom.DocumentFragment? parsedHtml,
}) => _imageCatalogs[mail] ??= _collectMailImages(
  mail,
  // The current server sends sanitized body fragments. Older mail can have
  // document-level markup and must keep the original document parser.
  mail.contentVersion == mailContentVersion ? parsedHtml : null,
);

bool reuseMailImages(MailDetail mail, {required MailDetail from}) {
  final cached = _imageCatalogs[from];
  if (cached == null ||
      mail.contentVersion != from.contentVersion ||
      mail.bodyHtml != from.bodyHtml) {
    return false;
  }
  final files = mail.attachments;
  final previous = from.attachments;
  if (!identical(files, previous)) {
    if (files.length != previous.length) return false;
    // The catalog follows attachment order, even when downloads can be reused.
    for (var i = 0; i < files.length; i++) {
      if (_attachmentProperties(files[i]) !=
          _attachmentProperties(previous[i])) {
        return false;
      }
    }
  }
  _imageCatalogs[mail] ??= cached;
  return identical(_imageCatalogs[mail], cached);
}

Object _attachmentProperties(MailAttachment file) => (
  file.part,
  file.name,
  file.contentType,
  file.size,
  file.contentId,
  file.inline,
  file.downloadMessageId,
);

MailAttachment? inlineMailAttachment(MailDetail mail, String source) {
  if (!_cidSource.hasMatch(source)) return null;
  final cid = Uri.tryParse(source)?.path;
  if (cid == null || cid.isEmpty) return null;
  var index = _inlineAttachments[mail];
  if (index == null) {
    index = <String, MailAttachment>{};
    for (final file in mail.attachments) {
      final id = file.contentId;
      if (id != null && id.isNotEmpty) index.putIfAbsent(id, () => file);
    }
    _inlineAttachments[mail] = index;
  }
  return index[cid];
}

List<MailImageAsset> _collectMailImages(
  MailDetail mail,
  dom.DocumentFragment? parsedHtml,
) {
  final result = <MailImageAsset>[];
  final keys = <String>{};
  final hiddenParts = <String>{};
  void add(MailImageAsset asset) {
    if (keys.add(asset.key)) result.add(asset);
  }

  for (final element in _mailImageElements(mail.bodyHtml, parsedHtml)) {
    final hidden = isHiddenMailImage(element);
    final source = element.attributes['src'] ?? '';
    final file = inlineMailAttachment(mail, source);
    if (file == null &&
        !isMailDataImage(source) &&
        !isExternalMailImage(source)) {
      continue;
    }
    if (hidden) {
      if (file != null) hiddenParts.add(file.part);
      continue;
    }
    add(
      MailImageAsset(
        source,
        label: element.attributes['alt'] ?? file?.name ?? '',
        attachment: file,
      ),
    );
  }
  for (final file in mail.attachments.where(
    (a) =>
        attachmentKind(a) == AttachmentKind.image &&
        !(a.inline && hiddenParts.contains(a.part)),
  )) {
    add(
      MailImageAsset(
        'attachment:${file.part}',
        label: file.name,
        attachment: file,
      ),
    );
  }
  return List.unmodifiable(result);
}

class MailPreviewLimitExceeded extends ApiFailure {
  MailPreviewLimitExceeded()
    : super(trLocale('文件超过预览限制（10 MB）', 'File exceeds preview limit (10 MB)'));
}

class MailAttachmentRequest {
  MailAttachmentRequest(Future<Uint8List> Function(Future<void>) start) {
    bytes = _completion.future.whenComplete(() {
      _detachReaders();
      _saveReaders.clear();
    });
    unawaited(
      Future.sync(() => start(_abort.future)).then<void>(
        (data) {
          if (!_completion.isCompleted) _completion.complete(data);
        },
        onError: (Object error, StackTrace stack) {
          if (!_completion.isCompleted) _completion.completeError(error, stack);
        },
      ),
    );
  }
  final _abort = Completer<void>();
  final _completion = Completer<Uint8List>();
  final _readers = <Future<void>, StreamSubscription<void>>{};
  final _saveReaders = <Completer<void>>{};
  bool _retained = false, _saving = false;
  late final Future<Uint8List> bytes;
  bool get cancelled => _abort.isCompleted;

  ApiFailure? rejectPreviewSize(int size) =>
      size > maxMailMediaBytes &&
          !_saving &&
          _saveReaders.every((reader) => reader.isCompleted)
      ? _previewLimitExceeded
      : null;

  void retainForSave(Completer<void>? lifetime) {
    if (_completion.isCompleted) return;
    if (lifetime == null) {
      _saving = true;
    } else {
      _saveReaders.add(lifetime);
    }
    retain(lifetime?.future);
  }

  void retain(Future<void>? until) {
    if (_completion.isCompleted || _retained) return;
    if (until == null) {
      _retained = true;
      _detachReaders();
    } else if (!_readers.containsKey(until)) {
      _readers[until] = until.asStream().listen(
        null,
        onError: (Object _, StackTrace _) {},
        onDone: () {
          _readers.remove(until);
          if (_readers.isEmpty && !_retained) cancel();
        },
      );
    }
  }

  void _detachReaders() {
    // An open view should not keep a finished download alive through its callback.
    for (final reader in _readers.values) {
      reader.cancel().ignore();
    }
    _readers.clear();
  }

  void cancel({ApiFailure? reason}) {
    if (_completion.isCompleted) return;
    _abort.complete();
    // Release readers even if the loader takes longer to acknowledge cancellation.
    _completion.completeError(
      reason ?? ApiFailure(trLocale('请求已取消', 'Request cancelled')),
    );
  }
}

class _MediaLoad {
  _MediaLoad(this.request, this.bytes);
  final MailAttachmentRequest request;
  final Future<Uint8List> bytes;
  Uint8List? previewBytes;
  late final Future<Uint8List> preview = bytes.then((data) {
    if (data.length > maxMailMediaBytes) {
      throw _previewLimitExceeded;
    }
    if (!request.cancelled) previewBytes = data;
    return data;
  });
}

class MailMediaSession {
  static const _maxThumbnailLoads = 4;

  MailMediaSession(
    MailDetail mail, {
    required Future<Uint8List> Function(MailAttachment) loadAttachment,
    Future<Uint8List> Function(Uri)? loadExternal,
  }) : this.withAttachmentRequests(
         mail,
         (file) => MailAttachmentRequest((_) => loadAttachment(file)),
         loadExternal,
       );

  MailMediaSession.withAttachmentRequests(
    this.mail,
    this._startAttachment, [
    this._loadExternal,
  ]);
  final MailDetail mail;
  final MailAttachmentRequest Function(MailAttachment) _startAttachment;
  final Future<Uint8List> Function(Uri)? _loadExternal;
  final _cache = <String, _MediaLoad>{};
  final _saveDownloads = <String, _MediaLoad>{};
  final _waitingThumbnails = <String, Set<void Function()>>{};
  final _activeThumbnails = <String, Object>{};
  // Keep only the most recent save-only download within the preview size limit.
  ({String key, Uint8List bytes})? _recentSave;

  bool _matchesMessage(MailDetail other) =>
      mail.summary.accountId == other.summary.accountId &&
      (mail.summary.id == other.summary.id ||
          (mail.messageId != null && mail.attachments.isNotEmpty)) &&
      mail.messageId == other.messageId &&
      mail.contentVersion == other.contentVersion &&
      mail.bodyHtml == other.bodyHtml;

  // A stored Sent attachment can keep its own URL after archival.
  static bool _matchesFile(
    MailAttachment previous,
    MailAttachment current,
    bool moved,
  ) =>
      (!moved || previous.downloadMessageId != null) &&
      _attachmentProperties(previous) == _attachmentProperties(current);

  bool matchesMedia(MailDetail other) {
    if (!_matchesMessage(other) ||
        mail.attachments.length != other.attachments.length) {
      return false;
    }
    final moved = mail.summary.id != other.summary.id;
    final previous = mail.attachments;
    final current = other.attachments;
    for (var i = 0; i < previous.length; i++) {
      final file = previous[i];
      if (file.part != current[i].part) {
        // Attachment downloads are keyed by part, independently of display order.
        final byPart = {
          for (final attachment in previous) attachment.part: attachment,
        };
        if (byPart.length != previous.length) return false;
        return current.every((attachment) {
          final saved = byPart.remove(attachment.part);
          return saved != null && _matchesFile(saved, attachment, moved);
        });
      }
      if (!_matchesFile(file, current[i], moved)) return false;
    }
    return true;
  }

  void reusePreviewsFrom(MailMediaSession previous) {
    if ((previous._cache.isEmpty && previous._recentSave == null) ||
        !previous._matchesMessage(mail)) {
      return;
    }
    // Data images belong to the unchanged HTML and do not depend on attachment locators.
    for (final entry in previous._cache.entries) {
      if (entry.value.previewBytes != null && isMailDataImage(entry.key)) {
        _cache[entry.key] = entry.value;
      }
    }
    final byPart = {
      for (final file in previous.mail.attachments) file.part: file,
    };
    final currentParts = {for (final file in mail.attachments) file.part};
    if (byPart.length != previous.mail.attachments.length ||
        currentParts.length != mail.attachments.length) {
      return;
    }
    final moved = previous.mail.summary.id != mail.summary.id;
    final recent = previous._recentSave;
    for (final file in mail.attachments) {
      final saved = byPart[file.part];
      if (saved == null || !_matchesFile(saved, file, moved)) continue;
      final key = _fileKey(file);
      final load = previous._cache[key];
      if (load != null && load.previewBytes != null) _cache[key] = load;
      if (recent?.key == key) _recentSave = recent;
    }
  }

  _MediaLoad _load(
    String key,
    MailAttachmentRequest Function() start,
    Future<void>? until,
  ) {
    var load = _cache[key];
    if (load == null || load.request.cancelled) {
      final request = start();
      void remove() {
        if (identical(_cache[key]?.request, request)) _cache.remove(key);
      }

      final bytes = request.bytes.then(
        (bytes) {
          if (bytes.length > maxMailMediaBytes) remove();
          return bytes;
        },
        onError: (Object error, StackTrace stack) {
          remove();
          Error.throwWithStackTrace(error, stack);
        },
      );
      _cache[key] = load = _MediaLoad(request, bytes);
    }
    load.request.retain(until);
    _resumeThumbnailsFor(key);
    return load;
  }

  String _fileKey(MailAttachment file) => 'part:${file.part}';

  Uint8List? cachedFilePreview(MailAttachment file) {
    final key = _fileKey(file);
    return _cache[key]?.previewBytes ?? _savedBytes(key);
  }

  Uint8List? cachedImagePreview(
    MailImageAsset image, {
    required bool allowExternal,
  }) {
    final attachment = image.attachment;
    if (attachment != null) return cachedFilePreview(attachment);
    if (image.external ? !allowExternal : !isMailDataImage(image.source)) {
      return null;
    }
    return _cache[image.source]?.previewBytes;
  }

  void invalidateImagePreview(MailImageAsset image, Uint8List failedBytes) {
    final attachment = image.attachment;
    final key = attachment == null ? image.source : _fileKey(attachment);
    if (identical(_cache[key]?.previewBytes, failedBytes)) _cache.remove(key);
    final saved = _recentSave;
    if (saved?.key == key && identical(saved?.bytes, failedBytes)) {
      _recentSave = null;
    }
  }

  Uint8List? _savedBytes(String key) {
    final recent = _recentSave;
    return recent?.key == key ? recent?.bytes : null;
  }

  Future<Uint8List> file(MailAttachment file, {Future<void>? until}) {
    final key = _fileKey(file);
    return _load(key, () {
      final saved = _savedBytes(key);
      if (saved != null) return MailAttachmentRequest((_) async => saved);
      final pending = _saveDownloads[key]?.request;
      return pending != null && !pending.cancelled
          ? pending
          : _startAttachment(file);
    }, until).preview;
  }

  Future<Uint8List> fileForSave(
    MailAttachment file, {
    Completer<void>? lifetime,
  }) {
    if (lifetime?.isCompleted == true) {
      return Future.error(ApiFailure(trLocale('请求已取消', 'Request cancelled')));
    }
    final key = _fileKey(file);
    final preview = _cache[key];
    if (preview != null && !preview.request.cancelled) {
      preview.request.retainForSave(lifetime);
      // Saving continues independently of the thumbnail queue.
      _releaseThumbnail(key);
      // The preview may have already rejected the response before Save joined.
      return preview.bytes.onError<MailPreviewLimitExceeded>(
        (_, _) => _downloadForSave(file, key, lifetime),
      );
    }
    return _downloadForSave(file, key, lifetime);
  }

  Future<Uint8List> _downloadForSave(
    MailAttachment file,
    String key,
    Completer<void>? lifetime,
  ) {
    if (lifetime?.isCompleted == true) {
      return Future.error(ApiFailure(trLocale('请求已取消', 'Request cancelled')));
    }
    final saved = _savedBytes(key);
    if (saved != null) return Future.value(saved);
    final pending = _saveDownloads[key];
    if (pending != null && !pending.request.cancelled) {
      pending.request.retainForSave(lifetime);
      return pending.bytes;
    }
    final request = _startAttachment(file)..retainForSave(lifetime);
    final download = request.bytes
        .then((bytes) {
          if (bytes.length <= maxMailMediaBytes) {
            _recentSave = (key: key, bytes: bytes);
          }
          return bytes;
        })
        .whenComplete(() {
          if (identical(_saveDownloads[key]?.request, request)) {
            _saveDownloads.remove(key);
          }
        });
    _saveDownloads[key] = _MediaLoad(request, download);
    _resumeThumbnailsFor(key);
    return download;
  }

  void _resumeThumbnailsFor(String key) {
    final waiting = _waitingThumbnails.remove(key);
    if (waiting == null) return;
    for (final resume in waiting) {
      resume();
    }
  }

  void _releaseThumbnail(String key) {
    if (_activeThumbnails.remove(key) == null) return;
    while (_activeThumbnails.length < _maxThumbnailLoads &&
        _waitingThumbnails.isNotEmpty) {
      final nextKey = _waitingThumbnails.keys.first;
      final waiting = _waitingThumbnails[nextKey]!;
      final resume = waiting.first;
      waiting.remove(resume);
      if (waiting.isEmpty) _waitingThumbnails.remove(nextKey);
      resume();
    }
  }

  /// Bound eager thumbnails for this mail; reuse downloads that already started.
  Future<Uint8List> thumbnail(
    MailImageAsset asset, {
    required bool allowExternal,
    required Completer<void> lifetime,
  }) {
    final attachment = asset.attachment;
    final key = attachment == null ? asset.source : _fileKey(attachment);
    bool hasDownload() =>
        _cache[key]?.request.cancelled == false ||
        (attachment != null &&
            (_saveDownloads[key]?.request.cancelled == false ||
                _recentSave?.key == key));

    Future<Uint8List> load() =>
        image(asset, allowExternal: allowExternal, until: lifetime.future);

    Future<Uint8List> start() {
      if (lifetime.isCompleted) {
        return Future.error(ApiFailure(trLocale('请求已取消', 'Request cancelled')));
      }
      if (hasDownload()) return load();
      final slot = _activeThumbnails[key] = Object();
      return Future.sync(load).whenComplete(() {
        if (identical(_activeThumbnails[key], slot)) {
          _releaseThumbnail(key);
        }
      });
    }

    if (_activeThumbnails.length < _maxThumbnailLoads || hasDownload()) {
      return start();
    }

    final result = Completer<Uint8List>();
    void resume() => result.complete(start());
    _waitingThumbnails.putIfAbsent(key, () => {}).add(resume);
    lifetime.future.then((_) {
      final waiting = _waitingThumbnails[key];
      if (waiting == null || !waiting.remove(resume)) return;
      if (waiting.isEmpty) _waitingThumbnails.remove(key);
      result.completeError(ApiFailure(trLocale('请求已取消', 'Request cancelled')));
    });
    return result.future;
  }

  Future<Uint8List> image(
    MailImageAsset asset, {
    bool allowExternal = false,
    Future<void>? until,
  }) {
    if (asset.attachment != null) return file(asset.attachment!, until: until);
    if (asset.external) {
      if (!allowExternal) {
        return Future.error(
          ApiFailure(trLocale('请先加载外部图片', 'Please load external images first')),
        );
      }
      return _load(
        asset.source,
        () => MailAttachmentRequest((abort) {
          final uri = Uri.parse(asset.source);
          return _loadExternal?.call(uri) ?? fetchPublicMailImage(uri, abort);
        }),
        until,
      ).preview;
    }
    return _load(
      asset.source,
      () => MailAttachmentRequest((_) async {
        final source = asset.source;
        return !kIsWeb && source.length >= _backgroundEmbeddedImageThreshold
            ? compute(
                _decodeEmbeddedImage,
                source,
                debugLabel: 'mail-embedded-image-decode',
              )
            : _decodeEmbeddedImage(source);
      }),
      until,
    ).preview;
  }
}

Future<Uint8List> fetchPublicMailImage(Uri uri, Future<void> cancelled) async {
  final client = http.Client();
  final abort = Completer<void>();
  Future<Uint8List> load() async {
    // A separate client intentionally carries no mailbox/API authorization.
    final req = http.AbortableRequest(
      'GET',
      uri,
      abortTrigger: Future.any([abort.future, cancelled]),
    )
      ..headers['User-Agent'] =
          'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
      ..headers['Accept'] =
          'image/avif,image/webp,image/png,image/jpeg,image/gif,*/*;q=0.8';
    final response = await client.send(req);
    if (response.statusCode != 200) {
      throw ApiFailure(trLocale('图片加载失败', 'Failed to load image'));
    }
    if ((response.contentLength ?? 0) > maxMailMediaBytes) {
      throw ApiFailure(
        trLocale('图片超过预览限制（10 MB）', 'Image exceeds preview limit (10 MB)'),
      );
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      if (bytes.length + chunk.length > maxMailMediaBytes) {
        throw ApiFailure(
          trLocale('图片超过预览限制（10 MB）', 'Image exceeds preview limit (10 MB)'),
        );
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  try {
    return await load().timeout(
      const Duration(seconds: 25),
      onTimeout: () => throw ApiFailure(
        trLocale('图片加载超时，请重试', 'Image loading timed out. Please try again'),
      ),
    );
  } finally {
    abort.complete();
    client.close();
  }
}

bool _hasUtf16Bom(Uint8List bytes) =>
    bytes.length >= 2 &&
    ((bytes[0] == 0xff && bytes[1] == 0xfe) ||
        (bytes[0] == 0xfe && bytes[1] == 0xff));

({String text, bool truncated}) decodeAttachmentTextPreview(Uint8List bytes) {
  const limit = 200000;
  final utf16 = _hasUtf16Bom(bytes);
  if (utf16 && bytes.length.isOdd) throw FormatException(trLocale('文本编码不完整', 'Incomplete text encoding'));
  // Leave room for a BOM and a full code point at the preview boundary.
  var end = min(bytes.length, utf16 ? (limit + 3) * 2 : (limit + 4) * 3);
  if (!utf16 && end < bytes.length) {
    for (var i = 0; i < 3 && (bytes[end] & 0xc0) == 0x80; i++) {
      end--;
    }
  }
  final prefix = end == bytes.length
      ? bytes
      : Uint8List.sublistView(bytes, 0, end);
  final text = decodeAttachmentText(prefix);
  if (text.length <= limit) return (text: text, truncated: end < bytes.length);
  final splitsPair =
      (text.codeUnitAt(limit - 1) & 0xfc00) == 0xd800 &&
      (text.codeUnitAt(limit) & 0xfc00) == 0xdc00;
  return (
    text: text.substring(0, splitsPair ? limit - 1 : limit),
    truncated: true,
  );
}

String decodeAttachmentText(Uint8List bytes) {
  String text;
  if (_hasUtf16Bom(bytes)) {
    if (bytes.length.isOdd) throw FormatException(trLocale('文本编码不完整', 'Incomplete text encoding'));
    final endian = bytes[0] == 0xff ? Endian.little : Endian.big;
    if (endian == Endian.host && bytes.offsetInBytes.isEven) {
      text = String.fromCharCodes(Uint16List.sublistView(bytes, 2));
    } else {
      final data = ByteData.sublistView(bytes);
      final units = Uint16List(bytes.length ~/ 2 - 1);
      for (var index = 0; index < units.length; index++) {
        units[index] = data.getUint16((index + 1) * 2, endian);
      }
      text = String.fromCharCodes(units);
    }
  } else {
    if (bytes.take(4096).contains(0)) {
      throw FormatException(
        trLocale('此文件不适合按文本预览', 'This file cannot be previewed as text'),
      );
    }
    text = utf8.decode(bytes);
  }
  return text.startsWith('\ufeff') ? text.substring(1) : text;
}
