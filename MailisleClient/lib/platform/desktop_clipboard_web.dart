import 'package:flutter/foundation.dart';

typedef ClipboardPayload = ({String name, Uint8List bytes});

@visibleForTesting
Future<List<ClipboardPayload>> Function()? debugReadClipboardAttachmentsOverride;

@visibleForTesting
bool? debugHasNativeClipboardMediaOverride;

bool get supportsDesktopClipboardAttachmentPaste =>
    debugReadClipboardAttachmentsOverride != null;

bool hasNativeClipboardImageOrFiles() =>
    debugHasNativeClipboardMediaOverride ?? false;

Future<List<ClipboardPayload>> readDesktopClipboardAttachments() async {
  final override = debugReadClipboardAttachmentsOverride;
  if (override != null) return override();
  return const [];
}
