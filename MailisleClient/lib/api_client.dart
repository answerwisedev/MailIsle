import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute, kIsWeb;
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

import 'draft_attachment.dart';
import 'locale.dart';
import 'models.dart';

const _backgroundResponseThreshold = 256 * 1024;
const _maxPresizedResponseBytes = 10 * 1024 * 1024;
final _apiEnvelopeDecoder = utf8.decoder.fuse(json.decoder);

Json? _parseApiEnvelope(Uint8List bytes) {
  try {
    final decoded = _apiEnvelopeDecoder.convert(bytes);
    if (decoded is Json && decoded['code'] is int) return decoded;
  } on FormatException {
    // A reverse proxy can return an HTML error page.
  }
  return null;
}

class ApiFailure implements Exception {
  const ApiFailure(this.message, [this.status]) : _gatewayUnavailable = false;
  const ApiFailure.gateway(this.message, [this.status])
    : _gatewayUnavailable = true;
  final String message;
  final int? status;
  final bool _gatewayUnavailable;
  bool get connectionUnavailable => status == null || _gatewayUnavailable;
  bool get temporarilyUnavailable =>
      _gatewayUnavailable || const [502, 503, 504].contains(status);
  @override
  String toString() => message;
}

String normalizeServerUrl(String value) {
  final uri = Uri.tryParse(value.trim());
  if (uri == null ||
      !uri.hasAuthority ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      !['https', 'http'].contains(uri.scheme)) {
    throw ApiFailure(
      trLocale(
        '请输入完整的后端地址，例如 https://mail.example.com',
        'Please enter a full server URL, e.g. https://mail.example.com',
      ),
    );
  }
  if (uri.scheme == 'http' &&
      !['localhost', '127.0.0.1', '::1', '10.0.2.2'].contains(uri.host)) {
    throw ApiFailure(
      trLocale(
        '远程后端请使用 HTTPS；HTTP 仅用于本机开发',
        'Use HTTPS for remote servers; HTTP is only allowed for local development',
      ),
    );
  }
  return uri.toString().replaceFirst(RegExp(r'/+$'), '');
}

class ApiClient {
  ApiClient(String serverUrl, {http.Client? client, this.token})
    : baseUrl = normalizeServerUrl(serverUrl),
      _client = client ?? http.Client();
  static const notModified = Object();
  final String baseUrl;
  final http.Client _client;
  String? token;
  Uri uri(String path, [Map<String, String>? query]) =>
      Uri.parse('$baseUrl/api/v1$path').replace(queryParameters: query);
  Map<String, String> get headers => {
    'Content-Type': 'application/json',
    'Accept-Language': activeLocaleCode == 'en' ? 'en' : 'zh-CN',
    if (token != null) 'Authorization': 'Bearer $token',
  };

  Future<dynamic> request(
    String method,
    String path, {
    Json? body,
    Map<String, String>? query,
    Duration timeout = const Duration(seconds: 35),
    Future<void>? abortTrigger,
    String? ifNoneMatch,
    void Function(String?)? onETag,
  }) {
    final url = uri(path, query);
    final deadline = method == 'GET' || abortTrigger != null
        ? Completer<void>()
        : null;
    final req =
        (deadline == null
              ? http.Request(method, url)
              : http.AbortableRequest(
                  method,
                  url,
                  abortTrigger: deadline.future,
                ))
          ..headers.addAll(headers);
    if (body != null) req.body = jsonEncode(body);
    if (ifNoneMatch != null) req.headers['if-none-match'] = ifNoneMatch;
    return _send(
      req,
      timeout,
      deadline: deadline,
      abortTrigger: abortTrigger,
      onETag: onETag,
    );
  }

  Future<Json> sendMail(Json message, List<DraftAttachment> attachments) async {
    return uploadDraftFiles('POST', '/send', message, attachments);
  }

  Future<Json> uploadDraftFiles(
    String method,
    String path,
    Json message,
    List<DraftAttachment> attachments,
  ) async {
    if (attachments.isEmpty) {
      return await request(method, path, body: message) as Json;
    }
    final req = http.MultipartRequest(method, uri(path));
    if (token != null) req.headers['Authorization'] = 'Bearer $token';
    req.files.add(
      http.MultipartFile.fromString(
        'message',
        jsonEncode(message),
        contentType: MediaType('application', 'json'),
      ),
    );
    for (final file in attachments) {
      req.files.add(
        http.MultipartFile.fromBytes(
          'attachments',
          file.bytes,
          filename: file.name,
        ),
      );
    }
    return await _send(req, const Duration(seconds: 90)) as Json;
  }

