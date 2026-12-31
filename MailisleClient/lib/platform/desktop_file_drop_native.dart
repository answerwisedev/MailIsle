import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

typedef DroppedAttachment = ({String name, Uint8List bytes});

const _channel = MethodChannel('ac.answer.mailisle/file_drop');
const _maxSingleDropBytes = 10 * 1024 * 1024;

class _DropListener {
  const _DropListener(this.onFilesDropped, this.onDragHover);
  final ValueChanged<List<DroppedAttachment>> onFilesDropped;
  final ValueChanged<bool>? onDragHover;
}

final List<_DropListener> _listeners = [];
bool _channelBound = false;

bool get supportsNativeDesktopFileDrop =>
    !kIsWeb && (Platform.isMacOS || Platform.isWindows);

VoidCallback subscribeDesktopFileDrop({
  required ValueChanged<List<DroppedAttachment>> onFilesDropped,
  ValueChanged<bool>? onDragHover,
}) {
  final listener = _DropListener(onFilesDropped, onDragHover);
  _listeners.add(listener);
  _ensureBound();
  return () {
    _listeners.remove(listener);
  };
}

void _ensureBound() {
  if (_channelBound) return;
  _channelBound = true;
  _channel.setMethodCallHandler((call) async {
    if (_listeners.isEmpty) return;
    final active = _listeners.last;
    if (call.method == 'dragState') {
      active.onDragHover?.call(call.arguments == true);
    } else if (call.method == 'filesDropped') {
      final rawPaths = (call.arguments as List?)?.whereType<String>().toList() ??
          const <String>[];
      final files = await _readDroppedPaths(rawPaths);
      if (files.isNotEmpty && _listeners.isNotEmpty) {
        _listeners.last.onFilesDropped(files);
      }
    }
  });
}

Future<List<DroppedAttachment>> _readDroppedPaths(List<String> paths) async {
  final result = <DroppedAttachment>[];
  for (final raw in paths) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) continue;
    try {
      final file = File(trimmed);
      if (!await file.exists()) continue;
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file) continue;
      if (stat.size <= 0 || stat.size > _maxSingleDropBytes) continue;
      final bytes = await file.readAsBytes();
      final name = file.uri.pathSegments
          .where((s) => s.isNotEmpty)
          .lastOrNull ??
          'dropped-file';
      result.add((name: name, bytes: bytes));
    } catch (_) {
      // Ignore unreadable or inaccessible dropped entries.
    }
  }
  return result;
}

@visibleForTesting
void debugSimulateDesktopFileDrop(List<DroppedAttachment> files) {
  if (_listeners.isNotEmpty && files.isNotEmpty) {
    _listeners.last.onFilesDropped(files);
  }
}
