import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

class DesktopUpdateInfo {
  const DesktopUpdateInfo({required this.version, required this.downloadUrl});

  final String version;
  final String downloadUrl;
}

/// Checks for newer MailIsle desktop releases using GitHub Releases with a
/// fallback to https://mailisle.com/version.json for regions where GitHub API
/// is slow or unreachable.
class DesktopUpdateChecker {
  static const String currentAppVersion = '1.0.5';
  static const String _defaultReleaseUrl =
      'https://github.com/answerwisedev/MailIsle/releases/latest';
  static const String _githubApiUrl =
      'https://api.github.com/repos/answerwisedev/MailIsle/releases/latest';
  static const String _fallbackUrl = 'https://mailisle.com/version.json';
  static const String _lastCheckKey = 'desktop_update_last_check_ms';
  static const String _dismissedKey = 'desktop_update_dismissed_tag';
  static const int _checkIntervalMs = 24 * 60 * 60 * 1000;

  static bool get supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  static bool isNewerVersion(String latest, String current) {
    List<int> parse(String v) => v
        .replaceFirst(RegExp(r'^[vV]'), '')
        .split('+')
        .first
        .split('-')
        .first
        .split('.')
        .map((s) => int.tryParse(s) ?? 0)
        .toList();
    final a = parse(latest);
    final b = parse(current);
    final len = a.length > b.length ? a.length : b.length;
    for (var i = 0; i < len; i++) {
      final av = i < a.length ? a[i] : 0;
      final bv = i < b.length ? b[i] : 0;
      if (av != bv) return av > bv;
    }
    return false;
  }

  static Future<DesktopUpdateInfo?> _fetchFromGitHub() async {
    final res = await http
        .get(
          Uri.parse(_githubApiUrl),
          headers: const {'Accept': 'application/vnd.github+json'},
        )
        .timeout(const Duration(seconds: 6));
    if (res.statusCode != 200) return null;
    final data = jsonDecode(res.body);
    if (data is! Map<String, dynamic>) return null;
    final tag = (data['tag_name'] as String? ?? '').trim();
    if (tag.isEmpty) return null;
    final url = (data['html_url'] as String? ?? _defaultReleaseUrl).trim();
    return DesktopUpdateInfo(
      version: tag.startsWith('v') || tag.startsWith('V') ? tag : 'v$tag',
      downloadUrl: url.isEmpty ? _defaultReleaseUrl : url,
    );
  }

  static Future<DesktopUpdateInfo?> _fetchFromFallback() async {
    final res = await http
        .get(
          Uri.parse(_fallbackUrl),
          headers: const {'Accept': 'application/json'},
        )
        .timeout(const Duration(seconds: 6));
    if (res.statusCode != 200) return null;
    final data = jsonDecode(res.body);
    if (data is! Map<String, dynamic>) return null;
    final ver = (data['version'] as String? ?? '').trim();
    if (ver.isEmpty) return null;
    final url = (data['url'] as String? ?? _defaultReleaseUrl).trim();
    return DesktopUpdateInfo(
      version: ver.startsWith('v') || ver.startsWith('V') ? ver : 'v$ver',
      downloadUrl: url.isEmpty ? _defaultReleaseUrl : url,
    );
  }

  /// Fetches the latest release info (GitHub primary, mailisle.com fallback).
  /// Returns `null` if both endpoints are unreachable.
  static Future<DesktopUpdateInfo?> fetchLatestRelease() async {
    try {
      final gh = await _fetchFromGitHub();
      if (gh != null) return gh;
    } catch (_) {
      // Fall through to mailisle.com mirror.
    }
    try {
      return await _fetchFromFallback();
    } catch (_) {
      return null;
    }
  }

  /// Performs a silent background check at most once every 24 hours.
  /// Returns [DesktopUpdateInfo] only when a newer, non-dismissed release exists.
  static Future<DesktopUpdateInfo?> checkSilentlyIfDue() async {
    if (!supported) return null;
    try {
      final prefs = await SharedPreferences.getInstance();
      final now = DateTime.now().millisecondsSinceEpoch;
      final last = prefs.getInt(_lastCheckKey) ?? 0;
      if (now - last < _checkIntervalMs) return null;
      await prefs.setInt(_lastCheckKey, now);
      final latest = await fetchLatestRelease();
      if (latest == null ||
          !isNewerVersion(latest.version, currentAppVersion)) {
        return null;
      }
      final dismissed = prefs.getString(_dismissedKey);
      if (dismissed == latest.version) return null;
      return latest;
    } catch (_) {
      return null;
    }
  }

  static Future<void> dismissVersion(String version) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_dismissedKey, version);
    } catch (_) {}
  }
}
