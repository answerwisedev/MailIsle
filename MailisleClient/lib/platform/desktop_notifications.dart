import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Native desktop notification banner & Dock unread badge bridge (macOS).
class DesktopNotifications {
  static const _channel = MethodChannel(
    'ac.answer.mailisle/desktop_notifications',
  );

  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  /// Tray / Dock unread badge is supported on all desktop platforms.
  static bool get badgeSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  static Future<bool> requestPermission() async {
    if (!supported) return false;
    try {
      return await _channel.invokeMethod<bool>('requestPermission') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<bool> show({
    required String id,
    required String title,
    required String body,
  }) async {
    if (!supported) return false;
    try {
      return await _channel.invokeMethod<bool>('show', {
            'id': id,
            'title': title,
            'body': body,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<void> setBadge(int unreadCount) async {
    if (!badgeSupported) return;
    try {
      await _channel.invokeMethod<void>('setBadge', {'count': unreadCount});
    } on MissingPluginException {
      // Ignored in tests or builds without the macOS channel.
    } on PlatformException {
      // Never block inbox rendering on Dock badge updates.
    }
  }
}
