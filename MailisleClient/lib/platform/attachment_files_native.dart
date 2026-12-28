import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:open_file/open_file.dart';
import 'package:path_provider/path_provider.dart';

import '../locale.dart';
import '../mail_media.dart';

Future<String?> saveAttachmentBytes(
  Uint8List bytes,
  String name,
  String mime,
) async {
  final location = await getSaveLocation(suggestedName: name);
  if (location == null) return null;
  await XFile.fromData(
    bytes,
    name: name,
    mimeType: mime,
  ).saveTo(location.path);
  return location.path;
}

Future<void> openSavedFile(String path, String mime) async {
  final result = await OpenFile.open(path, type: mime);
  if (result.type != ResultType.done) {
    throw Exception(
      trLocale('无法打开文件：${result.message}', 'Unable to open file: ${result.message}'),
    );
  }
}

Future<void> openAttachmentBytes(
  Uint8List bytes,
  String name,
  String mime,
) async {
  final root = Directory(
    '${(await getTemporaryDirectory()).path}/mailisle-attachments',
  );
  await root.create(recursive: true);
  // Keep only short-lived hand-off files; in-app previews stay in memory.
  await for (final item in root.list()) {
    try {
      if (DateTime.now().difference((await item.stat()).modified) >
          const Duration(hours: 24)) {
        await item.delete(recursive: true);
      }
    } catch (_) {}
  }
  final directory = await root.createTemp('open-');
  final file = File('${directory.path}/${safeAttachmentName(name)}');
  await file.writeAsBytes(bytes, flush: true);
  final result = await OpenFile.open(file.path, type: mime);
  if (result.type != ResultType.done) {
    await directory.delete(recursive: true);
    throw Exception(
      trLocale('无法打开文件：${result.message}', 'Unable to open file: ${result.message}'),
    );
  }
}
