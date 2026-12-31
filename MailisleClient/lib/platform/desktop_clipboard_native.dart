import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:flutter/foundation.dart';

typedef ClipboardPayload = ({String name, Uint8List bytes});

@visibleForTesting
Future<List<ClipboardPayload>> Function()? debugReadClipboardAttachmentsOverride;

@visibleForTesting
bool? debugHasNativeClipboardMediaOverride;

bool get supportsDesktopClipboardAttachmentPaste =>
    debugReadClipboardAttachmentsOverride != null ||
    Platform.isWindows ||
    Platform.isMacOS ||
    Platform.isLinux;

// Win32 clipboard constants
const int _cfDib = 8;
const int _cfHdrop = 15;

typedef _OpenClipboardNative = ffi.Int32 Function(ffi.IntPtr hWndNewOwner);
typedef _OpenClipboardDart = int Function(int hWndNewOwner);
typedef _CloseClipboardNative = ffi.Int32 Function();
typedef _CloseClipboardDart = int Function();
typedef _IsFormatAvailNative = ffi.Int32 Function(ffi.Uint32 format);
typedef _IsFormatAvailDart = int Function(int format);
typedef _GetClipboardDataNative = ffi.IntPtr Function(ffi.Uint32 format);
typedef _GetClipboardDataDart = int Function(int format);
typedef _RegisterFormatNative =
    ffi.Uint32 Function(ffi.Pointer<ffi.Uint16> lpszFormat);
typedef _RegisterFormatDart = int Function(ffi.Pointer<ffi.Uint16> lpszFormat);
typedef _GlobalLockNative = ffi.Pointer<ffi.Uint8> Function(ffi.IntPtr hMem);
typedef _GlobalLockDart = ffi.Pointer<ffi.Uint8> Function(int hMem);
typedef _GlobalUnlockNative = ffi.Int32 Function(ffi.IntPtr hMem);
typedef _GlobalUnlockDart = int Function(int hMem);
typedef _GlobalSizeNative = ffi.IntPtr Function(ffi.IntPtr hMem);
typedef _GlobalSizeDart = int Function(int hMem);
typedef _DragQueryFileNative =
    ffi.Uint32 Function(
      ffi.IntPtr hDrop,
      ffi.Uint32 iFile,
      ffi.Pointer<ffi.Uint16> lpszFile,
      ffi.Uint32 cch,
    );
typedef _DragQueryFileDart =
    int Function(
      int hDrop,
      int iFile,
      ffi.Pointer<ffi.Uint16> lpszFile,
      int cch,
    );

class _Win32Clipboard {
  _Win32Clipboard._();
  static bool _loaded = false;
  static bool _ready = false;
  static late _OpenClipboardDart openClipboard;
  static late _CloseClipboardDart closeClipboard;
  static late _IsFormatAvailDart isFormatAvailable;
  static late _GetClipboardDataDart getClipboardData;
  static late _GlobalLockDart globalLock;
  static late _GlobalUnlockDart globalUnlock;
  static late _GlobalSizeDart globalSize;
  static late _DragQueryFileDart dragQueryFile;
  static int pngFormat = 0;

  static bool ensureLoaded() {
    if (_loaded) return _ready;
    _loaded = true;
    if (!Platform.isWindows) return false;
    try {
      final user32 = ffi.DynamicLibrary.open('user32.dll');
      final kernel32 = ffi.DynamicLibrary.open('kernel32.dll');
      final shell32 = ffi.DynamicLibrary.open('shell32.dll');
      openClipboard = user32
          .lookupFunction<_OpenClipboardNative, _OpenClipboardDart>(
            'OpenClipboard',
          );
      closeClipboard = user32
          .lookupFunction<_CloseClipboardNative, _CloseClipboardDart>(
            'CloseClipboard',
          );
      isFormatAvailable = user32
          .lookupFunction<_IsFormatAvailNative, _IsFormatAvailDart>(
            'IsClipboardFormatAvailable',
          );
      getClipboardData = user32
          .lookupFunction<_GetClipboardDataNative, _GetClipboardDataDart>(
            'GetClipboardData',
          );
      final registerFormat = user32
          .lookupFunction<_RegisterFormatNative, _RegisterFormatDart>(
            'RegisterClipboardFormatW',
          );
      globalLock = kernel32
          .lookupFunction<_GlobalLockNative, _GlobalLockDart>('GlobalLock');
      globalUnlock = kernel32
          .lookupFunction<_GlobalUnlockNative, _GlobalUnlockDart>(
            'GlobalUnlock',
          );
      globalSize = kernel32
          .lookupFunction<_GlobalSizeNative, _GlobalSizeDart>('GlobalSize');
      dragQueryFile = shell32
          .lookupFunction<_DragQueryFileNative, _DragQueryFileDart>(
            'DragQueryFileW',
          );

      // Query registered "PNG" clipboard format using a zero-terminated UTF-16 buffer.
      final localAlloc = kernel32
          .lookupFunction<
            ffi.Pointer<ffi.Uint16> Function(ffi.Uint32, ffi.IntPtr),
            ffi.Pointer<ffi.Uint16> Function(int, int)
          >('LocalAlloc');
      final localFree = kernel32
          .lookupFunction<
            ffi.IntPtr Function(ffi.Pointer<ffi.Uint16>),
            int Function(ffi.Pointer<ffi.Uint16>)
          >('LocalFree');
      final buf = localAlloc(0x0040, 8); // LPTR, 4 UTF-16 code units: 'P','N','G',0
      if (buf != ffi.nullptr) {
        try {
          buf[0] = 0x50;
          buf[1] = 0x4E;
          buf[2] = 0x47;
          buf[3] = 0;
          pngFormat = registerFormat(buf);
        } finally {
          localFree(buf);
        }
      }
      _ready = true;
      return true;
    } catch (_) {
      _ready = false;
      return false;
    }
  }
}

