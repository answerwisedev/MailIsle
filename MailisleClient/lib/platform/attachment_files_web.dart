import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';

@JS('URL.revokeObjectURL')
external void _revokeObjectUrl(JSString url);

Future<void> saveAttachmentBytes(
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
}

Future<void> openAttachmentBytes(
  Uint8List bytes,
  String name,
  String mime,
) async => throw UnsupportedError('请保存后使用本机应用打开');
