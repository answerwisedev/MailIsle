part of 'app_state.dart';

extension AppStatePrefsAndFolders on AppState {
  Future<List<Json>> fetchAccountFolders(String accountId) async {
    if (!authenticated) return const [];
    final target = account(accountId);
    if (target == null) return const [];
    final cached = _folderSnapshots[target];
    if (cached != null &&
        cached.version == _sessionVersion &&
        cached.age.elapsed < const Duration(seconds: 30)) {
      return cached.folders;
    }
    final data = await api.request('GET', '/accounts/$accountId/folders');
    final result = (data as List).cast<Json>();
    _folderSnapshots[target] = (
      version: _sessionVersion,
      folders: result,
      age: Stopwatch()..start(),
    );
    return result;
  }

  List<String> get ownAddresses {
    final seen = <String>{};
    for (final a in accounts) {
      final primary = a.email.trim().toLowerCase();
      if (primary.isNotEmpty) seen.add(primary);
      for (final id in a.identities) {
        final addr = id.email.trim().toLowerCase();
        if (addr.isNotEmpty) seen.add(addr);
      }
    }
    return seen.toList();
  }

  String signatureFor(String accountId, [String? fromEmail]) {
    final target = account(accountId);
    if (target == null) return '';
    final normalizedFrom = fromEmail?.trim().toLowerCase();
    if (normalizedFrom != null && normalizedFrom.isNotEmpty) {
      for (final id in target.identities) {
        if (id.email.trim().toLowerCase() == normalizedFrom &&
            id.signature.trim().isNotEmpty) {
          return id.signature.trim();
        }
      }
    }
    return target.signature.trim();
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    themeMode = mode;
    _notify();
    final key = switch (mode) {
      ThemeMode.dark => 'dark',
      ThemeMode.light => 'light',
      ThemeMode.system => 'system',
    };
    await storage.setPreference('ui_theme', key);
  }

  Future<void> setLocaleCode(String code) async {
    localeCode = code == 'en' ? 'en' : 'zh';
    setActiveLocaleCode(localeCode);
    _notify();
    await storage.setPreference('ui_locale', localeCode);
  }

  Future<void> setHomeMode(String mode) async {
    homeMode = mode == 'chat' ? 'chat' : 'mail';
    _notify();
    await storage.setPreference('ui_home_mode', homeMode);
  }

  Future<void> setCompactList(bool value) async {
    if (compactList == value) return;
    compactList = value;
    _notify();
    await storage.setPreference('ui_compact_list', value ? '1' : '0');
  }

  Future<void> setSingleKeyShortcuts(bool value) async {
    if (singleKeyShortcuts == value) return;
    singleKeyShortcuts = value;
    _notify();
    await storage.setPreference(
      'ui_single_key_shortcuts',
      value ? '1' : '0',
    );
  }

  Future<void> setReaderFontScale(double value) async {
    final next = value.clamp(0.85, 1.4);
    if ((readerFontScale - next).abs() < 0.001) return;
    readerFontScale = next;
    _notify();
    await storage.setPreference(
      'ui_reader_font_scale',
      next.toStringAsFixed(2),
    );
  }

  int unreadCountForAccount(String? accountId) {
    final convUnread = visibleConversations
        .where(
          (c) =>
              !c.archived &&
              (accountId == null || c.includesAccount(accountId)),
        )
        .fold<int>(0, (sum, c) => sum + c.unreadForAccount(accountId));
    final listUnread = messages
        .where(
          (m) =>
              m.unread &&
              m.inInbox &&
              messageSnoozedUntil(m.id) == null &&
              (accountId == null || m.accountId == accountId),
        )
        .length;
    if (visibleConversations.isNotEmpty) return convUnread;
    return listUnread;
  }

  Future<({double? sidebar, double? list})> loadDesktopPaneWidths() async {
    final values = await Future.wait([
      storage.preference('ui_sidebar_width'),
      storage.preference('ui_list_width'),
    ]);
    return (
      sidebar: double.tryParse(values[0] ?? ''),
      list: double.tryParse(values[1] ?? ''),
    );
  }

  Future<void> saveDesktopPaneWidths({double? sidebar, double? list}) async {
    if (sidebar != null) {
      await storage.setPreference(
        'ui_sidebar_width',
        sidebar.round().toString(),
      );
    }
    if (list != null) {
      await storage.setPreference('ui_list_width', list.round().toString());
    }
  }

  Future<Json> createFolder(String accountId, String name) async {
    final data = await api.request(
      'POST',
      '/accounts/${Uri.encodeComponent(accountId)}/folders',
      body: {'name': name},
    );
    final created = data as Json;
    if (selectedAccountId == accountId) {
      folders = [...folders, created];
      _notify();
    }
    final target = account(accountId);
    if (target != null) _folderSnapshots[target] = null;
    return created;
  }

  Future<void> deleteFolder(String accountId, String path) async {
    await api.request(
      'DELETE',
      '/accounts/${Uri.encodeComponent(accountId)}/folders',
      query: {'path': path},
    );
    if (selectedAccountId == accountId) {
      folders = folders.where((f) => f['path'] != path).toList();
      if (folder == path) {
        unawaited(selectMailbox(accountId, 'INBOX'));
      } else {
        _notify();
      }
    }
    final target = account(accountId);
    if (target != null) _folderSnapshots[target] = null;
  }

  void setFilter(String value) {
    filter = value;
    _notify();
  }

  void clearError() {
    error = null;
    _notify();
  }
}
