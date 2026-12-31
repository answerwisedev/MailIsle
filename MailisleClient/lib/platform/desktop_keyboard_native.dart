import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:flutter/foundation.dart';

typedef _GetKeyStateNative = ffi.Int16 Function(ffi.Int32 vKey);
typedef _GetKeyStateDart = int Function(int vKey);

const int _vkControl = 0x11;
const int _vkMenu = 0x12; // Alt
const int _vkLWin = 0x5B;
const int _vkRWin = 0x5C;

ffi.DynamicLibrary? _user32;
_GetKeyStateDart? _getKeyState;
_GetKeyStateDart? _getAsyncKeyState;
bool _win32Checked = false;

/// Test hook allowing unit tests on any host OS to simulate a native modifier
/// state that Flutter's HardwareKeyboard cache missed.
@visibleForTesting
bool? debugNativeControlOrMetaOverride;

/// Test hook allowing unit tests to simulate native Alt key state.
@visibleForTesting
bool? debugNativeAltOverride;

void _ensureWin32Loaded() {
  if (_win32Checked) return;
  _win32Checked = true;
  if (!Platform.isWindows) return;
  try {
    final lib = ffi.DynamicLibrary.open('user32.dll');
    _user32 = lib;
    _getKeyState = lib.lookupFunction<_GetKeyStateNative, _GetKeyStateDart>(
      'GetKeyState',
    );
    _getAsyncKeyState = lib
        .lookupFunction<_GetKeyStateNative, _GetKeyStateDart>(
          'GetAsyncKeyState',
        );
  } catch (_) {
    _user32 = null;
    _getKeyState = null;
    _getAsyncKeyState = null;
  }
}

bool _isVkPressed(int vk) {
  final syncState = _getKeyState?.call(vk) ?? 0;
  if ((syncState & 0x8000) != 0) return true;
  final asyncState = _getAsyncKeyState?.call(vk) ?? 0;
  return (asyncState & 0x8000) != 0;
}

/// Synchronously checks Win32 Ctrl/Win key state on Windows so synthetic
/// Ctrl+C keystrokes injected by third-party double-click / dictionary tools
/// are never mistaken for bare single-key shortcuts like `C`.
bool isNativeControlOrMetaPressed() {
  final override = debugNativeControlOrMetaOverride;
  if (override != null) return override;
  if (!Platform.isWindows) return false;
  _ensureWin32Loaded();
  if (_user32 == null) return false;
  return _isVkPressed(_vkControl) ||
      _isVkPressed(_vkLWin) ||
      _isVkPressed(_vkRWin);
}

/// Synchronously checks Win32 Alt key state on Windows.
bool isNativeAltPressed() {
  final override = debugNativeAltOverride;
  if (override != null) return override;
  if (!Platform.isWindows) return false;
  _ensureWin32Loaded();
  if (_user32 == null) return false;
  return _isVkPressed(_vkMenu);
}