/// Synchronously checks on Windows whether the system clipboard currently holds
/// an image (PNG / DIB) or copied files (CF_HDROP), so Ctrl+V in ComposeDialog
/// intercepts only media/file pastes and never interferes with plain text paste.
bool hasNativeClipboardImageOrFiles() {
  final override = debugHasNativeClipboardMediaOverride;
  if (override != null) return override;
  if (!Platform.isWindows || !_Win32Clipboard.ensureLoaded()) return false;
  if (_Win32Clipboard.pngFormat != 0 &&
      _Win32Clipboard.isFormatAvailable(_Win32Clipboard.pngFormat) != 0) {
    return true;
  }
  return _Win32Clipboard.isFormatAvailable(_cfDib) != 0 ||
      _Win32Clipboard.isFormatAvailable(_cfHdrop) != 0;
}

/// Reads an image (screenshot) or copied files from the desktop clipboard.
/// Returns an empty list if the clipboard contains only text or unsupported data.
Future<List<ClipboardPayload>> readDesktopClipboardAttachments() async {
  final override = debugReadClipboardAttachmentsOverride;
  if (override != null) return override();
  if (Platform.isWindows) return _readWindowsClipboard();
  if (Platform.isMacOS) return _readMacOsClipboardImage();
  if (Platform.isLinux) return _readLinuxClipboardImage();
  return const [];
}

Future<List<ClipboardPayload>> _readWindowsClipboard() async {
  if (!_Win32Clipboard.ensureLoaded()) return const [];
  if (_Win32Clipboard.openClipboard(0) == 0) return const [];
  try {
    final ts = DateTime.now().millisecondsSinceEpoch;
    // 1. Prefer copied Explorer files (CF_HDROP)
    if (_Win32Clipboard.isFormatAvailable(_cfHdrop) != 0) {
      final hDrop = _Win32Clipboard.getClipboardData(_cfHdrop);
      if (hDrop != 0) {
        final count = _Win32Clipboard.dragQueryFile(hDrop, 0xFFFFFFFF, ffi.nullptr, 0);
        if (count > 0 && count <= 8) {
          final kernel32 = ffi.DynamicLibrary.open('kernel32.dll');
          final localAlloc = kernel32
              .lookupFunction<
                ffi.Pointer<ffi.Uint16> Function(ffi.Uint32, ffi.IntPtr),
                ffi.Pointer<ffi.Uint16> Function(int, int)
              >('LocalAlloc');
          final localFree = kernel32
              .lookupFunction<
                ffi.IntPtr Function(ffi.Pointer<ffi.Uint16>),
                int Function(ffi.Pointer<ffi.Uint16>)
              >('LocalFree');
          final results = <ClipboardPayload>[];
          for (var i = 0; i < count; i++) {
            final len = _Win32Clipboard.dragQueryFile(hDrop, i, ffi.nullptr, 0);
            if (len == 0 || len > 4096) continue;
            final ptr = localAlloc(0x0040, (len + 1) * 2);
            if (ptr == ffi.nullptr) continue;
            try {
              _Win32Clipboard.dragQueryFile(hDrop, i, ptr, len + 1);
              final units = ptr.asTypedList(len);
              final path = String.fromCharCodes(units);
              final file = File(path);
              if (await file.exists()) {
                final stat = await file.stat();
                if (stat.type == FileSystemEntityType.file &&
                    stat.size <= 10 * 1024 * 1024) {
                  final bytes = await file.readAsBytes();
                  final name = path.split(RegExp(r'[/\\]')).last;
                  if (name.isNotEmpty) {
                    results.add((name: name, bytes: bytes));
                  }
                }
              }
            } finally {
              localFree(ptr);
            }
          }
          if (results.isNotEmpty) return results;
        }
      }
    }
    // 2. Registered "PNG" clipboard image (Windows Snipping Tool / WeChat / Snipaste)
    if (_Win32Clipboard.pngFormat != 0 &&
        _Win32Clipboard.isFormatAvailable(_Win32Clipboard.pngFormat) != 0) {
      final bytes = _copyClipboardGlobalBytes(_Win32Clipboard.pngFormat);
      if (bytes != null && bytes.isNotEmpty) {
        return [(name: 'screenshot-$ts.png', bytes: bytes)];
      }
    }
    // 3. Fallback CF_DIB bitmap -> wrap with 14-byte BITMAPFILEHEADER (.bmp)
    if (_Win32Clipboard.isFormatAvailable(_cfDib) != 0) {
      final dib = _copyClipboardGlobalBytes(_cfDib);
      if (dib != null && dib.length >= 40) {
        final bmp = _wrapDibAsBmp(dib);
        return [(name: 'screenshot-$ts.bmp', bytes: bmp)];
      }
    }
    return const [];
  } finally {
    _Win32Clipboard.closeClipboard();
  }
}