  Future<http.Response> _readResponse(
    http.BaseRequest request,
    Duration timeout, {
    required ApiFailure? Function(int status, String? contentType)
    rejectHeaders,
    Completer<void>? deadline,
    Future<void>? abortTrigger,
    ApiFailure? Function(int bytes)? rejectFileSize,
  }) {
    var abandoned = false;
    void Function()? cancelBody;
    void abandon() {
      abandoned = true;
      cancelBody?.call();
    }

    final reading = _client.send(request).then((response) async {
      if (abandoned) {
        _discardBody(response);
        throw http.RequestAbortedException(request.url);
      }
      final type = response.headers['content-type']
          ?.split(';')
          .first
          .trim()
          .toLowerCase();
      final status = response.statusCode;
      final checkSize = status >= 200 && status < 300 ? rejectFileSize : null;
      final declaredLength = response.contentLength ?? 0;
      var failure = rejectHeaders(status, type);
      if (failure == null &&
          checkSize != null &&
          declaredLength > 0 &&
          _canCheckDeclaredLength(response)) {
        failure = checkSize(declaredLength);
      }
      if (failure != null) {
        _discardBody(response);
        if (deadline != null && !deadline.isCompleted) deadline.complete();
        throw failure;
      }
      final bytes = BytesBuilder();
      var capacity = declaredLength;
      if (capacity > _maxPresizedResponseBytes ||
          response.headers.containsKey('content-encoding')) {
        capacity = 0;
      }
      Uint8List? fixed;
      var written = 0;
      final body = Completer<Uint8List>();
      var sizeRejected = false;
      final subscription = response.stream.listen(
        (chunk) {
          if (body.isCompleted || chunk.isEmpty) return;
          final end = written + chunk.length;
          if (checkSize?.call(end) case final failure?) {
            sizeRejected = true;
            body.completeError(failure);
            if (deadline != null && !deadline.isCompleted) deadline.complete();
            return;
          }
          if (capacity > 0) {
            if (end <= capacity) {
              (fixed ??= Uint8List(capacity)).setRange(written, end, chunk);
              written = end;
              return;
            }
            // The decoded stream can exceed the size reported by a proxy.
            final prefix = fixed;
            if (prefix != null) {
              bytes.add(Uint8List.sublistView(prefix, 0, written));
            }
            fixed = null;
            capacity = 0;
          }
          bytes.add(chunk);
          written = end;
        },
        onError: (Object error, StackTrace stack) {
          if (!body.isCompleted) body.completeError(error, stack);
        },
        onDone: () {
          if (body.isCompleted) return;
          final buffer = fixed;
          if (buffer == null) {
            body.complete(bytes.takeBytes());
          } else {
            body.complete(
              written == buffer.length ? buffer : buffer.sublist(0, written),
            );
          }
        },
        cancelOnError: true,
      );
      // Stop buffering even if the transport ignores the abort signal.
      cancelBody = () {
        if (body.isCompleted) return;
        body.completeError(http.RequestAbortedException(request.url));
        subscription.cancel().ignore();
      };
      try {
        return http.Response.bytes(
          await body.future,
          response.statusCode,
          request: response.request,
          headers: response.headers,
          isRedirect: response.isRedirect,
          persistentConnection: response.persistentConnection,
          reasonPhrase: response.reasonPhrase,
        );
      } finally {
        cancelBody = null;
        if (sizeRejected) subscription.cancel().ignore();
      }
    });
    final aborted = abortTrigger == null ? null : Completer<http.Response>();
    void stop(Object error, [StackTrace? stack]) {
      abandon();
      if (!deadline!.isCompleted) deadline.complete();
      aborted!.completeError(error, stack);
    }

    // Stop waiting even if the transport is still opening a connection.
    final cancellation = abortTrigger?.asStream().listen(
      (_) => stop(http.RequestAbortedException(request.url)),
      onError: stop,
    );
    final pending = aborted == null
        ? reading
        : Future.any([reading, aborted.future]);
    final timed = pending.timeout(
      timeout,
      onTimeout: () {
        abandon();
        if (deadline != null && !deadline.isCompleted) deadline.complete();
        throw TimeoutException('HTTP response timed out', timeout);
      },
    );
    // A caller can keep its abort signal alive across many requests.
    return cancellation == null
        ? timed
        : timed.whenComplete(cancellation.cancel);
  }

