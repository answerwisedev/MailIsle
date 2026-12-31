import 'package:flutter/foundation.dart';

typedef DroppedAttachment = ({String name, Uint8List bytes});

final List<ValueChanged<List<DroppedAttachment>>> _listeners = [];

bool get supportsNativeDesktopFileDrop => false;

VoidCallback subscribeDesktopFileDrop({
  required ValueChanged<List<DroppedAttachment>> onFilesDropped,
  ValueChanged<bool>? onDragHover,
}) {
  _listeners.add(onFilesDropped);
  return () {
    _listeners.remove(onFilesDropped);
  };
}

@visibleForTesting
void debugSimulateDesktopFileDrop(List<DroppedAttachment> files) {
  if (_listeners.isNotEmpty && files.isNotEmpty) {
    _listeners.last(files);
  }
}