Uint8List? _copyClipboardGlobalBytes(int format) {
  final handle = _Win32Clipboard.getClipboardData(format);
  if (handle == 0) return null;
  final size = _Win32Clipboard.globalSize(handle);
  if (size <= 0 || size > 10 * 1024 * 1024) return null;
  final ptr = _Win32Clipboard.globalLock(handle);
  if (ptr == ffi.nullptr) return null;
  try {
    return Uint8List.fromList(ptr.asTypedList(size));
  } finally {
    _Win32Clipboard.globalUnlock(handle);
  }
}

Uint8List _wrapDibAsBmp(Uint8List dib) {
  final bd = ByteData.sublistView(dib);
  final headerSize = bd.getUint32(0, Endian.little);
  final bitCount = bd.getUint16(14, Endian.little);
  final compression = bd.getUint32(16, Endian.little);
  final clrUsed = bd.getUint32(32, Endian.little);
  var colorTableBytes = 0;
  if (clrUsed > 0) {
    colorTableBytes = clrUsed * 4;
  } else if (bitCount <= 8) {
    colorTableBytes = (1 << bitCount) * 4;
  } else if (compression == 3 && headerSize == 40) {
    colorTableBytes = 12; // BI_BITFIELDS 3 DWORD masks
  }
  final pixelOffset = 14 + headerSize + colorTableBytes;
  final totalSize = 14 + dib.length;
  final out = Uint8List(totalSize);
  final header = ByteData.sublistView(out, 0, 14);
  header.setUint8(0, 0x42); // 'B'
  header.setUint8(1, 0x4D); // 'M'
  header.setUint32(2, totalSize, Endian.little);
  header.setUint32(10, pixelOffset, Endian.little);
  out.setRange(14, totalSize, dib);
  return out;
}

Future<List<ClipboardPayload>> _readMacOsClipboardImage() async {
  final tmp = File(
    '${Directory.systemTemp.path}/mailisle_clip_${DateTime.now().millisecondsSinceEpoch}.png',
  );
  try {
    final result = await Process.run('osascript', [
      '-e',
      'try\n'
          'set imgData to the clipboard as «class PNGf»\n'
          'set outFile to open for access POSIX file "${tmp.path}" with write permission\n'
          'set eof outFile to 0\n'
          'write imgData to outFile\n'
          'close access outFile\n'
          'return "OK"\n'
          'on error\n'
          'return "NONE"\n'
          'end try',
    ]);
    if (result.exitCode == 0 &&
        result.stdout.toString().trim() == 'OK' &&
        await tmp.exists()) {
      final bytes = await tmp.readAsBytes();
      if (bytes.isNotEmpty) {
        return [
          (
            name: 'screenshot-${DateTime.now().millisecondsSinceEpoch}.png',
            bytes: bytes,
          ),
        ];
      }
    }
  } catch (_) {
    // Clipboard does not contain PNG image data.
  } finally {
    if (await tmp.exists()) {
      await tmp.delete().catchError((_) => tmp);
    }
  }
  return const [];
}

Future<List<ClipboardPayload>> _readLinuxClipboardImage() async {
  for (final cmd in [
    ['wl-paste', '--type', 'image/png'],
    ['xclip', '-selection', 'clipboard', '-t', 'image/png', '-o'],
  ]) {
    try {
      final result = await Process.run(
        cmd.first,
        cmd.sublist(1),
        stdoutEncoding: null,
      );
      if (result.exitCode == 0 && result.stdout is List<int>) {
        final bytes = Uint8List.fromList(result.stdout as List<int>);
        if (bytes.length > 8) {
          return [
            (
              name: 'screenshot-${DateTime.now().millisecondsSinceEpoch}.png',
              bytes: bytes,
            ),
          ];
        }
      }
    } catch (_) {
      // Tool not installed or clipboard does not contain PNG.
    }
  }
  return const [];
}
