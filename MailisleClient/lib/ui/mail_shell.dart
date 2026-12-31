import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../models.dart';
import '../offline_outbox.dart';
import '../platform/desktop_keyboard.dart';
import '../platform/desktop_notifications.dart';
import '../platform/desktop_update_checker.dart';
import 'account_dialog.dart';
import 'command_palette_dialog.dart';
import 'compose_dialog.dart';
import 'desktop_efficiency.dart';
import 'draft_list.dart';
import 'hub_dialogs.dart';
import 'mcp_tokens_dialog.dart';
import 'message_reader.dart';
import 'productivity_dialog.dart';
import 'settings_dialog.dart';
import 'theme.dart';

part 'mail_shell_list.dart';
part 'mail_shell_navigation.dart';
part 'mail_shell_search.dart';

class MailShell extends StatefulWidget {
  const MailShell({super.key, this.autoSync = false});
  final bool autoSync;
  @override
  State<MailShell> createState() => _MailShellState();
}

class _MailShellState extends State<MailShell> with WidgetsBindingObserver {
  void _update(VoidCallback fn) => setState(fn);
  MessageReader? _detail;
  VoidCallback? _cancelDetail;
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _listScroll = ScrollController();
  final _rowIndices = Expando<Map<String, int>>();
  bool _unreadOnly = false;
  bool _starredOnly = false;
  bool _attachmentsOnly = false;
  bool _snoozedOnly = false;
  bool _threadMode = false;
  String? _triageFilter; // null | 'PEOPLE' | 'NOTIFICATIONS'
  bool _selecting = false;
  bool _batchBusy = false;
  bool _fullTextSearching = false;
  int _searchVersion = 0;
  List<MailSummary>? _fullTextResults;
  bool _unreadLoading = false;
  int _unreadVersion = 0;
  List<MailSummary>? _unreadResults;
  String? _filterLabelId;
  List<MailSummary>? _labelResults;
  final _expandedThreads = <String>{};
  final _selectedIds = <String>{};
  final _pendingArchiveIds = <String>{};
  final _seenDesktopIds = <String>{};
  bool _desktopSeeded = false;
  bool _desktopShowPreview = true;
  bool _markingAllRead = false;
  String? _hoveredMessageId;
  double _sidebarWidth = 232;
  double _listPaneWidth = 396;
  final _translateSignal = ValueNotifier<int>(0);
  final _shellFocus = FocusNode();
  DateTime? _lastPrimaryPointerDownAt;
  Offset? _lastPrimaryPointerDownPos;
  DateTime? _suppressSingleKeyUntil;
  int _lastDesktopBadge = -1;
  DesktopUpdateInfo? _availableUpdate;
  Timer? _syncTimer;
  bool _monitored = false;
  int _watchGeneration = 0;
  Completer<void>? _watchAbort;
  Timer? _watchDelay;
  Completer<void>? _watchPause;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final state = context.read<AppState>();
      unawaited(state.loadOfflineOutbox());
      unawaited(
        state.loadDesktopPaneWidths().then((widths) {
          if (!mounted) return;
          final nextSidebar = widths.sidebar?.clamp(180.0, 340.0);
          final nextList = widths.list?.clamp(300.0, 560.0);
          if ((nextSidebar != null && nextSidebar != _sidebarWidth) ||
              (nextList != null && nextList != _listPaneWidth)) {
            setState(() {
              if (nextSidebar != null) _sidebarWidth = nextSidebar;
              if (nextList != null) _listPaneWidth = nextList;
            });
          }
        }).catchError((Object _) {}),
      );
      if (widget.autoSync && state.authenticated) {
        if (DesktopNotifications.supported) {
          unawaited(DesktopNotifications.requestPermission());
          unawaited(
            state
                .loadPushSettings()
                .then((data) {
                  if (mounted) {
                    _desktopShowPreview = data['showPreview'] != false;
                  }
                })
                .catchError((Object _) {}),
          );
        }
        if (state.accounts.isNotEmpty) {
          unawaited(
            state
                .loadInbox(showCached: true, cached: true)
                .then((_) {
                  if (!mounted) return;
                  _handleDesktopNotifications(state);
                  unawaited(state.prefetchTopMessages());
                })
                .catchError((Object _) {}),
          );
        }
        if (state.labels.isEmpty) {
          unawaited(state.loadLabels().catchError((_) {}));
        }
        if (state.savedSearches.isEmpty) {
          unawaited(state.loadSavedSearches().catchError((_) {}));
        }
        unawaited(state.loadMessageTriageState());
        unawaited(state.registerMobilePush());
        if (DesktopUpdateChecker.supported) {
          unawaited(
            DesktopUpdateChecker.checkSilentlyIfDue().then((info) {
              if (mounted && info != null) {
                setState(() => _availableUpdate = info);
              }
            }),
          );
        }
        _scheduleAutoSync();
        unawaited(_watchChanges());
      }
    });
  }

  void _scheduleAutoSync() {
    _syncTimer?.cancel();
    if (!widget.autoSync) return;
    _syncTimer = Timer.periodic(Duration(seconds: _monitored ? 60 : 15), (_) {
      if (!mounted) return;
      final state = context.read<AppState>();
      if (state.authenticated && state.accounts.isNotEmpty) {
        unawaited(
          state
              .loadInbox(cached: true)
              .then((_) {
                if (mounted) _handleDesktopNotifications(state);
              })
              .catchError((Object _) {}),
        );
      }
    });
  }

  void _stopWatching() {
    final abort = _watchAbort;
    _watchAbort = null;
    if (abort != null && !abort.isCompleted) abort.complete();
    _watchDelay?.cancel();
    _watchDelay = null;
    final pause = _watchPause;
    _watchPause = null;
    if (pause != null && !pause.isCompleted) pause.complete();
  }

  Future<void> _pauseWatch(Duration duration) {
    final pause = _watchPause = Completer<void>();
    _watchDelay?.cancel();
    _watchDelay = Timer(duration, () {
      if (!pause.isCompleted) pause.complete();
    });
    return pause.future;
  }

  Future<void> _watchChanges() async {
    final generation = ++_watchGeneration;
    _stopWatching();
    final abort = _watchAbort = Completer<void>();
    bool current() {
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      final allowBackground = DesktopNotifications.supported;
      return mounted &&
          widget.autoSync &&
          generation == _watchGeneration &&
          (allowBackground ||
              lifecycle == null ||
              lifecycle == AppLifecycleState.resumed);
    }

    final state = context.read<AppState>();
    int? revision;
    var failures = 0;
    while (current()) {
      final version = state.sessionVersion;
      final asked = DateTime.now();
      try {
        final change = await state.waitForChanges(
          revision,
          abortTrigger: abort.future,
        );
        if (!current() || change == null) break;
        failures = 0;
        if (version != state.sessionVersion) {
          revision = null;
          continue;
        }
        final monitored = change.live || change.fastPolling;
        if (_monitored != monitored) {
          _monitored = monitored;
          _scheduleAutoSync();
        }
        if (change.revision != revision) {
          // Never accept a request started before this revision as its fresh inbox.
          await state.refreshChangedConversations(
            revision == null ? null : change.delta,
          );
          if (!current() || version != state.sessionVersion) continue;
          await Future.wait([
            state.refreshChangedInbox(),
            state.loadMessageTriageState(),
            if (change.delta == null || state.labels.isNotEmpty)
              state.loadLabels().catchError((_) {}),
          ]);
          if (!current() || version != state.sessionVersion) continue;
          _handleDesktopNotifications(state);
          unawaited(state.prefetchTopMessages());
          if (_fullTextResults != null && !_fullTextSearching) {
            unawaited(_runFullTextSearch(state, refresh: true));
          } else if (_filterLabelId != null) {
            unawaited(_selectLabelFilter(state, _filterLabelId, refresh: true));
          } else if (_shouldQueryUnread(state)) {
            unawaited(_loadUnreadInbox(state, refresh: true));
          }
        } else if (revision != null &&
            DateTime.now().difference(asked) < const Duration(seconds: 2)) {
          await _pauseWatch(const Duration(seconds: 5));
        }
        revision = change.revision;
      } catch (_) {
        if (!current()) break;
        if (_monitored) {
          _monitored = false;
          _scheduleAutoSync();
        }
        failures++;
        await _pauseWatch(Duration(seconds: (5 * failures).clamp(5, 60)));
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!widget.autoSync) return;
    if (state == AppLifecycleState.resumed) {
      _scheduleAutoSync();
      unawaited(_watchChanges());
      final app = context.read<AppState>();
      if (app.authenticated && app.accounts.isNotEmpty) {
        unawaited(app.loadInbox(cached: true));
      }
    } else if (!DesktopNotifications.supported &&
        (state == AppLifecycleState.paused ||
            state == AppLifecycleState.inactive)) {
      _syncTimer?.cancel();
      _watchGeneration++;
      _stopWatching();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _syncTimer?.cancel();
    _watchGeneration++;
    _stopWatching();
    _cancelDetail?.call();
    _search.dispose();
    _searchFocus.dispose();
    _listScroll.dispose();
    _translateSignal.dispose();
    _shellFocus.dispose();
    super.dispose();
  }

  static final _notifAddress = RegExp(
    r'(no-?reply|donotreply|notification|newsletter|mailer-daemon|alert|digest|billing|support|service|system|info@|news@|updates@)',
    caseSensitive: false,
  );

  static String _triageCategory(
    MailSummary m,
    Map<String, String> convCategories,
  ) {
    final email = m.from.email.trim().toLowerCase();
    final known = convCategories[email];
    if (known != null) return known;
    return _notifAddress.hasMatch(email) ? 'NOTIFICATIONS' : 'PEOPLE';
  }

  static String normalizeThreadKey(MailSummary m) {
    final cleaned = m.subject
        .trim()
        .replaceAll(
          RegExp(r'^((re|fwd?|fw|回复|转发)\s*[:：]\s*)+', caseSensitive: false),
          '',
        )
        .trim()
        .toLowerCase();
    return '${m.accountId}|${cleaned.isEmpty ? m.id : cleaned}';
  }

  void _handleDesktopNotifications(AppState state) {
    if (!DesktopNotifications.badgeSupported || !widget.autoSync) return;
    if (state.selectedAccountId != null || state.folder != 'INBOX') return;
    final list = state.messages;
    final unreadCount = list.where((m) => m.unread && m.inInbox).length;
    if (unreadCount != _lastDesktopBadge) {
      _lastDesktopBadge = unreadCount;
      unawaited(DesktopNotifications.setBadge(unreadCount));
    }
    if (!DesktopNotifications.supported) return;
    if (!_desktopSeeded) {
      if (list.isNotEmpty) {
        for (final m in list) {
          _seenDesktopIds.add(m.id);
        }
        _desktopSeeded = true;
      }
      return;
    }
    final cutoff = DateTime.now().millisecondsSinceEpoch - 15 * 60 * 1000;
    var notified = 0;
    for (final m in list) {
      if (_seenDesktopIds.add(m.id) &&
          m.unread &&
          m.inInbox &&
          !m.outgoing &&
          m.receivedAt >= cutoff &&
          notified < 3) {
        final sender = m.from.name.trim().isNotEmpty
            ? m.from.name.trim()
            : m.from.email.trim();
        final subject = m.subject.trim().isNotEmpty
            ? m.subject.trim()
            : trLocale('（无主题）', '(No subject)');
        unawaited(
          DesktopNotifications.show(
            id: m.id,
            title: _desktopShowPreview
                ? (sender.isEmpty ? trLocale('新邮件', 'New Mail') : sender)
                : trLocale('信屿 MailIsle', 'MailIsle'),
            body: _desktopShowPreview
                ? subject
                : trLocale('收到一封新邮件', 'You received a new email'),
          ),
        );
        notified++;
      }
    }
    while (_seenDesktopIds.length > 500) {
      _seenDesktopIds.remove(_seenDesktopIds.first);
    }
  }

  Future<void> _scheduleSwipeArchive(AppState state, MailSummary m) async {
    HapticFeedback.mediumImpact();
    if (_pendingArchiveIds.contains(m.id)) return;
    setState(() => _pendingArchiveIds.add(m.id));
    try {
      final token = await state.archiveMessage(m);
      if (mounted) {
        _removeFromUnreadResults([m.id]);
        showMailAction(context, trCode(state.localeCode, '已归档', 'Archived'), token);
      }
    } catch (error) {
      if (mounted) showError(context, error);
    } finally {
      // A fast response can arrive before Flutter removes the dismissed row.
      await WidgetsBinding.instance.endOfFrame;
      if (mounted) setState(() => _pendingArchiveIds.remove(m.id));
    }
  }

  Future<void> _selectLabelFilter(AppState state, String? labelId, {bool refresh = false}) async {
    final version = state.sessionVersion;
    setState(() {
      _filterLabelId = labelId;
      if (!refresh) _selectedIds.clear();
    });
    if (labelId == null) {
      setState(() => _labelResults = null);
      return;
    }
    try {
      final results = await state.getMessagesForLabel(labelId);
      if (mounted && version == state.sessionVersion && _filterLabelId == labelId) {
        setState(() {
          _labelResults = results;
          _selectedIds.retainAll(results.map((m) => m.id));
        });
      }
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _openById(AppState state, String id) async {
    final isWide = MediaQuery.sizeOf(context).width >= 1020;
    final match = state.messages.where((m) => m.id == id).firstOrNull;
    if (match != null) {
      _open(match, isWide);
      return;
    }
    try {
      final raw = await state.api.request(
        'GET',
        '/messages/${Uri.encodeComponent(id)}',
      );
      if (!mounted || raw is! Json) return;
      final detail = MailDetail.fromJson(raw);
      _open(detail.summary, isWide);
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  void _open(MailSummary summary, bool wide) {
    final state = context.read<AppState>();
    final inTrash = state.isTrashMessage(summary);
    final preview = state.messagePreview(summary);
    final future = state.openMessage(summary);
    if (widget.autoSync) {
      unawaited(
        future
            .then((_) => state.prefetchAdjacentMessages(summary.id))
            .catchError((Object _) {}),
      );
    }
    void cancel() => state.cancelMessageLoad(future);
    void showDeleted() {
      if (!mounted) return;
      setState(() {
        _fullTextResults = _fullTextResults
            ?.where((m) => m.id != summary.id)
            .toList();
        _unreadResults = _unreadResults
            ?.where((m) => m.id != summary.id)
            .toList();
        _selectedIds.remove(summary.id);
      });
      showError(context, trCode(state.localeCode, '邮件已永久删除', 'Message permanently deleted'));
    }

    if (wide) {
      _cancelDetail = cancel;
      setState(() {
        _detail = MessageReader(
          key: ValueKey(summary.id),
          future: future,
          initialDetail: preview,
          allowPermanentDelete: inTrash,
          translateTrigger: _translateSignal,
          onDeleted: () {
            if (mounted && identical(_detail?.future, future)) {
              setState(() {
                _detail = null;
                _cancelDetail = null;
              });
            }
            showDeleted();
          },
        );
      });
    } else {
      final route = MaterialPageRoute<void>(
        builder: (readerContext) => PopScope<void>(
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) cancel();
          },
          child: Scaffold(
            appBar: AppBar(title: Text(trCode(state.localeCode, '邮件', 'Mail'))),
            body: MessageReader(
              future: future,
              initialDetail: preview,
              allowPermanentDelete: inTrash,
              onDeleted: () {
                if (readerContext.mounted &&
                    ModalRoute.of(readerContext)?.isCurrent == true) {
                  Navigator.of(readerContext).pop();
                }
                showDeleted();
              },
            ),
          ),
        ),
      );
      unawaited(Navigator.push(context, route));
      unawaited(route.completed.whenComplete(cancel));
    }
  }

  bool _shouldQueryUnread(AppState state) =>
      _unreadOnly &&
      state.folder.toUpperCase() == 'INBOX' &&
      _filterLabelId == null &&
      _fullTextResults == null &&
      _search.text.trim().isEmpty;

  void _removeFromUnreadResults(Iterable<String> ids) {
    if (_unreadResults == null) return;
    final gone = ids.toSet();
    if (gone.isEmpty) return;
    setState(() {
      _unreadResults = _unreadResults!.where((m) => !gone.contains(m.id)).toList();
    });
  }

  void _updateUnreadResultFlags(MailSummary target, {bool? unread, bool? starred}) {
    if (_unreadResults == null) return;
    final idx = _unreadResults!.indexWhere(
      (m) => m.accountId == target.accountId && m.id == target.id,
    );
    if (idx < 0) return;
    setState(() {
      final next = List.of(_unreadResults!);
      next[idx] = next[idx].withFlags(unread: unread, starred: starred);
      _unreadResults = next;
    });
  }

  Future<void> _loadUnreadInbox(AppState state, {bool refresh = false}) async {
    final request = ++_unreadVersion,
        key = state.inboxKey,
        version = state.sessionVersion;
    if (!_shouldQueryUnread(state)) {
      if (mounted && (_unreadResults != null || _unreadLoading)) {
        setState(() {
          _unreadResults = null;
          _unreadLoading = false;
        });
      }
      return;
    }
    if (!refresh) {
      setState(() => _unreadLoading = true);
    }
    try {
      final results = await state.searchLocalMessages(
        query: 'in:inbox',
        accountId: state.selectedAccountId,
        hasAttachment: _attachmentsOnly,
        unreadOnly: true,
        limit: 100,
      );
      if (mounted &&
          request == _unreadVersion &&
          key == state.inboxKey &&
          version == state.sessionVersion &&
          _shouldQueryUnread(state)) {
        setState(() {
          _unreadResults = results;
          if (refresh) {
            _selectedIds.retainAll(results.map((m) => m.id));
          }
        });
      }
    } catch (_) {
      // Fall back silently to locally loaded inbox messages if server search fails.
    } finally {
      if (mounted && request == _unreadVersion && _unreadLoading) {
        setState(() => _unreadLoading = false);
      }
    }
  }

  Future<void> _runFullTextSearch(AppState state, {bool refresh = false}) async {
    final request = ++_searchVersion,
        key = state.inboxKey,
        version = state.sessionVersion;
    final q = _search.text.trim();
    if (q.isEmpty) {
      setState(() {
        _fullTextResults = null;
        _fullTextSearching = false;
        _searchVersion++;
      });
      return;
    }
    setState(() => _fullTextSearching = true);
    try {
      final results = await state.searchLocalMessages(
        query: q,
        accountId: state.selectedAccountId,
        hasAttachment: _attachmentsOnly,
        unreadOnly: _unreadOnly,
      );
      if (mounted &&
          request == _searchVersion &&
          key == state.inboxKey &&
          version == state.sessionVersion &&
          _search.text.trim() == q) {
        setState(() {
          _fullTextResults = results;
          _filterLabelId = null;
          if (refresh) {
            _selectedIds.retainAll(results.map((m) => m.id));
          } else {
            _selectedIds.clear();
          }
        });
      }
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted && request == _searchVersion) {
        setState(() => _fullTextSearching = false);
      }
    }
  }

  void _toggleSelection(String id) {
    if (_selectedIds.length >= 50 && !_selectedIds.contains(id)) {
      showError(context, trLocale('每次最多选择 50 封', 'You can select up to 50 messages at a time'));
      return;
    }
    setState(() {
      if (!_selectedIds.add(id)) {
        _selectedIds.remove(id);
      }
      if (_selectedIds.isEmpty) _selecting = false;
    });
  }

  Future<bool> _confirmTrash(
    AppState state,
    int count, {
    int? protected,
  }) async {
    final email = state.account(state.selectedAccountId!)!.email;
    String t(String zh, String en) => trCode(state.localeCode, zh, en);
    final title = protected == null
        ? t('永久删除所选邮件', 'Delete selection forever')
        : t('清空垃圾箱', 'Empty Trash');
    return await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(title),
            content: Text(
              t(
                    '将从 $email 永久删除 $count 封邮件。此操作无法撤销。',
                    'Permanently delete $count messages from $email? This cannot be undone.',
                  ) +
                  ((protected ?? 0) > 0
                      ? t(
                          '\n另有 $protected 封同时位于其他文件夹，将保留。',
                          '\n$protected messages in other folders will be kept.',
                        )
                      : ''),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(t('取消', 'Cancel')),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(ctx).colorScheme.error,
                ),
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(t('永久删除', 'Delete forever')),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _emptyTrash(AppState state) async {
    if (_batchBusy || !state.inTrashFolder) return;
    final id = state.selectedAccountId!,
        key = state.inboxKey,
        version = state.sessionVersion;
    final updated = state.account(id)?.updatedAt;
    bool current() =>
        mounted &&
        version == state.sessionVersion &&
        key == state.inboxKey &&
        updated != null &&
        updated == state.account(id)?.updatedAt &&
        state.inTrashFolder;
    setState(() => _batchBusy = true);
    try {
      final preview = await state.trashPreview(id);
      if (!current()) return;
      final count = preview['count'] as int,
          kept = preview['protectedCount'] as int;
      if (count == 0) {
        if (mounted) {
          showMailAction(
            context,
            kept == 0
                ? trCode(state.localeCode, '垃圾箱为空', 'Trash is empty')
                : trCode(
                    state.localeCode,
                    '已保留 $kept 封同时位于其他文件夹的邮件',
                    'Kept $kept message(s) also in other folders',
                  ),
            null,
          );
        }
        return;
      }
      if (!await _confirmTrash(state, count, protected: kept) || !current()) {
        return;
      }
      final result = await state.emptyTrash(
        id,
        preview['confirmation'] as String,
      );
      if (!mounted || !current()) return;
      _clearFilters(state);
      setState(() {
        _detail = null;
        _cancelDetail = null;
      });
      showMailAction(
        context,
        trCode(
          state.localeCode,
          '已永久删除 ${result['deleted']} 封，未确认 ${result['failed']} 封，保留 $kept 封',
          'Deleted ${result['deleted']}, unconfirmed ${result['failed']}, kept $kept',
        ),
        null,
      );
    } catch (e) {
      if (mounted && current()) showError(context, e);
    } finally {
      if (mounted) setState(() => _batchBusy = false);
    }
  }

  Future<void> _runBatch(
    AppState state,
    List<MailSummary> visible,
    String action, {
    String? folder,
  }) async {
    final targets = visible.where((m) => _selectedIds.contains(m.id)).toList();
    if (targets.isEmpty || _batchBusy) return;
    final permanent = action == 'PERMANENT_DELETE';
    final version = state.sessionVersion, key = state.inboxKey;
    final updated = state.account(targets.first.accountId)?.updatedAt;
    setState(() => _batchBusy = true);
    try {
      if (permanent) {
        if (!targets.every(state.isTrashMessage) || updated == null) {
          showError(
            context,
            trCode(state.localeCode, '只能选择当前垃圾箱内的邮件', 'Only messages in the current Trash folder can be selected'),
          );
          return;
        }
        if (!await _confirmTrash(state, targets.length) ||
            !mounted ||
            version != state.sessionVersion ||
            key != state.inboxKey ||
            state.account(targets.first.accountId)?.updatedAt != updated ||
            !targets.every(
              (m) => _selectedIds.contains(m.id) && state.isTrashMessage(m),
            )) {
          return;
        }
      }
      final result = await state.batchMailAction(
        targets,
        action,
        folder: folder,
      );
      if (!mounted || version != state.sessionVersion || key != state.inboxKey) {
        return;
      }
      setState(() {
        _selectedIds.removeAll(result.succeeded);
        _selecting = _selectedIds.isNotEmpty;
        if (action != 'MARK_READ' && action != 'MARK_UNREAD') {
          _fullTextResults = _fullTextResults
              ?.where((m) => !result.succeeded.contains(m.id))
              .toList();
          _labelResults = _labelResults
              ?.where((m) => !result.succeeded.contains(m.id))
              .toList();
          _unreadResults = _unreadResults
              ?.where((m) => !result.succeeded.contains(m.id))
              .toList();
        } else if (action == 'MARK_READ') {
          _unreadResults = _unreadResults
              ?.where((m) => !result.succeeded.contains(m.id))
              .toList();
        }
        if (permanent && state.selectedMessageId == null) {
          _detail = null;
          _cancelDetail = null;
        }
      });
      final label = switch (action) {
        'MARK_READ' => trCode(state.localeCode, '标为已读', 'marked as read'),
        'MARK_UNREAD' => trCode(state.localeCode, '标为未读', 'marked as unread'),
        'ARCHIVE' => trCode(state.localeCode, '归档', 'archived'),
        'SPAM' => trCode(state.localeCode, '标记垃圾邮件', 'reported as spam'),
        'TRASH' => trCode(state.localeCode, '移入垃圾箱', 'moved to Trash'),
        'PERMANENT_DELETE' => trCode(state.localeCode, '永久删除', 'permanently deleted'),
        'MOVE' => trCode(
          state.localeCode,
          '移动到 ${folder ?? '目标文件夹'}',
          'moved to ${folder ?? 'target folder'}',
        ),
        _ => trCode(state.localeCode, '处理', 'processed'),
      };
      final text = result.failed.isEmpty
          ? trCode(
              state.localeCode,
              '已将 ${result.succeeded.length} 封邮件$label',
              '${result.succeeded.length} message(s) $label',
            )
          : trCode(
              state.localeCode,
              '$label：成功 ${result.succeeded.length} 封，失败 ${result.failed.length} 封',
              '$label: ${result.succeeded.length} succeeded, ${result.failed.length} failed',
            );
      final partial =
          result.undoToken != null &&
          result.undoCount < result.succeeded.length;
      showMailAction(
        context,
        partial
            ? trCode(
                state.localeCode,
                '$text，可撤销 ${result.undoCount} 封',
                '$text (${result.undoCount} undoable)',
              )
            : text,
        permanent ? null : result.undoToken,
      );
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _batchBusy = false);
    }
  }

  Future<void> _pickBatchMoveFolder(
    AppState state,
    List<MailSummary> visible,
  ) async {
    final targets = visible.where((m) => _selectedIds.contains(m.id)).toList();
    if (targets.isEmpty) return;
    final accountIds = targets.map((m) => m.accountId).toSet();
    if (accountIds.length != 1) {
      showError(
        context,
        trCode(
          state.localeCode,
          '批量移动文件夹仅支持选择同一邮箱下的邮件',
          'Batch move only supports messages from the same mailbox',
        ),
      );
      return;
    }
    List<Json> folders;
    try {
      folders = await state.fetchAccountFolders(accountIds.first);
    } catch (e) {
      if (mounted) showError(context, e);
      return;
    }
    if (!mounted || folders.isEmpty) return;
    final picked = await showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Text(trCode(state.localeCode, '批量移动到文件夹', 'Move selected to folder')),
        children: [
          for (final f in folders)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialogContext, f['path'] as String),
              child: Text(
                (f['name'] as String?)?.isNotEmpty == true
                    ? f['name'] as String
                    : f['path'] as String,
              ),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    await _runBatch(state, visible, 'MOVE', folder: picked);
  }

  List<MailSummary> _mergeUnreadSource(AppState state) {
    final extra = _unreadResults;
    if (extra == null || extra.isEmpty) return state.visibleMessages;
    final byId = <String, MailSummary>{for (final m in extra) m.id: m};
    // Live inbox rows hold the freshest local flag state and any newly arrived mail.
    for (final m in state.visibleMessages) {
      byId[m.id] = m;
    }
    final merged = byId.values.toList()
      ..sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
    return merged;
  }

  List<MailSummary> _filteredMessages(AppState state) {
    final matchingText = _filterLabelId != null
        ? (_labelResults ?? const <MailSummary>[])
        : _fullTextResults != null
        ? _fullTextResults!
        : _shouldQueryUnread(state)
        ? _mergeUnreadSource(state)
        : state.visibleMessages;
    final filteringStatus =
        _unreadOnly ||
        _starredOnly ||
        _attachmentsOnly ||
        _snoozedOnly ||
        _triageFilter != null;
    final convCategories = _triageFilter == null
        ? const <String, String>{}
        : {
            for (final c in state.conversations)
              c.contactEmail.trim().toLowerCase(): c.category,
          };
    final hasSnoozed = state.activeSnoozedCount > 0;
    final filtered =
        (filteringStatus || _pendingArchiveIds.isNotEmpty || hasSnoozed)
        ? matchingText
              .where((message) {
                if (_pendingArchiveIds.contains(message.id)) return false;
                final isSnoozed = state.messageSnoozedUntil(message.id) != null;
                if (_snoozedOnly) {
                  if (!isSnoozed) return false;
                } else if (isSnoozed) {
                  return false;
                }
                return (!_unreadOnly || message.unread) &&
                    (!_starredOnly || message.starred) &&
                    (!_attachmentsOnly || message.attachmentNames.isNotEmpty) &&
                    (_triageFilter == null ||
                        _triageCategory(message, convCategories) ==
                            _triageFilter);
              })
              .toList(growable: false)
        : matchingText;
    if (state.pinnedMessageIds.isEmpty || filtered.length <= 1) return filtered;
    final pinned = <MailSummary>[];
    final regular = <MailSummary>[];
    for (final m in filtered) {
      if (state.isMessagePinned(m.id)) {
        pinned.add(m);
      } else {
        regular.add(m);
      }
    }
    return pinned.isEmpty ? filtered : [...pinned, ...regular];
  }

  Future<void> _togglePinRow(AppState state, MailSummary m) async {
    final nextPinned = !state.isMessagePinned(m.id);
    try {
      await state.setMessagePinned(m, nextPinned);
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          duration: const Duration(milliseconds: 1600),
          content: Text(
            trCode(
              state.localeCode,
              nextPinned ? '已置顶到列表顶部' : '已取消置顶',
              nextPinned ? 'Pinned to top' : 'Unpinned',
            ),
          ),
        ),
      );
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  String _localTzLabel([DateTime? dt]) {
    final offset = (dt ?? DateTime.now()).timeZoneOffset;
    if (offset.inMinutes == 0) return 'UTC';
    final sign = offset.inMinutes > 0 ? '+' : '-';
    final absMin = offset.inMinutes.abs();
    final h = absMin ~/ 60;
    final m = absMin % 60;
    return m == 0
        ? 'UTC$sign$h'
        : 'UTC$sign$h:${m.toString().padLeft(2, '0')}';
  }

  String _formatSnoozeTime(DateTime dt) {
    final local = dt.toLocal();
    return '${local.toString().substring(5, 16)} (${_localTzLabel(local)})';
  }

  Future<int?> _pickCustomSnoozeTime(
    DateTime initial,
    String Function(String, String) t,
  ) async {
    final now = DateTime.now();
    final date = await showDatePicker(
      context: context,
      initialDate: initial.isAfter(now) ? initial : now,
      firstDate: DateTime(now.year, now.month, now.day),
      lastDate: now.add(const Duration(days: 365)),
    );
    if (date == null || !mounted) return null;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial),
    );
    if (time == null || !mounted) return null;
    final chosen = DateTime(
      date.year,
      date.month,
      date.day,
      time.hour,
      time.minute,
    );
    if (chosen.isBefore(DateTime.now().add(const Duration(minutes: 1)))) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text(t('请选择晚于当前时间的提醒时刻', 'Please choose a future snooze time')),
          ),
        );
      }
      return null;
    }
    return chosen.millisecondsSinceEpoch;
  }

  Future<void> _showSnoozePicker(
    AppState state,
    MailSummary m, {
    required bool wide,
  }) async {
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final now = DateTime.now();
    final tz = _localTzLabel(now);
    final in3Hours = now.add(const Duration(hours: 3));
    final tonight = DateTime(now.year, now.month, now.day, 19);
    final tonightTarget = tonight.isAfter(now)
        ? tonight
        : tonight.add(const Duration(days: 1));
    final tomorrowMorning = DateTime(now.year, now.month, now.day + 1, 9);
    final daysUntilMonday = (DateTime.monday - now.weekday + 7) % 7;
    final nextMonday = DateTime(
      now.year,
      now.month,
      now.day + (daysUntilMonday == 0 ? 7 : daysUntilMonday),
      9,
    );
    final currentlySnoozed = state.messageSnoozedUntil(m.id) != null;

    final picked = await showDialog<int?>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Row(
          children: [
            Expanded(child: Text(t('稍后提醒 (Snooze)', 'Snooze until…'))),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: softAccentBg(dialogContext),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                tz,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: accentColor(dialogContext),
                ),
              ),
            ),
          ],
        ),
        children: [
          SimpleDialogOption(
            onPressed: () =>
                Navigator.pop(dialogContext, in3Hours.millisecondsSinceEpoch),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.schedule_rounded),
              title: Text(t('3 小时后', 'In 3 hours')),
              subtitle: Text(_formatSnoozeTime(in3Hours)),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(
              dialogContext,
              tonightTarget.millisecondsSinceEpoch,
            ),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.nights_stay_outlined),
              title: Text(t('今晚 19:00', 'This evening (19:00)')),
              subtitle: Text(_formatSnoozeTime(tonightTarget)),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(
              dialogContext,
              tomorrowMorning.millisecondsSinceEpoch,
            ),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.wb_sunny_outlined),
              title: Text(t('明早 09:00', 'Tomorrow morning (09:00)')),
              subtitle: Text(_formatSnoozeTime(tomorrowMorning)),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(
              dialogContext,
              nextMonday.millisecondsSinceEpoch,
            ),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.date_range_outlined),
              title: Text(t('下周一 09:00', 'Next Monday (09:00)')),
              subtitle: Text(_formatSnoozeTime(nextMonday)),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext, -1),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.edit_calendar_outlined),
              title: Text(t('自定义提醒时间…', 'Pick custom date & time…')),
              subtitle: Text(t('按本地时区 ($tz)', 'Using local time ($tz)')),
            ),
          ),
          if (currentlySnoozed)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialogContext, 0),
              child: ListTile(
                dense: true,
                leading: const Icon(Icons.notifications_active_outlined),
                title: Text(t('取消稍后提醒（立即放回收件箱）', 'Unsnooze now')),
              ),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    final resolved = picked == -1
        ? await _pickCustomSnoozeTime(tomorrowMorning, t)
        : picked;
    if (resolved == null || !mounted) return;
    final until = resolved <= 0 ? null : resolved;
    if (until != null) {
      _advanceAfterRemoval(state, m, _filteredMessages(state), wide);
    }
    try {
      await state.setMessageSnoozed(m, until);
      if (!mounted) return;
      final label = until == null
          ? null
          : _formatSnoozeTime(DateTime.fromMillisecondsSinceEpoch(until));
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(
            until == null
                ? t('已恢复至收件箱', 'Moved back to Inbox')
                : t(
                    '已设置稍后提醒（$label），到期自动回到收件箱',
                    'Snoozed until $label — will return to Inbox on schedule',
                  ),
          ),
        ),
      );
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  bool _canArchive(AppState state, MailSummary m) =>
      !state.isTrashMessage(m) &&
      !m.isArchived &&
      !state.folder.toLowerCase().contains('archive') &&
      state.folder != '归档';

  void _advanceAfterRemoval(
    AppState state,
    MailSummary removed,
    List<MailSummary> visible,
    bool wide,
  ) {
    if (!wide || state.selectedMessageId != removed.id) return;
    final idx = visible.indexWhere((item) => item.id == removed.id);
    if (idx < 0) return;
    final next = idx + 1 < visible.length
        ? visible[idx + 1]
        : (idx > 0 ? visible[idx - 1] : null);
    if (next != null) {
      _open(next, true);
    } else {
      setState(() {
        _detail = null;
        _cancelDetail = null;
      });
    }
  }

  Future<void> _toggleReadRow(AppState state, MailSummary m) async {
    final markRead = m.unread;
    try {
      await state.markSeen(m, markRead);
      if (!mounted) return;
      _updateUnreadResultFlags(m, unread: !markRead);
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger?.hideCurrentSnackBar();
      messenger?.showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          duration: const Duration(milliseconds: 1600),
          content: Text(
            trCode(
              state.localeCode,
              markRead ? '已标为已读' : '已标为未读',
              markRead ? 'Marked as read' : 'Marked as unread',
            ),
          ),
        ),
      );
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _toggleStarRow(AppState state, MailSummary m) async {
    try {
      await state.setStarred(m, !m.starred);
      if (mounted) _updateUnreadResultFlags(m, starred: !m.starred);
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _trashRow(
    AppState state,
    MailSummary m, {
    required bool wide,
    List<MailSummary>? visible,
  }) async {
    final permanent = state.isTrashMessage(m);
    if (permanent) {
      final version = state.sessionVersion;
      final confirmed = await confirmPermanentDelete(context, m);
      if (!mounted ||
          confirmed != true ||
          version != state.sessionVersion ||
          !state.isTrashMessage(m)) {
        return;
      }
    }
    final list = visible ?? _filteredMessages(state);
    _advanceAfterRemoval(state, m, list, wide);
    try {
      String? token;
      if (permanent) {
        await state.permanentlyDelete(m);
      } else {
        token = await state.trashMessage(m);
      }
      if (!mounted) return;
      _removeFromUnreadResults([m.id]);
      showMailAction(
        context,
        permanent
            ? trCode(state.localeCode, '已永久删除', 'Permanently deleted')
            : trCode(state.localeCode, '已移入垃圾箱', 'Moved to Trash'),
        token,
      );
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _spamRow(
    AppState state,
    MailSummary m, {
    required bool wide,
  }) async {
    final list = _filteredMessages(state);
    _advanceAfterRemoval(state, m, list, wide);
    try {
      final token = await state.spamMessage(m);
      if (mounted) {
        _removeFromUnreadResults([m.id]);
        showMailAction(context, trCode(state.localeCode, '已标记为垃圾邮件', 'Marked as spam'), token);
      }
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _moveRowToFolder(
    AppState state,
    MailSummary m, {
    required bool wide,
  }) async {
    List<Json> folders;
    try {
      folders = await state.fetchAccountFolders(m.accountId);
    } catch (e) {
      if (mounted) showError(context, e);
      return;
    }
    if (!mounted || folders.isEmpty) return;
    final picked = await showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Text(trCode(state.localeCode, '移动到文件夹', 'Move to folder')),
        children: [
          for (final f in folders)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialogContext, f['path'] as String),
              child: Text(
                (f['name'] as String?)?.isNotEmpty == true
                    ? f['name'] as String
                    : f['path'] as String,
              ),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    _advanceAfterRemoval(state, m, _filteredMessages(state), wide);
    try {
      final token = await state.moveMessage(m, picked);
      if (mounted) {
        _removeFromUnreadResults([m.id]);
        showMailAction(context, trCode(state.localeCode, '已移动至 $picked', 'Moved to $picked'), token);
      }
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _manageRowLabels(AppState state, MailSummary m) async {
    if (state.labels.isEmpty) {
      try {
        await state.loadLabels();
      } catch (_) {}
    }
    if (!mounted) return;
    if (state.labels.isEmpty) {
      showError(
        context,
        trCode(state.localeCode, '请先在「设置 → 标签」中创建标签', 'Create a label in Settings → Labels first'),
      );
      return;
    }
    final selected = Set<String>.from(
      state.labelAssignments[m.id] ?? const <String>[],
    );
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setModalState) => AlertDialog(
          title: Text(trCode(state.localeCode, '设置邮件标签', 'Manage labels')),
          content: SizedBox(
            width: 320,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final label in state.labels)
                  CheckboxListTile(
                    dense: true,
                    value: selected.contains(label.id),
                    title: Row(
                      children: [
                        Container(
                          width: 10,
                          height: 10,
                          decoration: BoxDecoration(
                            color: parseHexColor(label.color),
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(child: Text(label.name)),
                      ],
                    ),
                    onChanged: (checked) => setModalState(() {
                      if (checked == true) {
                        selected.add(label.id);
                      } else {
                        selected.remove(label.id);
                      }
                    }),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(trCode(state.localeCode, '取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(trCode(state.localeCode, '保存', 'Save')),
            ),
          ],
        ),
      ),
    );
    if (saved != true || !mounted) return;
    try {
      await state.setMessageLabels(m.id, selected.toList());
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _composeForSummary(
    AppState state,
    MailSummary m, {
    bool reply = false,
    bool replyAll = false,
    bool forward = false,
  }) async {
    try {
      final detail = state.messagePreview(m) ?? await state.openMessage(m);
      if (!mounted) return;
      if (forward) {
        await showCompose(context, forward: detail);
      } else {
        await showCompose(context, reply: detail, replyAll: replyAll);
      }
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _showRowContextMenu(
    BuildContext context,
    AppState state,
    MailSummary m,
    Offset globalPosition,
    bool wide,
  ) async {
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final inTrash = state.isTrashMessage(m);
    final canArchive = _canArchive(state, m);
    final position = RelativeRect.fromRect(
      Rect.fromLTWH(globalPosition.dx, globalPosition.dy, 0, 0),
      Offset.zero & overlay.size,
    );
    final chosen = await showMenu<String>(
      context: context,
      position: position,
      items: <PopupMenuEntry<String>>[
        PopupMenuItem(
          value: 'reply',
          child: Row(
            children: [
              const Icon(Icons.reply_rounded, size: 18),
              const SizedBox(width: 10),
              Text(t('回复', 'Reply')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'replyAll',
          child: Row(
            children: [
              const Icon(Icons.reply_all_rounded, size: 18),
              const SizedBox(width: 10),
              Text(t('回复全部', 'Reply all')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'forward',
          child: Row(
            children: [
              const Icon(Icons.forward_rounded, size: 18),
              const SizedBox(width: 10),
              Text(t('转发', 'Forward')),
            ],
          ),
        ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: 'toggleRead',
          child: Row(
            children: [
              Icon(
                m.unread
                    ? Icons.mark_email_read_outlined
                    : Icons.mark_email_unread_outlined,
                size: 18,
              ),
              const SizedBox(width: 10),
              Text(
                m.unread
                    ? t('标为已读', 'Mark as read')
                    : t('标为未读', 'Mark as unread'),
              ),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'toggleStar',
          child: Row(
            children: [
              Icon(
                m.starred ? Icons.star_border_rounded : Icons.star_rounded,
                size: 18,
              ),
              const SizedBox(width: 10),
              Text(
                m.starred
                    ? t('取消星标', 'Remove star')
                    : t('添加星标', 'Add star'),
              ),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'togglePin',
          child: Row(
            children: [
              Icon(
                state.isMessagePinned(m.id)
                    ? Icons.push_pin_outlined
                    : Icons.push_pin_rounded,
                size: 18,
              ),
              const SizedBox(width: 10),
              Text(
                state.isMessagePinned(m.id)
                    ? t('取消置顶', 'Unpin')
                    : t('置顶邮件', 'Pin to top'),
              ),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'snooze',
          child: Row(
            children: [
              const Icon(Icons.schedule_rounded, size: 18),
              const SizedBox(width: 10),
              Text(
                state.messageSnoozedUntil(m.id) != null
                    ? t('修改 / 取消稍后提醒', 'Edit / unsnooze')
                    : t('稍后提醒…', 'Snooze…'),
              ),
            ],
          ),
        ),
        if (canArchive)
          PopupMenuItem(
            value: 'archive',
            child: Row(
              children: [
                const Icon(Icons.archive_outlined, size: 18),
                const SizedBox(width: 10),
                Text(t('归档', 'Archive')),
              ],
            ),
          ),
        PopupMenuItem(
          value: 'move',
          child: Row(
            children: [
              const Icon(Icons.drive_file_move_outline, size: 18),
              const SizedBox(width: 10),
              Text(t('移动到文件夹…', 'Move to folder…')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'labels',
          child: Row(
            children: [
              const Icon(Icons.label_outline, size: 18),
              const SizedBox(width: 10),
              Text(t('设置标签…', 'Labels…')),
            ],
          ),
        ),
        const PopupMenuDivider(),
        if (!inTrash)
          PopupMenuItem(
            value: 'spam',
            child: Row(
              children: [
                const Icon(Icons.report_gmailerrorred_outlined, size: 18),
                const SizedBox(width: 10),
                Text(t('标记为垃圾邮件', 'Mark as spam')),
              ],
            ),
          ),
        PopupMenuItem(
          value: 'trash',
          child: Row(
            children: [
              Icon(
                inTrash
                    ? Icons.delete_forever_outlined
                    : Icons.delete_outline,
                size: 18,
                color: Theme.of(context).colorScheme.error,
              ),
              const SizedBox(width: 10),
              Text(
                inTrash
                    ? t('永久删除', 'Delete permanently')
                    : t('移入垃圾箱', 'Move to Trash'),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ),
        ),
      ],
    );
    if (chosen == null || !mounted) return;
    switch (chosen) {
      case 'reply':
        unawaited(_composeForSummary(state, m, reply: true));
      case 'replyAll':
        unawaited(_composeForSummary(state, m, reply: true, replyAll: true));
      case 'forward':
        unawaited(_composeForSummary(state, m, forward: true));
      case 'toggleRead':
        unawaited(_toggleReadRow(state, m));
      case 'toggleStar':
        unawaited(_toggleStarRow(state, m));
      case 'togglePin':
        unawaited(_togglePinRow(state, m));
      case 'snooze':
        unawaited(_showSnoozePicker(state, m, wide: wide));
      case 'archive':
        _advanceAfterRemoval(state, m, _filteredMessages(state), wide);
        _scheduleSwipeArchive(state, m);
      case 'move':
        unawaited(_moveRowToFolder(state, m, wide: wide));
      case 'labels':
        unawaited(_manageRowLabels(state, m));
      case 'spam':
        unawaited(_spamRow(state, m, wide: wide));
      case 'trash':
        unawaited(_trashRow(state, m, wide: wide));
    }
  }

  MailSummary? _activeMessage(AppState state, List<MailSummary> visible) {
    final id = state.selectedMessageId;
    if (id == null) return null;
    for (final item in visible) {
      if (item.id == id) return item;
    }
    return null;
  }

  void _recordPrimaryPointerDown(PointerDownEvent event) {
    final isPrimary =
        event.buttons == 0 || (event.buttons & kPrimaryButton) != 0;
    if (!isPrimary) return;
    final now = DateTime.now();
    final prevAt = _lastPrimaryPointerDownAt;
    final prevPos = _lastPrimaryPointerDownPos;
    if (prevAt != null &&
        prevPos != null &&
        now.difference(prevAt) <= const Duration(milliseconds: 500) &&
        (event.position - prevPos).distance <= 24.0) {
      // Third-party Windows text-capture / dictionary tools commonly inject a
      // synthetic Ctrl+C right after a double-click; briefly suppress bare
      // single-key shortcuts so a missed Ctrl modifier can never open Compose.
      _suppressSingleKeyUntil = now.add(const Duration(milliseconds: 750));
      _lastPrimaryPointerDownAt = null;
      _lastPrimaryPointerDownPos = null;
      return;
    }
    _lastPrimaryPointerDownAt = now;
    _lastPrimaryPointerDownPos = event.position;
  }

  Future<void> _openDraftsPicker() async {
    final draft = await showDraftList(context);
    if (!mounted || draft == null) return;
    await showCompose(context, draft: draft);
  }

  void _openUnifiedStarred(AppState state, {bool drawer = false}) {
    _resetSearch();
    state.selectMailbox(null);
    setState(() {
      _starredOnly = true;
      _unreadOnly = false;
      _snoozedOnly = false;
      _triageFilter = null;
    });
    if (drawer) Navigator.pop(context);
  }

  void _openUnifiedSent(AppState state, {bool drawer = false}) {
    _openSmartView(state, 'in:sent', drawer: drawer);
  }

  void _openSmartView(AppState state, String query, {bool drawer = false}) {
    _resetSearch();
    state.selectMailbox(null);
    setState(() {
      _starredOnly = false;
      _unreadOnly = false;
      _snoozedOnly = false;
      _triageFilter = null;
      _search.text = query;
    });
    state.setFilter(query);
    unawaited(_runFullTextSearch(state, refresh: true));
    if (drawer) Navigator.pop(context);
  }

  Future<void> _promptSaveSmartView(AppState state) async {
    final query = _search.text.trim();
    if (query.isEmpty) return;
    final lc = state.localeCode;
    final ctrl = TextEditingController(
      text: query.length > 28 ? query.substring(0, 28) : query,
    );
    final name = await showDialog<String>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: Text(trCode(lc, '保存为智能视图', 'Save as Smart View')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              query,
              style: TextStyle(
                fontSize: 12,
                fontFamily: 'monospace',
                color: mutedColor(dialogCtx),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              autofocus: true,
              maxLength: 80,
              decoration: InputDecoration(
                labelText: trCode(lc, '视图名称', 'View name'),
                counterText: '',
              ),
              onSubmitted: (v) => Navigator.pop(dialogCtx, v.trim()),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: Text(trCode(lc, '取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogCtx, ctrl.text.trim()),
            child: Text(trCode(lc, '保存', 'Save')),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (name == null || name.isEmpty || !mounted) return;
    try {
      await state.createSavedSearch(name: name, query: query);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(
            trCode(lc, '已保存智能视图「$name」', 'Saved smart view "$name"'),
          ),
        ),
      );
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _deleteSmartView(AppState state, SavedSearchView sv) async {
    final lc = state.localeCode;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: Text(trCode(lc, '删除智能视图？', 'Delete Smart View?')),
        content: Text(
          trCode(
            lc,
            '确认删除智能视图「${sv.name}」？不会影响任何邮件。',
            'Delete "${sv.name}"? Your emails will not be affected.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, false),
            child: Text(trCode(lc, '取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogCtx, true),
            child: Text(trCode(lc, '删除', 'Delete')),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await state.deleteSavedSearch(sv.id);
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  void _openCommandPalette(AppState state) {
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final entries = <CommandPaletteEntry>[
      if (state.accounts.isNotEmpty)
        CommandPaletteEntry(
          id: 'compose',
          groupLabel: t('操作', 'Action'),
          title: t('写新邮件', 'Compose new email'),
          subtitle: t('打开写信窗口', 'Open email composer'),
          shortcut: '⌘N',
          keywords: 'compose new write send 写信 新邮件',
          icon: Icons.edit_outlined,
          onRun: () => unawaited(showCompose(context)),
        ),
      CommandPaletteEntry(
        id: 'sync',
        groupLabel: t('操作', 'Action'),
        title: t('同步全部邮箱', 'Sync all mailboxes'),
        shortcut: 'Shift+R',
        keywords: 'sync refresh reload 同步 刷新',
        icon: Icons.refresh_rounded,
        onRun: () => unawaited(state.loadInbox().catchError((_) {})),
      ),
      CommandPaletteEntry(
        id: 'unified-inbox',
        groupLabel: t('视图', 'View'),
        title: t('统一收件箱', 'Unified Inbox'),
        keywords: 'inbox unified all 收件箱 全部',
        icon: Icons.all_inbox_outlined,
        onRun: () {
          _clearFilters(state);
          state.selectMailbox(null);
        },
      ),
      CommandPaletteEntry(
        id: 'starred',
        groupLabel: t('视图', 'View'),
        title: t('星标邮件', 'Starred Mail'),
        keywords: 'star starred favorite 星标 收藏',
        icon: Icons.star_outline_rounded,
        onRun: () => _openUnifiedStarred(state),
      ),
      CommandPaletteEntry(
        id: 'sent',
        groupLabel: t('视图', 'View'),
        title: t('已发送', 'Sent Mail'),
        keywords: 'sent outgoing 已发送 发件箱',
        icon: Icons.send_outlined,
        onRun: () => _openUnifiedSent(state),
      ),
      CommandPaletteEntry(
        id: 'drafts',
        groupLabel: t('视图', 'View'),
        title: t('草稿箱', 'Drafts'),
        keywords: 'draft drafts 草稿',
        icon: Icons.drafts_outlined,
        onRun: () => unawaited(_openDraftsPicker()),
      ),
      CommandPaletteEntry(
        id: 'attachments-hub',
        groupLabel: t('工具', 'Tool'),
        title: t('附件中心', 'Attachments Hub'),
        keywords: 'attachments files pdf docx xlsx 附件',
        icon: Icons.attach_file_rounded,
        onRun: () => unawaited(
          showAttachmentsHubDialog(
            context,
            onOpenMessage: (id) => _openById(state, id),
          ),
        ),
      ),
      CommandPaletteEntry(
        id: 'subscriptions-hub',
        groupLabel: t('工具', 'Tool'),
        title: t('订阅与一键退订', 'Subscriptions & Unsubscribe'),
        keywords: 'subscriptions newsletter unsubscribe 订阅 退订',
        icon: Icons.unsubscribe_outlined,
        onRun: () => unawaited(
          showSubscriptionsHubDialog(
            context,
            onOpenMessage: (id) => _openById(state, id),
          ),
        ),
      ),
      CommandPaletteEntry(
        id: 'productivity',
        groupLabel: t('工具', 'Tool'),
        title: t('标签 / 规则 / 模板', 'Labels, Rules & Templates'),
        keywords: 'labels rules templates filters 标签 规则 模板',
        icon: Icons.auto_fix_high_outlined,
        onRun: () => unawaited(showProductivityTools(context)),
      ),
      CommandPaletteEntry(
        id: 'mcp-tokens',
        groupLabel: t('工具', 'Tool'),
        title: t('AI / MCP 接入与权限', 'AI / MCP Access & Permissions'),
        keywords: 'mcp ai claude token oauth 令牌 权限 审计',
        icon: Icons.smart_toy_outlined,
        onRun: () => unawaited(showMcpTokensDialog(context)),
      ),
      CommandPaletteEntry(
        id: 'toggle-density',
        groupLabel: t('操作', 'Action'),
        title: state.compactList
            ? t('切换为舒适视图', 'Switch to comfortable list')
            : t('切换为紧凑视图', 'Switch to compact list'),
        keywords: 'density compact comfortable 紧凑 舒适',
        icon: Icons.view_headline_rounded,
        onRun: () => unawaited(state.setCompactList(!state.compactList)),
      ),
      CommandPaletteEntry(
        id: 'shortcuts',
        groupLabel: t('操作', 'Action'),
        title: t('键盘快捷键', 'Keyboard Shortcuts'),
        shortcut: '⌘/',
        keywords: 'shortcuts keyboard keys 快捷键',
        icon: Icons.keyboard_alt_outlined,
        onRun: () => _openShortcutsDialog(state),
      ),
      CommandPaletteEntry(
        id: 'settings',
        groupLabel: t('操作', 'Action'),
        title: t('应用设置', 'Settings'),
        keywords: 'settings preferences theme language 设置 主题 语言',
        icon: Icons.tune_rounded,
        onRun: () => unawaited(showSettings(context)),
      ),
      for (final sv in state.savedSearches)
        CommandPaletteEntry(
          id: 'sv-${sv.id}',
          groupLabel: t('智能视图', 'Smart View'),
          title: sv.name,
          subtitle: sv.query,
          keywords: 'smart view saved search ${sv.name} ${sv.query} 智能视图',
          icon: Icons.bookmark_outline_rounded,
          onRun: () => _openSmartView(state, sv.query),
        ),
      for (final acc in state.accounts)
        CommandPaletteEntry(
          id: 'acc-${acc.id}',
          groupLabel: t('邮箱', 'Mailbox'),
          title: acc.name,
          subtitle: acc.email,
          keywords: 'mailbox account ${acc.name} ${acc.email} 切换邮箱',
          icon: Icons.mail_outline_rounded,
          onRun: () {
            _resetSearch();
            state.selectMailbox(acc.id);
          },
        ),
    ];
    unawaited(
      showCommandPalette(
        context,
        state: state,
        entries: entries,
        onRunSearch: (q) => _openSmartView(state, q),
      ),
    );
  }

  void _openShortcutsDialog(AppState state) {
    unawaited(
      showKeyboardShortcutsDialog(
        context,
        localeCode: state.localeCode,
        singleKeyEnabled: state.singleKeyShortcuts,
        onToggleSingleKey: (enabled) =>
            unawaited(state.setSingleKeyShortcuts(enabled)),
      ),
    );
  }

  void _scrollListToIndex(int index, bool compact) {
    if (!_listScroll.hasClients || index < 0) return;
    final rowExtent = compact ? 64.0 : 94.0;
    final itemTop = index * rowExtent;
    final itemBottom = itemTop + rowExtent;
    final pos = _listScroll.position;
    if (itemTop < pos.pixels) {
      unawaited(
        _listScroll.animateTo(
          itemTop.clamp(0.0, pos.maxScrollExtent),
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOut,
        ),
      );
    } else if (itemBottom > pos.pixels + pos.viewportDimension) {
      final target = (itemBottom - pos.viewportDimension).clamp(
        0.0,
        pos.maxScrollExtent,
      );
      unawaited(
        _listScroll.animateTo(
          target,
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOut,
        ),
      );
    }
  }

  KeyEventResult _handleShellKeyEvent(
    KeyEvent event,
    AppState state,
    bool wide,
  ) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (ModalRoute.of(context)?.isCurrent != true) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final hw = HardwareKeyboard.instance;
    final hasMetaOrCtrl =
        hw.isMetaPressed ||
        hw.isControlPressed ||
        isNativeControlOrMetaPressed();
    final hasShift = hw.isShiftPressed;
    final hasAlt = hw.isAltPressed || isNativeAltPressed();

    // Modifier shortcuts work even when search is focused or single-key mode is off.
    if (hasMetaOrCtrl && !hasAlt) {
      if (key == LogicalKeyboardKey.keyN) {
        if (state.accounts.isNotEmpty) unawaited(showCompose(context));
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.keyK) {
        _openCommandPalette(state);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.slash) {
        _openShortcutsDialog(state);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (key == LogicalKeyboardKey.escape) {
      if (_searchFocus.hasFocus) {
        _searchFocus.unfocus();
        _shellFocus.requestFocus();
        return KeyEventResult.handled;
      }
      if (_selecting) {
        setState(() {
          _selecting = false;
          _selectedIds.clear();
        });
        return KeyEventResult.handled;
      }
      if (_unreadOnly ||
          _starredOnly ||
          _attachmentsOnly ||
          _triageFilter != null ||
          _filterLabelId != null ||
          _fullTextResults != null ||
          _search.text.isNotEmpty) {
        _clearFilters(state);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    // Never hijack shortcuts when typing inside any text field or holding Alt.
    if (isTextInputFocused() || hasAlt) return KeyEventResult.ignored;

    final visible = _filteredMessages(state);

    // Arrow navigation and Delete/Backspace always work even when single-key
    // letter shortcuts are disabled.
    if (!hasShift && visible.isNotEmpty) {
      if (key == LogicalKeyboardKey.arrowDown) {
        final currentIdx = visible.indexWhere(
          (m) => m.id == state.selectedMessageId,
        );
        final nextIdx = currentIdx < 0
            ? 0
            : (currentIdx + 1).clamp(0, visible.length - 1);
        _open(visible[nextIdx], wide);
        _scrollListToIndex(nextIdx, state.compactList);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowUp) {
        final currentIdx = visible.indexWhere(
          (m) => m.id == state.selectedMessageId,
        );
        final prevIdx = currentIdx <= 0 ? 0 : currentIdx - 1;
        _open(visible[prevIdx], wide);
        _scrollListToIndex(prevIdx, state.compactList);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.backspace ||
          key == LogicalKeyboardKey.delete) {
        final active = _activeMessage(state, visible);
        if (active != null) {
          unawaited(_trashRow(state, active, wide: wide, visible: visible));
          return KeyEventResult.handled;
        }
      }
    }

    // Single-key shortcuts are opt-in and guarded against synthetic Ctrl+C /
    // control chars / post-double-click bursts from Windows text-capture tools.
    if (!state.singleKeyShortcuts) return KeyEventResult.ignored;
    if (isDisallowedSingleKeyCharacter(event.character)) {
      return KeyEventResult.ignored;
    }
    final suppressUntil = _suppressSingleKeyUntil;
    if (suppressUntil != null && DateTime.now().isBefore(suppressUntil)) {
      return KeyEventResult.ignored;
    }

    if (event.character == '?' ||
        (hasShift && key == LogicalKeyboardKey.slash)) {
      _openShortcutsDialog(state);
      return KeyEventResult.handled;
    }
    if (hasShift && key == LogicalKeyboardKey.keyR) {
      if (!state.refreshing) {
        unawaited(state.accounts.isEmpty ? state.refresh() : state.loadInbox());
      }
      return KeyEventResult.handled;
    }
    if (hasShift) return KeyEventResult.ignored;

    if (key == LogicalKeyboardKey.slash) {
      _searchFocus.requestFocus();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyC) {
      if (state.accounts.isNotEmpty) unawaited(showCompose(context));
      return KeyEventResult.handled;
    }

    if (visible.isEmpty) return KeyEventResult.ignored;

    if (key == LogicalKeyboardKey.keyJ) {
      final currentIdx = visible.indexWhere(
        (m) => m.id == state.selectedMessageId,
      );
      final nextIdx = currentIdx < 0
          ? 0
          : (currentIdx + 1).clamp(0, visible.length - 1);
      _open(visible[nextIdx], wide);
      _scrollListToIndex(nextIdx, state.compactList);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyK) {
      final currentIdx = visible.indexWhere(
        (m) => m.id == state.selectedMessageId,
      );
      final prevIdx = currentIdx <= 0 ? 0 : currentIdx - 1;
      _open(visible[prevIdx], wide);
      _scrollListToIndex(prevIdx, state.compactList);
      return KeyEventResult.handled;
    }

    final active = _activeMessage(state, visible);
    if (active == null) return KeyEventResult.ignored;

    if (key == LogicalKeyboardKey.keyE) {
      if (_canArchive(state, active)) {
        _advanceAfterRemoval(state, active, visible, wide);
        _scheduleSwipeArchive(state, active);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyS) {
      unawaited(_toggleStarRow(state, active));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyP) {
      unawaited(_togglePinRow(state, active));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyB) {
      unawaited(_showSnoozePicker(state, active, wide: wide));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyU) {
      unawaited(_toggleReadRow(state, active));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyR) {
      unawaited(_composeForSummary(state, active, reply: true));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyA) {
      unawaited(_composeForSummary(state, active, reply: true, replyAll: true));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyF) {
      unawaited(_composeForSummary(state, active, forward: true));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.keyT) {
      if (_detail != null) {
        _translateSignal.value++;
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final view = context.select(
      (AppState state) => (
        accounts: state.accounts,
        accountId: state.selectedAccountId,
        folder: state.folder,
        folders: state.folders,
        messages: state.messages,
        messageId: state.selectedMessageId,
        filter: state.filter,
        username: state.username,
        offline: state.offline,
        labels: state.labels,
        labelAssignments: state.labelAssignments,
        localeCode: state.localeCode,
        compactList: state.compactList,
        pinnedMessageIds: state.pinnedMessageIds,
        snoozedMessages: state.snoozedMessages,
      ),
    );
    final lc = view.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final state = context.read<AppState>();
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 1080,
            sidebar = constraints.maxWidth >= 820;
        final content = Column(
          children: [
            if (_availableUpdate != null)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 7,
                ),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.primaryContainer
                      .withValues(alpha: 0.45),
                  border: Border(
                    bottom: BorderSide(
                      color: Theme.of(context).colorScheme.outlineVariant,
                    ),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.system_update_alt_rounded,
                      size: 16,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        t(
                          '发现信屿新版本 ${_availableUpdate!.version}（当前 v${DesktopUpdateChecker.currentAppVersion}）',
                          'MailIsle ${_availableUpdate!.version} is available (current v${DesktopUpdateChecker.currentAppVersion})',
                        ),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: () {
                        final uri = Uri.tryParse(_availableUpdate!.downloadUrl);
                        if (uri != null) {
                          unawaited(
                            launchUrl(
                              uri,
                              mode: LaunchMode.externalApplication,
                            ),
                          );
                        }
                      },
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      child: Text(t('前往下载', 'Download')),
                    ),
                    IconButton(
                      onPressed: () {
                        final ver = _availableUpdate!.version;
                        setState(() => _availableUpdate = null);
                        unawaited(DesktopUpdateChecker.dismissVersion(ver));
                      },
                      icon: const Icon(Icons.close, size: 16),
                      tooltip: t('忽略此版本', 'Dismiss this version'),
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                ),
              ),
            Container(
              padding: EdgeInsets.fromLTRB(
                sidebar ? 28 : 8,
                sidebar ? 18 : 6,
                sidebar ? 18 : 8,
                sidebar ? 18 : 6,
              ),
              child: Row(
                children: [
                  if (!sidebar)
                    Builder(
                      builder: (context) => IconButton(
                        onPressed: () => Scaffold.of(context).openDrawer(),
                        icon: const Icon(Icons.menu),
                        tooltip: t('打开邮箱导航', 'Open mailboxes'),
                      ),
                    ),
                  if (sidebar)
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            state.title,
                            style: Theme.of(context).textTheme.titleLarge,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            view.accountId == null
                                ? t('所有来信，在一处相遇。', 'All your mail, in one calm place.')
                                : state.account(view.accountId!)?.email ?? '',
                            style: const TextStyle(fontSize: 12, color: muted),
                          ),
                        ],
                      ),
                    )
                  else
                    const Spacer(),
                  if (view.accounts.isNotEmpty)
                    IconButton(
                      onPressed: () =>
                          unawaited(state.setCompactList(!view.compactList)),
                      icon: Icon(
                        view.compactList
                            ? Icons.view_agenda_outlined
                            : Icons.view_headline_rounded,
                      ),
                      tooltip: view.compactList
                          ? t('切换为舒适视图', 'Comfortable density')
                          : t('切换为紧凑视图', 'Compact density'),
                    ),
                  if (sidebar)
                    IconButton(
                      onPressed: () => _openShortcutsDialog(state),
                      icon: const Icon(Icons.keyboard_alt_outlined),
                      tooltip: t('键盘快捷键', 'Keyboard shortcuts'),
                    ),
                  if (view.accounts.isNotEmpty)
                    IconButton(
                      onPressed: _markingAllRead
                          ? null
                          : () => _markAllInboxRead(state),
                      icon: _markingAllRead
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.done_all_rounded),
                      tooltip: () {
                        final unreadCount = view.messages
                            .where((m) => m.unread)
                            .length;
                        return unreadCount > 0
                            ? t(
                                '一键全部已读（$unreadCount 封未读）',
                                'Mark all as read ($unreadCount unread)',
                              )
                            : t('一键全部已读', 'Mark all as read');
                      }(),
                    ),
                  Selector<AppState, bool>(
                    selector: (_, state) => state.refreshing,
                    builder: (_, refreshing, _) => IconButton(
                      onPressed: refreshing
                          ? null
                          : view.accounts.isEmpty
                          ? state.refresh
                          : state.loadInbox,
                      icon: const Icon(Icons.refresh_rounded),
                      tooltip: t('刷新邮箱', 'Refresh'),
                    ),
                  ),
                  if (!sidebar)
                    IconButton(
                      onPressed: () => showSettings(context),
                      icon: const Icon(Icons.tune_rounded),
                      tooltip: t('设置', 'Settings'),
                    ),
                  if (sidebar)
                    Padding(
                      padding: const EdgeInsets.only(left: 10),
                      child: Tooltip(
                        message:
                            '${view.username} · ${t('账户与设置', 'Account & settings')}',
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: () => showSettings(context),
                          child: CircleAvatar(
                            radius: 17,
                            backgroundColor: chipBg(context),
                            child: Text(
                              view.username.characters.firstOrNull
                                      ?.toUpperCase() ??
                                  'M',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: accentColor(context),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (view.accounts.isEmpty)
              Expanded(
                child: _empty(
                  title: t('欢迎来到你的信屿', 'Welcome to MailIsle'),
                  detail: t(
                    '连接第一个邮箱，开始集中管理来信。现有邮箱地址和邮件会继续保留。',
                    'Connect your first mailbox to start reading and replying. Your existing emails stay safe on your provider.',
                  ),
                  action: () => showAccountDialog(context),
                  actionText: t('连接邮箱', 'Add Mailbox'),
                ),
              )
            else
              Expanded(
                child: Container(
                  margin: EdgeInsets.fromLTRB(
                    sidebar ? 24 : 12,
                    0,
                    sidebar ? 24 : 12,
                    18,
                  ),
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    color: surfaceBg(context),
                    border: Border.all(color: borderLine(context)),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: LayoutBuilder(
                    builder: (context, paneConstraints) {
                      final maxListWidth = (paneConstraints.maxWidth - 360)
                          .clamp(300.0, 560.0);
                      final effectiveListWidth = _listPaneWidth.clamp(
                        300.0,
                        maxListWidth,
                      );
                      return Row(
                        children: [
                          SizedBox(
                            width: wide ? effectiveListWidth : null,
                            child: wide
                                ? Column(
                                    children: [
                                      _searchBar(state, wrapFilters: true),
                                      const Divider(),
                                      Expanded(child: _list(state, true)),
                                    ],
                                  )
                                : null,
                          ),
                          if (!wide)
                            Expanded(
                              child: Column(
                                children: [
                                  _searchBar(state, wrapFilters: sidebar),
                                  const Divider(),
                                  Expanded(child: _list(state, false)),
                                ],
                              ),
                            ),
                          if (wide) ...[
                            SplitPaneHandle(
                              tooltip: t(
                                '拖动调整列表宽度（双击恢复默认）',
                                'Drag to resize list (double-click to reset)',
                              ),
                              onDelta: (dx) => setState(() {
                                _listPaneWidth = (effectiveListWidth + dx)
                                    .clamp(300.0, maxListWidth);
                              }),
                              onDragEnd: () => unawaited(
                                state.saveDesktopPaneWidths(
                                  list: _listPaneWidth,
                                ),
                              ),
                              onReset: () {
                                setState(() => _listPaneWidth = 396);
                                unawaited(
                                  state.saveDesktopPaneWidths(list: 396),
                                );
                              },
                            ),
                            Expanded(
                              child:
                                  view.messageId == null || _detail == null
                                  ? _empty(
                                      title: t(
                                        '留一点空间，读一封信',
                                        'Select a message to read',
                                      ),
                                      detail: t(
                                        '从左侧选择邮件，或按 ↑ / ↓ 键盘切换，点顶部键盘图标查看快捷键。',
                                        'Pick an email, press ↑ / ↓ to navigate, or open keyboard shortcuts.',
                                      ),
                                    )
                                  : _detail!,
                            ),
                          ],
                        ],
                      );
                    },
                  ),
                ),
              ),
          ],
        );
        final effectiveSidebarWidth = _sidebarWidth.clamp(180.0, 340.0);
        return Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _recordPrimaryPointerDown,
          child: Focus(
            focusNode: _shellFocus,
            autofocus: true,
            onKeyEvent: (_, event) => _handleShellKeyEvent(event, state, wide),
            child: Scaffold(
            drawer: sidebar
                ? null
                : Drawer(
                    backgroundColor: Theme.of(context).scaffoldBackgroundColor,
                    child: _navigation(state, drawer: true),
                  ),
            body: SafeArea(
              child: Row(
                children: [
                  if (sidebar) ...[
                    SizedBox(
                      width: effectiveSidebarWidth,
                      child: _navigation(state),
                    ),
                    SplitPaneHandle(
                      tooltip: t(
                        '拖动调整侧栏宽度（双击恢复默认）',
                        'Drag to resize sidebar (double-click to reset)',
                      ),
                      onDelta: (dx) => setState(() {
                        _sidebarWidth = (effectiveSidebarWidth + dx).clamp(
                          180.0,
                          340.0,
                        );
                      }),
                      onDragEnd: () => unawaited(
                        state.saveDesktopPaneWidths(sidebar: _sidebarWidth),
                      ),
                      onReset: () {
                        setState(() => _sidebarWidth = 232);
                        unawaited(state.saveDesktopPaneWidths(sidebar: 232));
                      },
                    ),
                  ],
                  Expanded(child: content),
                ],
              ),
            ),
            floatingActionButton: !sidebar && view.accounts.isNotEmpty
                ? FloatingActionButton(
                    onPressed: () => showCompose(context),
                    tooltip: t('写邮件', 'Compose'),
                    child: const Icon(Icons.edit_outlined),
                  )
                : null,
          ),
        ),
        );
      },
    );
  }
}