  bool _canCheckDeclaredLength(http.StreamedResponse response) {
    if (response.headers.containsKey('content-encoding')) return false;
    if (!kIsWeb) return true;
    // Cross-origin responses can hide Content-Encoding from the browser client.
    if (response case http.BaseResponseWithUrl(:final url)) {
      final page = Uri.base;
      return url.scheme == page.scheme &&
          url.host == page.host &&
          url.port == page.port;
    }
    return false;
  }

  void _discardBody(http.StreamedResponse response) =>
      response.stream.listen(null, onError: (Object _) {}).cancel().ignore();

  Future<dynamic> _send(
    http.BaseRequest req,
    Duration timeout, {
    Completer<void>? deadline,
    Future<void>? abortTrigger,
    void Function(String?)? onETag,
  }) async {
    try {
      final response = await _readResponse(
        req,
        timeout,
        deadline: deadline,
        abortTrigger: abortTrigger,
        rejectHeaders: (status, type) =>
            status != 304 && _isHtml(type) ? _unexpectedResponse(status) : null,
      );
      if (response.statusCode == 304 &&
          req.headers.containsKey('if-none-match')) {
        return notModified;
      }
      final decoded = await _decodeResponse(
        response,
        abortTrigger: abortTrigger,
      );
      if (response.statusCode >= 400 || decoded['code'] != 0) {
        final message = decoded['msg'];
        throw ApiFailure(
          message is String && message.isNotEmpty
              ? message
              : trLocale('请求失败', 'Request failed'),
          response.statusCode,
        );
      }
      onETag?.call(response.headers['etag']);
      return decoded['data'];
    } on ApiFailure {
      rethrow;
    } on http.RequestAbortedException {
      throw ApiFailure(trLocale('请求已取消', 'Request cancelled'));
    } on TimeoutException {
      final sending = req.method == 'POST' && req.url.path.endsWith('/send');
      throw ApiFailure.gateway(
        sending
            ? trLocale(
                '发信请求超时，请先查询发送状态，勿重复提交',
                'Send request timed out. Please check the send status before retrying',
              )
            : trLocale('请求超时，请稍后重试', 'Request timed out. Please try again later'),
      );
    } catch (_) {
      throw ApiFailure.gateway(
        trLocale(
          '无法连接后端，请检查服务地址与网络',
          'Unable to connect to the server. Please check the server address and network',
        ),
      );
    }
  }

  FutureOr<Json> _decodeResponse(
    http.Response response, {
    Future<void>? abortTrigger,
  }) {
    Json requireEnvelope(Json? decoded) =>
        decoded ?? (throw _unexpectedResponse(response.statusCode));
    final bytes = response.bodyBytes;
    if (kIsWeb || bytes.length < _backgroundResponseThreshold) {
      return requireEnvelope(_parseApiEnvelope(bytes));
    }
    final parsing = compute(
      _parseApiEnvelope,
      bytes,
      debugLabel: 'mail-api-decode',
    );
    if (abortTrigger == null) return parsing.then(requireEnvelope);
    final aborted = Completer<Json?>();
    final cancellation = abortTrigger.asStream().listen(
      (_) => aborted.completeError(
        http.RequestAbortedException(response.request?.url),
      ),
      onError: aborted.completeError,
    );
    return Future.any([parsing, aborted.future])
        .whenComplete(cancellation.cancel)
        .then(requireEnvelope);
  }

  bool _isHtml(String? type) =>
      type == 'text/html' || type == 'application/xhtml+xml';

