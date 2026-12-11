import 'dart:typed_data';

const maxSendAttachments = 8;
const maxSendAttachmentBytes = 10 * 1024 * 1024;

class DraftAttachment {
  const DraftAttachment(this.id, this.name, this.bytes);
  final String id, name;
  final Uint8List bytes;
}
