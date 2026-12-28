import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';

import '../locale.dart';

@JS('URL.revokeObjectURL')
external void _revokeObjectUrl(JSString url);

Future<String?> saveAttachmentBytes(
  Uint8List bytes,
  String name,
  String mime,
) async {
  final file = XFile.fromData(bytes, name: name, mimeType: mime);
  final url = file.path;
  try {
    await file.saveTo('');
  } finally {
    // The browser can consume the temporary download URL after the click returns.
    Timer(const Duration(seconds: 30), () => _revokeObjectUrl(url.toJS));
  }
  return name;
}

Future<void> openSavedFile(String path, String mime) async =>
    throw UnsupportedError(
      trLocale('请在浏览器下载记录中打开', 'Please open from your browser downloads'),
    );

Future<void> openAttachmentBytes(
  Uint8List bytes,
  String name,
  String mime,
) async => throw UnsupportedError(
  trLocale('请保存后使用本机应用打开', 'Please save the file and open it with a local app'),
);