  ApiFailure _unexpectedResponse(int status) => switch (status) {
    413 => ApiFailure(
      trLocale('邮件附件超过上传大小限制', 'Mail attachments exceed the upload size limit'),
      413,
    ),
    502 || 503 || 504 => ApiFailure.gateway(
      trLocale(
        '邮件服务暂时不可用（HTTP $status），请稍后刷新',
        'Mail service is temporarily unavailable (HTTP $status). Please refresh later',
      ),
      status,
    ),
    429 => ApiFailure(
      trLocale(
        '请求过于频繁（HTTP 429），请稍后刷新',
        'Too many requests (HTTP 429). Please refresh later',
      ),
      429,
    ),
    >= 500 => ApiFailure(
      trLocale(
        '邮件服务发生错误（HTTP $status），请稍后刷新',
        'Mail service encountered an error (HTTP $status). Please refresh later',
      ),
      status,
    ),
    _ => ApiFailure(
      trLocale(
        '服务返回了非信屿响应（HTTP $status），请检查服务地址和代理配置',
        'Server returned a non-MailIsle response (HTTP $status). Please check the server URL and proxy settings',
      ),
    ),
  };

  Future<Uint8List> attachment(
    String id,
    String part, {
    Future<void>? abortTrigger,
    ApiFailure? Function(int bytes)? rejectFileSize,
  }) => downloadFile(
    '/messages/${Uri.encodeComponent(id)}/attachments/${Uri.encodeComponent(part)}',
    abortTrigger: abortTrigger,
    rejectFileSize: rejectFileSize,
  );

  Future<Uint8List> attachmentsZip(
    String id, {
    Future<void>? abortTrigger,
  }) => downloadFile(
    '/messages/${Uri.encodeComponent(id)}/attachments/zip',
    abortTrigger: abortTrigger,
  );

  Future<Json> attachmentPreview(String id, String part) async {
    final data = await request(
      'GET',
      '/messages/${Uri.encodeComponent(id)}/attachments/${Uri.encodeComponent(part)}/preview',
    );
    return (data as Map).cast<String, dynamic>();
  }

  Future<Uint8List> downloadFile(
    String path, {
    Map<String, String>? query,
    ({String etag, Uint8List bytes})? cached,
    Future<void>? abortTrigger,
    ApiFailure? Function(int bytes)? rejectFileSize,
  }) async {
    try {
      final deadline = Completer<void>();
      final request = http.AbortableRequest(
        'GET',
        uri(path, query),
        abortTrigger: deadline.future,
      )..headers.addAll(headers);
      if (cached != null) request.headers['if-none-match'] = cached.etag;
      final result = await _readResponse(
        request,
        const Duration(seconds: 35),
        deadline: deadline,
        abortTrigger: abortTrigger,
        rejectFileSize: rejectFileSize,
        rejectHeaders: (status, type) {
          if (status >= 400 && _isHtml(type)) {
            return _unexpectedResponse(status);
          }
          if (status < 200 || status >= 300) return null;
          if (_isHtml(type) ||
              type == 'application/json' ||
              type?.endsWith('+json') == true) {
            return ApiFailure(
              trLocale(
                '附件接口返回了非文件响应（HTTP $status），请检查服务地址和代理配置',
                'Attachment endpoint returned a non-file response (HTTP $status). Please check the server URL and proxy settings',
              ),
              status,
            );
          }
          return null;
        },
      );
      if (result.statusCode == 304) {
        if (cached != null && result.headers['etag'] == cached.etag) {
          return cached.bytes;
        }
        throw ApiFailure(
          trLocale('附件校验失败，请重新打开草稿', 'Attachment verification failed. Please reopen the draft'),
          304,
        );
      }
      if (result.statusCode >= 400) {
        final decoded = await _decodeResponse(
          result,
          abortTrigger: abortTrigger,
        );
        final message = decoded['msg'];
        throw ApiFailure(
          message is String && message.isNotEmpty
              ? message
              : trLocale('下载失败', 'Download failed'),
          result.statusCode,
        );
      }
      return result.bodyBytes;
    } on ApiFailure {
      rethrow;
    } on TimeoutException {
      throw ApiFailure(
        trLocale('附件下载超时，请重试', 'Attachment download timed out. Please try again'),
      );
    } catch (_) {
      throw ApiFailure(
        trLocale(
          '附件下载失败，请检查网络后重试',
          'Attachment download failed. Please check your network and try again',
        ),
      );
    }
  }

  void close() => _client.close();
}
