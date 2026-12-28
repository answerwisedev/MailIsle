import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../api_client.dart';
import '../draft_attachment.dart';
import '../mail_media.dart';

const _iosFilePickerChannel = MethodChannel(
  'ac.answer.mailisle/ios_file_picker',
);

Future<List<XFile>> defaultChooseAttachmentFiles() async {
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
    final paths =
        await _iosFilePickerChannel.invokeListMethod<String>('pickFiles') ??
        const <String>[];
    return [for (final path in paths) if (path.isNotEmpty) XFile(path)];
  }
  return openFiles();
}

Future<List<DraftAttachment>> pickDraftAttachments(
  List<DraftAttachment> current, {
  Future<List<XFile>> Function() chooseFiles = defaultChooseAttachmentFiles,
}) async {
  final selected = await chooseFiles();
  if (selected.isEmpty) return current;
  if (current.length + selected.length > maxSendAttachments) {
    throw const ApiFailure('每封邮件最多添加 8 个附件');
  }
  var remaining =
      maxSendAttachmentBytes -
      current.fold(0, (size, file) => size + file.bytes.length);
  final lengths = await Future.wait(selected.map((file) => file.length()));
  var unallocated = remaining;
  for (final length in lengths) {
    if (length > unallocated) throw const ApiFailure('邮件附件合计不能超过 10 MB');
    unallocated -= length;
  }
  final files = [...current];
  for (final (index, file) in selected.indexed) {
    final length = lengths[index];
    final data = BytesBuilder(copy: false);
    if (length > 0) {
      await for (final bytes in file.openRead(0, length)) {
        if (data.length + bytes.length > remaining) {
          throw const ApiFailure('邮件附件合计不能超过 10 MB');
        }
        data.add(bytes);
      }
    }
    if (data.length != length || await file.length() != length) {
      throw const ApiFailure('文件在读取时发生变化，请重新选择');
    }
    final name = safeAttachmentName(file.name.replaceAll('"', '_'));
    if (name.length > 200 || name.contains(RegExp(r'[\x80-\x9f]'))) {
      throw const ApiFailure('附件文件名无效，请重命名后选择');
    }
    files.add(DraftAttachment(const Uuid().v4(), name, data.takeBytes()));
    remaining -= length;
  }
  return files;
}

class DraftAttachmentChips extends StatelessWidget {
  const DraftAttachmentChips({super.key, required this.files, this.onRemove});
  final List<DraftAttachment> files;
  final ValueChanged<DraftAttachment>? onRemove;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    child: Row(
      children: [
        for (final file in files)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: InputChip(
              avatar: const Icon(Icons.attach_file, size: 16),
              label: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 190),
                child: Text(
                  '${file.name} · ${attachmentSize(file.bytes.length)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              tooltip: file.name,
              deleteButtonTooltipMessage: '移除 ${file.name}',
              onDeleted: onRemove == null ? null : () => onRemove!(file),
            ),
          ),
      ],
    ),
  );
}
