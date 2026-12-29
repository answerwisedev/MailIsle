import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../models.dart';
import '../offline_outbox.dart';
import '../platform/desktop_notifications.dart';
import '../platform/desktop_update_checker.dart';
import 'account_dialog.dart';
import 'compose_dialog.dart';
import 'desktop_efficiency.dart';
import 'hub_dialogs.dart';
import 'message_reader.dart';
import 'settings_dialog.dart';
import 'theme.dart';

class MailShell extends StatefulWidget {
  const MailShell({super.key, this.autoSync = false});
  final bool autoSync;
  @override
  State<MailShell> createState() => _MailShellState();
}

class _MailShellState extends State<MailShell> with WidgetsBindingObserver {
  MessageReader? _detail;
  VoidCallback? _cancelDetail;
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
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

  Widget _unreadBadge(BuildContext context, String? accountId, {bool selected = false}) =>
      Selector<AppState, int>(
        selector: (_, s) => s.unreadCountForAccount(accountId),
        builder: (ctx, count, _) {
          if (count <= 0) return const SizedBox.shrink();
          final label = count > 99 ? '99+' : '$count';
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: selected ? accentColor(ctx) : chipBg(ctx),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: selected ? Colors.white : accentColor(ctx),
              ),
            ),
          );
        },
      );

  Widget _navigation(AppState state, {bool drawer = false}) => SafeArea(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(22, 28, 18, 32),
          child: Row(
            children: [
              const BrandMark(size: 36),
              const SizedBox(width: 12),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    trCode(state.localeCode, '信屿', 'MailIsle'),
                    style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
                  ),
                  const Text(
                    'MAILISLE',
                    style: TextStyle(
                      fontSize: 9,
                      letterSpacing: 2,
                      color: muted,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18),
          child: FilledButton.icon(
            onPressed: state.accounts.isEmpty
                ? null
                : () => showCompose(context),
            icon: const Icon(Icons.edit_outlined, size: 19),
            label: Text(trCode(state.localeCode, '写邮件', 'Compose')),
          ),
        ),
        const SizedBox(height: 26),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: ListTile(
            selected: state.selectedAccountId == null,
            selectedTileColor: selectedTileBg(context),
            selectedColor: accentColor(context),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            leading: const Icon(Icons.all_inbox_outlined, size: 21),
            title: Text(
              trCode(state.localeCode, '统一收件箱', 'Unified Inbox'),
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            trailing: _unreadBadge(
              context,
              null,
              selected: state.selectedAccountId == null,
            ),
            onTap: () {
              _resetSearch();
              state.selectMailbox(null);
              if (_shouldQueryUnread(state)) {
                unawaited(_loadUnreadInbox(state));
              }
              if (drawer) Navigator.pop(context);
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(26, 28, 18, 10),
          child: Text(
            trCode(state.localeCode, '我的邮箱', 'MAILBOXES'),
            style: const TextStyle(
              fontSize: 11,
              color: muted,
              letterSpacing: 1,
            ),
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            children: [
              ...state.accounts.map(
                (a) => ListTile(
                  selected: state.selectedAccountId == a.id,
                  selectedColor: accentColor(context),
                  selectedTileColor: selectedTileBg(context),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  leading: CircleAvatar(
                    radius: 13,
                    backgroundColor: chipBg(context),
                    child: Text(
                      a.name.characters.first,
                      style: TextStyle(
                        fontSize: 11,
                        color: accentColor(context),
                      ),
                    ),
                  ),
                  title: Text(a.name, style: const TextStyle(fontSize: 13)),
                  subtitle: Text(
                    a.email,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 10, color: muted),
                  ),
                  trailing: _unreadBadge(
                    context,
                    a.id,
                    selected: state.selectedAccountId == a.id,
                  ),
                  onTap: () {
                    _resetSearch();
                    state.selectMailbox(a.id);
                    if (_shouldQueryUnread(state)) {
                      unawaited(_loadUnreadInbox(state));
                    }
                    if (drawer) Navigator.pop(context);
                  },
                ),
              ),
              if (state.selectedAccountId != null)
                ...state.folders
                    .where((f) => f['path'] != 'INBOX')
                    .map(
                      (f) => ListTile(
                        dense: true,
                        contentPadding: const EdgeInsets.only(
                          left: 32,
                          right: 8,
                        ),
                        leading: Icon(
                          f['inTrash'] == true
                              ? Icons.delete_outline
                              : Icons.folder_outlined,
                          size: 17,
                        ),
                        title: Text(
                          f['name'],
                          style: const TextStyle(fontSize: 12),
                          overflow: TextOverflow.ellipsis,
                        ),
                        selected: state.folder == f['path'],
                        onTap: () {
                          _resetSearch();
                          state.selectMailbox(
                            state.selectedAccountId,
                            f['path'],
                          );
                          if (_shouldQueryUnread(state)) {
                            unawaited(_loadUnreadInbox(state));
                          }
                          if (drawer) Navigator.pop(context);
                        },
                      ),
                    ),
              if (state.selectedAccountId != null)
                ListTile(
                  dense: true,
                  contentPadding: const EdgeInsets.only(left: 32, right: 8),
                  leading: const Icon(
                    Icons.create_new_folder_outlined,
                    size: 17,
                    color: accent,
                  ),
                  title: Text(
                    trCode(state.localeCode, '新建文件夹', 'New Folder'),
                    style: const TextStyle(fontSize: 12, color: accent),
                  ),
                  onTap: () => _createFolder(state, state.selectedAccountId!),
                ),
              ListTile(
                leading: const Icon(
                  Icons.add_circle_outline,
                  size: 19,
                  color: muted,
                ),
                title: Text(
                  trCode(state.localeCode, '连接邮箱', 'Add Mailbox'),
                  style: const TextStyle(fontSize: 13, color: muted),
                ),
                onTap: () => showAccountDialog(context),
              ),
              ListTile(
                leading: const Icon(
                  Icons.drafts_outlined,
                  size: 19,
                  color: muted,
                ),
                title: Text(
                  trCode(state.localeCode, '继续写邮件', 'Drafts & Compose'),
                  style: const TextStyle(fontSize: 13, color: muted),
                ),
                onTap: () => showCompose(context),
              ),
              ListTile(
                leading: const Icon(
                  Icons.attach_file_rounded,
                  size: 19,
                  color: muted,
                ),
                title: Text(
                  trCode(state.localeCode, '附件中心', 'Attachments'),
                  style: const TextStyle(fontSize: 13, color: muted),
                ),
                onTap: () => showAttachmentsHubDialog(
                  context,
                  onOpenMessage: (id) => _openById(state, id),
                ),
              ),
              ListTile(
                leading: const Icon(
                  Icons.unsubscribe_outlined,
                  size: 19,
                  color: muted,
                ),
                title: Text(
                  trCode(state.localeCode, '订阅管理', 'Subscriptions'),
                  style: const TextStyle(fontSize: 13, color: muted),
                ),
                onTap: () => showSubscriptionsHubDialog(
                  context,
                  onOpenMessage: (id) => _openById(state, id),
                ),
              ),
              if (state.offlineOutbox.isNotEmpty)
                ListTile(
                  leading: Icon(
                    Icons.outbox_rounded,
                    size: 19,
                    color: state.offlineOutbox.any(
                          (e) =>
                              e.status == OfflineOutboxStatus.needsConfirmation,
                        )
                        ? Colors.orange
                        : accent,
                  ),
                  title: Text(
                    '${trCode(state.localeCode, '离线发件箱', 'Offline Outbox')} (${state.offlineOutbox.length})',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  onTap: () => showOfflineOutboxDialog(context),
                ),
            ],
          ),
        ),
        const Divider(indent: 22, endIndent: 22),
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 24),
          leading: const Icon(Icons.tune_rounded, size: 20),
          title: Text(
            trCode(state.localeCode, '设置', 'Settings'),
            style: const TextStyle(fontSize: 13),
          ),
          onTap: () => showSettings(context),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(26, 0, 20, 24),
          child: Row(
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: state.offline ? Colors.orange : accent,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                state.offline
                    ? trCode(state.localeCode, '正在使用本机缓存', 'Offline cache')
                    : trCode(state.localeCode, '服务已连接', 'Connected'),
                style: const TextStyle(color: muted, fontSize: 10),
              ),
            ],
          ),
        ),
      ],
    ),
  );
  Widget _empty({
    required String title,
    required String detail,
    VoidCallback? action,
    String? actionText,
    IconData actionIcon = Icons.add,
  }) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: chipBg(context),
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.mark_email_read_outlined,
              size: 44,
              color: accentColor(context),
            ),
          ),
          const SizedBox(height: 26),
          Text(
            title,
            style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 12),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Text(
              detail,
              textAlign: TextAlign.center,
              style: const TextStyle(color: muted, height: 1.7),
            ),
          ),
          if (action != null) ...[
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: action,
              icon: Icon(actionIcon),
              label: Text(
                actionText ??
                    trCode(
                      context.read<AppState>().localeCode,
                      '连接邮箱',
                      'Add Mailbox',
                    ),
              ),
            ),
          ],
        ],
      ),
    ),
  );
  Future<void> _markAllInboxRead(AppState state) async {
    if (_markingAllRead) return;
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final unread = state.messages.where((m) => m.unread).toList();
    if (unread.isEmpty && state.folder != 'INBOX') {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(t('当前列表没有未读邮件', 'No unread messages here'))),
      );
      return;
    }
    final scopeName = state.selectedAccountId == null
        ? t('统一收件箱', 'Unified Inbox')
        : (state.account(state.selectedAccountId!)?.name ?? state.title);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(t('全部标为已读？', 'Mark all as read?')),
        content: Text(
          unread.isNotEmpty
              ? t(
                  '将「$scopeName」中当前 ${unread.length} 封未读邮件（及收件箱未读会话）一键标为已读。',
                  'Mark ${unread.length} unread message(s) in "$scopeName" as read.',
                )
              : t(
                  '同步将「$scopeName」中尚未加载的旧未读邮件全部标为已读。',
                  'Mark any remaining older unread messages in "$scopeName" as read.',
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(t('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(t('全部已读', 'Mark All Read')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _markingAllRead = true);
    try {
      final res = await state.markInboxAllRead(unread);
      if (!mounted) return;
      _handleDesktopNotifications(state);
      final count = res.marked > 0 ? res.marked : unread.length;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            res.hasFailures
                ? t(
                    '已将 $count 封邮件标为已读（部分邮箱同步有警告）',
                    'Marked $count message(s) as read (some mailboxes reported warnings)',
                  )
                : count > 0
                ? t('已将 $count 封邮件标为已读', 'Marked $count message(s) as read')
                : t('所有邮件均已为已读状态', 'All messages are already read'),
          ),
        ),
      );
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _markingAllRead = false);
    }
  }

  Future<void> _createFolder(AppState state, String accountId) async {
    final lc = state.localeCode;
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(trCode(lc, '新建文件夹', 'New Folder')),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(
            hintText: trCode(lc, '输入文件夹名称', 'Enter folder name'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(trCode(lc, '取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text.trim()),
            child: Text(trCode(lc, '创建', 'Create')),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name == null || name.isEmpty || !mounted) return;
    try {
      await state.createFolder(accountId, name);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(trCode(lc, '已新建文件夹「$name」', 'Created folder "$name"')),
          ),
        );
      }
    } catch (e) {
      if (mounted) showError(context, e);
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

  Future<void> _showSnoozePicker(
    AppState state,
    MailSummary m, {
    required bool wide,
  }) async {
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final now = DateTime.now();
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
        title: Text(t('稍后提醒 (Snooze)', 'Snooze until…')),
        children: [
          SimpleDialogOption(
            onPressed: () =>
                Navigator.pop(dialogContext, in3Hours.millisecondsSinceEpoch),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.schedule_rounded),
              title: Text(t('3 小时后', 'In 3 hours')),
              subtitle: Text(in3Hours.toString().substring(5, 16)),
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
              subtitle: Text(tonightTarget.toString().substring(5, 16)),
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
              subtitle: Text(tomorrowMorning.toString().substring(5, 16)),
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
              subtitle: Text(nextMonday.toString().substring(5, 16)),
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
    final until = picked <= 0 ? null : picked;
    if (until != null) {
      _advanceAfterRemoval(state, m, _filteredMessages(state), wide);
    }
    try {
      await state.setMessageSnoozed(m, until);
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(
            until == null
                ? t('已恢复至收件箱', 'Moved back to Inbox')
                : t(
                    '已设置稍后提醒，到期自动回到收件箱',
                    'Snoozed — will return to Inbox on schedule',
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
    final hasMetaOrCtrl = hw.isMetaPressed || hw.isControlPressed;
    final hasShift = hw.isShiftPressed;
    final hasAlt = hw.isAltPressed;

    // Modifier shortcuts work even when search is focused.
    if (hasMetaOrCtrl && !hasAlt) {
      if (key == LogicalKeyboardKey.keyN) {
        if (state.accounts.isNotEmpty) unawaited(showCompose(context));
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.keyK) {
        _searchFocus.requestFocus();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.slash) {
        unawaited(
          showKeyboardShortcutsDialog(context, localeCode: state.localeCode),
        );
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

    // Never hijack single-key shortcuts when typing inside any text field.
    if (isTextInputFocused() || hasAlt) return KeyEventResult.ignored;

    if (event.character == '?' ||
        (hasShift && key == LogicalKeyboardKey.slash)) {
      unawaited(
        showKeyboardShortcutsDialog(context, localeCode: state.localeCode),
      );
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

    final visible = _filteredMessages(state);
    if (visible.isEmpty) return KeyEventResult.ignored;

    if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.keyJ) {
      final currentIdx = visible.indexWhere(
        (m) => m.id == state.selectedMessageId,
      );
      final nextIdx = currentIdx < 0
          ? 0
          : (currentIdx + 1).clamp(0, visible.length - 1);
      _open(visible[nextIdx], wide);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp || key == LogicalKeyboardKey.keyK) {
      final currentIdx = visible.indexWhere(
        (m) => m.id == state.selectedMessageId,
      );
      final prevIdx = currentIdx <= 0 ? 0 : currentIdx - 1;
      _open(visible[prevIdx], wide);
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
    if (key == LogicalKeyboardKey.backspace || key == LogicalKeyboardKey.delete) {
      unawaited(_trashRow(state, active, wide: wide, visible: visible));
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

  Widget _hoverQuickActions(
    BuildContext context,
    AppState state,
    MailSummary m,
    bool wide,
    bool canArchive,
  ) {
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final inTrash = state.isTrashMessage(m);
    Widget btn({
      required IconData icon,
      required String tooltip,
      required VoidCallback onPressed,
      Color? color,
    }) => IconButton(
      onPressed: onPressed,
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
      icon: Icon(icon, size: 16, color: color ?? mutedColor(context)),
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: BoxDecoration(
        color: subtleBg(context),
        border: Border.all(color: borderLine(context)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          btn(
            icon: m.unread
                ? Icons.mark_email_read_outlined
                : Icons.mark_email_unread_outlined,
            tooltip: m.unread
                ? t('标为已读 (U)', 'Mark as read (U)')
                : t('标为未读 (U)', 'Mark as unread (U)'),
            onPressed: () => unawaited(_toggleReadRow(state, m)),
          ),
          btn(
            icon: m.starred ? Icons.star_rounded : Icons.star_border_rounded,
            tooltip: m.starred
                ? t('取消星标 (S)', 'Remove star (S)')
                : t('添加星标 (S)', 'Star (S)'),
            color: m.starred ? const Color(0xFF805638) : null,
            onPressed: () => unawaited(_toggleStarRow(state, m)),
          ),
          btn(
            icon: state.isMessagePinned(m.id)
                ? Icons.push_pin_rounded
                : Icons.push_pin_outlined,
            tooltip: state.isMessagePinned(m.id)
                ? t('取消置顶 (P)', 'Unpin (P)')
                : t('置顶 (P)', 'Pin (P)'),
            color: state.isMessagePinned(m.id) ? accentColor(context) : null,
            onPressed: () => unawaited(_togglePinRow(state, m)),
          ),
          if (canArchive)
            btn(
              icon: Icons.archive_outlined,
              tooltip: t('归档 (E)', 'Archive (E)'),
              onPressed: () {
                _advanceAfterRemoval(state, m, _filteredMessages(state), wide);
                _scheduleSwipeArchive(state, m);
              },
            ),
          if (!inTrash)
            btn(
              icon: Icons.delete_outline,
              tooltip: t('移入垃圾箱 (⌫)', 'Move to Trash'),
              onPressed: () => unawaited(_trashRow(state, m, wide: wide)),
            ),
        ],
      ),
    );
  }

  Widget _list(AppState state, bool wide) {
    final filteringStatus =
        _unreadOnly ||
        _starredOnly ||
        _attachmentsOnly ||
        _triageFilter != null;
    final messages = _filteredMessages(state);
    final filtering =
        filteringStatus ||
        _filterLabelId != null ||
        _fullTextResults != null ||
        state.filter.trim().isNotEmpty;
    final labelsById = {for (final l in state.labels) l.id: l};
    final threadGroups = _threadMode
        ? () {
            final map = <String, List<MailSummary>>{};
            for (final msg in messages) {
              (map[normalizeThreadKey(msg)] ??= []).add(msg);
            }
            return map.entries.toList(growable: false);
          }()
        : null;
    return Column(
      children: [
        if (_selecting)
          Container(
            width: double.infinity,
            color: softAccentBg(context),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  trCode(state.localeCode, '已选 ${_selectedIds.length} 封', '${_selectedIds.length} selected'),
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: accent,
                  ),
                ),
                TextButton(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: _batchBusy
                      ? null
                      : () => setState(() {
                          if (_selectedIds.length == messages.length) {
                            _selectedIds.clear();
                          } else {
                            _selectedIds
                              ..clear()
                              ..addAll(messages.take(50).map((m) => m.id));
                          }
                        }),
                  child: Text(
                    _selectedIds.length == messages.length
                        ? trCode(state.localeCode, '全不选', 'Deselect all')
                        : trCode(state.localeCode, '全选', 'Select all'),
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                IconButton(
                  tooltip: trCode(state.localeCode, '标为已读', 'Mark as read'),
                  visualDensity: VisualDensity.compact,
                  onPressed: _batchBusy || _selectedIds.isEmpty
                      ? null
                      : () => _runBatch(state, messages, 'MARK_READ'),
                  icon: const Icon(Icons.mark_email_read_outlined, size: 18),
                ),
                IconButton(
                  tooltip: trCode(state.localeCode, '标为未读', 'Mark as unread'),
                  visualDensity: VisualDensity.compact,
                  onPressed: _batchBusy || _selectedIds.isEmpty
                      ? null
                      : () => _runBatch(state, messages, 'MARK_UNREAD'),
                  icon: const Icon(Icons.mark_email_unread_outlined, size: 18),
                ),
                IconButton(
                  tooltip: trCode(state.localeCode, '批量归档', 'Archive selected'),
                  visualDensity: VisualDensity.compact,
                  onPressed: _batchBusy || _selectedIds.isEmpty
                      ? null
                      : () => _runBatch(state, messages, 'ARCHIVE'),
                  icon: const Icon(Icons.archive_outlined, size: 18),
                ),
                IconButton(
                  tooltip: trCode(state.localeCode, '批量标记垃圾邮件', 'Report spam'),
                  visualDensity: VisualDensity.compact,
                  onPressed: _batchBusy || _selectedIds.isEmpty
                      ? null
                      : () => _runBatch(state, messages, 'SPAM'),
                  icon: const Icon(
                    Icons.report_gmailerrorred_outlined,
                    size: 18,
                  ),
                ),
                IconButton(
                  tooltip: trCode(state.localeCode, '批量移动文件夹', 'Move to folder'),
                  visualDensity: VisualDensity.compact,
                  onPressed: _batchBusy || _selectedIds.isEmpty
                      ? null
                      : () => _pickBatchMoveFolder(state, messages),
                  icon: const Icon(Icons.drive_file_move_outline, size: 18),
                ),
                IconButton(
                  tooltip: state.inTrashFolder
                      ? trCode(state.localeCode, '批量永久删除', 'Delete forever')
                      : trCode(state.localeCode, '批量移入垃圾箱', 'Move to Trash'),
                  visualDensity: VisualDensity.compact,
                  onPressed: _batchBusy || _selectedIds.isEmpty
                      ? null
                      : () => _runBatch(
                          state,
                          messages,
                          state.inTrashFolder ? 'PERMANENT_DELETE' : 'TRASH',
                        ),
                  icon: const Icon(Icons.delete_outline, size: 18),
                ),
                IconButton(
                  tooltip: trCode(state.localeCode, '退出多选', 'Exit selection'),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => setState(() {
                    _selecting = false;
                    _selectedIds.clear();
                  }),
                  icon: const Icon(Icons.close, size: 18),
                ),
              ],
            ),
          ),
        Selector(
          selector: (_, AppState state) => (
            refreshing: state.refreshing,
            error: state.error,
            warnings: state.mailboxWarnings,
          ),
          builder: (_, status, _) => Column(
            children: [
              if (status.refreshing)
                const LinearProgressIndicator(minHeight: 2),
              if (status.error case final error?)
                Container(
                  width: double.infinity,
                  color: warningBg(context),
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    error,
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xFF805638),
                    ),
                  ),
                ),
              if (status.warnings.isNotEmpty)
                Container(
                  width: double.infinity,
                  color: warningBg(context),
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    status.warnings.join('\n'),
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: messages.isEmpty
              ? Selector<AppState, bool>(
                  selector: (_, state) =>
                      (state.refreshing && state.messages.isEmpty) ||
                      (_unreadLoading && _unreadResults == null),
                  builder: (_, loading, _) => loading
                      ? Center(
                          child: Text(
                            trCode(state.localeCode, '正在加载邮件…', 'Loading messages...'),
                            style: const TextStyle(color: muted),
                          ),
                        )
                      : _empty(
                          title: filtering
                              ? trCode(state.localeCode, '没有匹配的邮件', 'No matching messages')
                              : trCode(state.localeCode, '这里很安静', 'All quiet here'),
                          detail: _shouldQueryUnread(state)
                              ? (state.activeSnoozedCount > 0
                                    ? trCode(
                                        state.localeCode,
                                        '收件箱没有其他未读邮件，部分未读可能在「稍后提醒」中。',
                                        'No other unread messages in Inbox; some may be in Snoozed.',
                                      )
                                    : trCode(
                                        state.localeCode,
                                        '当前收件箱没有未读邮件。',
                                        'No unread messages in this inbox.',
                                      ))
                              : filtering
                              ? trCode(
                                  state.localeCode,
                                  '筛选只覆盖当前加载的最近邮件。',
                                  'Filters apply to currently loaded recent messages.',
                                )
                              : state.offline
                              ? trCode(
                                  state.localeCode,
                                  '离线时可以查看已缓存的邮件列表。',
                                  'You can view cached messages while offline.',
                                )
                              : trCode(
                                  state.localeCode,
                                  '当前文件夹没有已加载的邮件。点击刷新检查新来信。',
                                  'No loaded messages in this folder. Refresh to check for new mail.',
                                ),
                          action: filtering ? () => _clearFilters(state) : null,
                          actionText: trCode(state.localeCode, '清除筛选', 'Clear filters'),
                          actionIcon: Icons.filter_alt_off_outlined,
                        ),
                )
              : _threadMode && threadGroups != null
              ? RefreshIndicator(
                  onRefresh: state.loadInbox,
                  child: ListView.separated(
                    physics: const AlwaysScrollableScrollPhysics(),
                    itemCount: threadGroups.length,
                    separatorBuilder: (_, _) =>
                        const Divider(indent: 22, endIndent: 22),
                    itemBuilder: (context, index) {
                      final entry = threadGroups[index];
                      final items = entry.value;
                      final latest = items.first;
                      final expanded = _expandedThreads.contains(entry.key);
                      final unreadCount = items.where((m) => m.unread).length;
                      return Column(
                        children: [
                          Material(
                            color: state.selectedMessageId == latest.id
                                ? selectedTileBg(context)
                                : surfaceBg(context),
                            child: InkWell(
                              onTap: () {
                                if (items.length > 1) {
                                  setState(() {
                                    if (!_expandedThreads.add(entry.key)) {
                                      _expandedThreads.remove(entry.key);
                                    }
                                  });
                                } else {
                                  _open(latest, wide);
                                }
                              },
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 22,
                                  vertical: 16,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        if (unreadCount > 0) ...[
                                          Container(
                                            width: 6,
                                            height: 6,
                                            decoration: BoxDecoration(
                                              color: accentColor(context),
                                              shape: BoxShape.circle,
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                        ],
                                        Expanded(
                                          child: Text(
                                            latest.from.name.isEmpty
                                                ? latest.from.email
                                                : latest.from.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 13,
                                              fontWeight: unreadCount > 0
                                                  ? FontWeight.w700
                                                  : FontWeight.w500,
                                            ),
                                          ),
                                        ),
                                        if (items.length > 1)
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 7,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: softAccentBg(context),
                                              borderRadius:
                                                  BorderRadius.circular(999),
                                            ),
                                            child: Text(
                                              trCode(state.localeCode, '${items.length} 封', '${items.length}'),
                                              style: TextStyle(
                                                fontSize: 10,
                                                fontWeight: FontWeight.w700,
                                                color: accentColor(context),
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      latest.subject,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 14,
                                        fontWeight: unreadCount > 0
                                            ? FontWeight.w700
                                            : FontWeight.w400,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          if (expanded && items.length > 1)
                            for (final child in items)
                              Material(
                                color: state.selectedMessageId == child.id
                                    ? selectedTileBg(context)
                                    : subtleBg(context),
                                child: ListTile(
                                  dense: true,
                                  contentPadding: const EdgeInsets.only(
                                    left: 36,
                                    right: 22,
                                  ),
                                  title: Text(
                                    child.from.name.isEmpty
                                        ? child.from.email
                                        : child.from.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: child.unread
                                          ? FontWeight.w700
                                          : FontWeight.w400,
                                    ),
                                  ),
                                  subtitle: Text(
                                    child.subject,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                  onTap: () => _open(child, wide),
                                ),
                              ),
                        ],
                      );
                    },
                  ),
                )
              : RefreshIndicator(
                  onRefresh: state.loadInbox,
                  child: ListView.separated(
                    physics: const AlwaysScrollableScrollPhysics(),
                    itemCount: messages.length,
                    findItemIndexCallback: (key) {
                      if (key is! ValueKey<String>) return null;
                      final indices = _rowIndices[messages] ??= {
                        for (final (index, mail) in messages.indexed)
                          mail.id: index,
                      };
                      return indices[key.value];
                    },
                    separatorBuilder: (_, index) =>
                        const Divider(indent: 22, endIndent: 22),
                    itemBuilder: (context, index) {
                      final m = messages[index];
                      final date = DateTime.fromMillisecondsSinceEpoch(
                        m.receivedAt,
                      ).toLocal();
                      final now = DateTime.now();
                      final time =
                          date.year == now.year &&
                              date.month == now.month &&
                              date.day == now.day
                          ? '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}'
                          : '${date.month}/${date.day}';
                      final selected = _selectedIds.contains(m.id);
                      final canArchive = _canArchive(state, m);
                      final hovered = !_selecting && _hoveredMessageId == m.id;
                      final rowWidget = MouseRegion(
                        key: _selecting ? ValueKey(m.id) : null,
                        onEnter: (_) {
                          if (_hoveredMessageId != m.id) {
                            setState(() => _hoveredMessageId = m.id);
                          }
                        },
                        onExit: (_) {
                          if (_hoveredMessageId == m.id) {
                            setState(() => _hoveredMessageId = null);
                          }
                        },
                        child: GestureDetector(
                          onSecondaryTapUp: (details) => _showRowContextMenu(
                            context,
                            state,
                            m,
                            details.globalPosition,
                            wide,
                          ),
                          child: Material(
                            color:
                                selected ||
                                    (wide && state.selectedMessageId == m.id)
                                ? selectedTileBg(context)
                                : hovered
                                ? subtleBg(context)
                                : surfaceBg(context),
                            child: InkWell(
                              onTap: () => _selecting
                                  ? _toggleSelection(m.id)
                                  : _open(m, wide),
                              onLongPress: () {
                                setState(() {
                                  _selecting = true;
                                  _selectedIds.add(m.id);
                                });
                              },
                              child: Padding(
                                padding: EdgeInsets.symmetric(
                                  horizontal: state.compactList ? 16 : 22,
                                  vertical: state.compactList ? 10 : 16,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        if (_selecting) ...[
                                          SizedBox(
                                            width: 22,
                                            height: 22,
                                            child: Checkbox(
                                              value: selected,
                                              visualDensity:
                                                  VisualDensity.compact,
                                              onChanged: (_) =>
                                                  _toggleSelection(m.id),
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                        ],
                                        if (m.unread) ...[
                                          Container(
                                            width: 6,
                                            height: 6,
                                            decoration: const BoxDecoration(
                                              color: accent,
                                              shape: BoxShape.circle,
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                        ],
                                        Expanded(
                                          child: Text(
                                            m.from.name.isEmpty
                                                ? m.from.email
                                                : m.from.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 13,
                                              fontWeight: m.unread
                                                  ? FontWeight.w700
                                                  : FontWeight.w500,
                                            ),
                                          ),
                                        ),
                                        if (hovered) ...[
                                          const SizedBox(width: 6),
                                          _hoverQuickActions(
                                            context,
                                            state,
                                            m,
                                            wide,
                                            canArchive,
                                          ),
                                        ] else ...[
                                          if (state.isMessagePinned(m.id)) ...[
                                            const SizedBox(width: 6),
                                            Icon(
                                              Icons.push_pin_rounded,
                                              size: 14,
                                              color: accentColor(context),
                                              semanticLabel: trCode(state.localeCode, '已置顶', 'Pinned'),
                                            ),
                                          ],
                                          if (m.attachmentNames.isNotEmpty) ...[
                                            const SizedBox(width: 6),
                                            Icon(
                                              Icons.attach_file,
                                              size: 15,
                                              color: mutedColor(context),
                                              semanticLabel: trCode(state.localeCode, '含附件', 'Has attachments'),
                                            ),
                                          ],
                                          if (m.starred) ...[
                                            const SizedBox(width: 8),
                                            Icon(
                                              Icons.star_rounded,
                                              size: 17,
                                              color: const Color(0xFF805638),
                                              semanticLabel: trCode(state.localeCode, '已收藏', 'Starred'),
                                            ),
                                          ],
                                          const SizedBox(width: 10),
                                          Text(
                                            time,
                                            style: const TextStyle(
                                              fontSize: 11,
                                              color: muted,
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    SizedBox(height: state.compactList ? 4 : 6),
                                    Text(
                                      m.subject,
                                      maxLines: state.compactList ? 1 : 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: state.compactList ? 13 : 14,
                                        height: 1.45,
                                        fontWeight: m.unread
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                      ),
                                    ),
                                    if (m.snippet case final preview?
                                        when preview.isNotEmpty) ...[
                                      SizedBox(
                                        height: state.compactList ? 2 : 4,
                                      ),
                                      Text(
                                        preview,
                                        maxLines: state.compactList ? 1 : 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12,
                                          height: 1.45,
                                          color: mutedColor(context),
                                        ),
                                      ),
                                    ],
                                    SizedBox(
                                      height: state.compactList ? 6 : 10,
                                    ),
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 4,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 3,
                                          ),
                                          decoration: BoxDecoration(
                                            color: chipBg(context),
                                            borderRadius: BorderRadius.circular(
                                              5,
                                            ),
                                          ),
                                          child: Text(
                                            m.accountName,
                                            style: const TextStyle(
                                              color: muted,
                                              fontSize: 10,
                                            ),
                                          ),
                                        ),
                                        for (final lid
                                            in state.labelAssignments[m.id] ??
                                                const <String>[])
                                          if (labelsById[lid] case final lbl?)
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 7,
                                                    vertical: 2,
                                                  ),
                                              decoration: BoxDecoration(
                                                color: parseHexColor(
                                                  lbl.color,
                                                ).withValues(alpha: 0.14),
                                                borderRadius:
                                                    BorderRadius.circular(999),
                                              ),
                                              child: Text(
                                                lbl.name,
                                                style: TextStyle(
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.w600,
                                                  color: parseHexColor(
                                                    lbl.color,
                                                  ),
                                                ),
                                              ),
                                            ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                      if (_selecting) return rowWidget;
                      final archiveInk = isDarkTheme(context)
                          ? const Color(0xFFF0B97A)
                          : const Color(0xFF805638);
                      return Dismissible(
                        key: ValueKey(m.id),
                        direction: canArchive
                            ? DismissDirection.horizontal
                            : DismissDirection.startToEnd,
                        dismissThresholds: const {
                          DismissDirection.startToEnd: 0.24,
                          DismissDirection.endToStart: 0.28,
                        },
                        movementDuration: const Duration(milliseconds: 180),
                        resizeDuration: const Duration(milliseconds: 160),
                        background: Container(
                          color: softAccentBg(context),
                          alignment: Alignment.centerLeft,
                          padding: const EdgeInsets.symmetric(horizontal: 20),
                          child: Row(
                            children: [
                              Icon(
                                m.unread
                                    ? Icons.mark_email_read_outlined
                                    : Icons.mark_email_unread_outlined,
                                color: accentColor(context),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                m.unread
                                    ? trCode(state.localeCode, '标为已读', 'Mark read')
                                    : trCode(state.localeCode, '标为未读', 'Mark unread'),
                                style: TextStyle(
                                  color: accentColor(context),
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                        secondaryBackground: Container(
                          color: warningBg(context),
                          alignment: Alignment.centerRight,
                          padding: const EdgeInsets.symmetric(horizontal: 20),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              Text(
                                trCode(state.localeCode, '归档', 'Archive'),
                                style: TextStyle(
                                  color: archiveInk,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Icon(
                                Icons.archive_outlined,
                                color: archiveInk,
                              ),
                            ],
                          ),
                        ),
                        confirmDismiss: (direction) async {
                          if (direction == DismissDirection.startToEnd) {
                            HapticFeedback.lightImpact();
                            final markRead = m.unread;
                            unawaited(
                              state.markSeen(m, markRead).catchError((Object e) {
                                if (context.mounted) showError(context, e);
                              }),
                            );
                            final messenger = ScaffoldMessenger.maybeOf(context);
                            messenger?.hideCurrentSnackBar();
                            messenger?.showSnackBar(
                              SnackBar(
                                behavior: SnackBarBehavior.floating,
                                duration: const Duration(milliseconds: 1800),
                                content: Text(
                                  markRead
                                      ? trCode(state.localeCode, '已标为已读', 'Marked as read')
                                      : trCode(state.localeCode, '已标为未读', 'Marked as unread'),
                                ),
                              ),
                            );
                            return false;
                          }
                          return canArchive;
                        },
                        onDismissed: (direction) {
                          if (direction == DismissDirection.endToStart) {
                            _scheduleSwipeArchive(state, m);
                          }
                        },
                        child: rowWidget,
                      );
                    },
                  ),
                ),
        ),
      ],
    );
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
                      onPressed: () => unawaited(
                        showKeyboardShortcutsDialog(context, localeCode: lc),
                      ),
                      icon: const Icon(Icons.keyboard_alt_outlined),
                      tooltip: t('键盘快捷键 (?)', 'Keyboard shortcuts (?)'),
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
                      child: CircleAvatar(
                        radius: 17,
                        backgroundColor: chipBg(context),
                        child: Text(
                          view.username.characters.firstOrNull
                                  ?.toUpperCase() ??
                              'M',
                          style: TextStyle(
                            fontSize: 12,
                            color: accentColor(context),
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
                                        '从左侧选择邮件，或按 J / K 键盘切换，按 ? 查看快捷键。',
                                        'Pick an email, press J / K to navigate, or ? for shortcuts.',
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
        return Focus(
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
        );
      },
    );
  }

  void _resetSearch() {
    setState(() {
      _searchVersion++;
      _fullTextSearching = false;
      _fullTextResults = null;
      _unreadVersion++;
      _unreadLoading = false;
      _unreadResults = null;
      _labelResults = null;
      _filterLabelId = null;
      _selecting = false;
      _selectedIds.clear();
      _search.clear();
    });
  }

  void _clearFilters(AppState state) {
    _resetSearch();
    setState(() {
      _unreadOnly = false;
      _starredOnly = false;
      _attachmentsOnly = false;
      _snoozedOnly = false;
      _triageFilter = null;
    });
    state.setFilter('');
  }

  Widget _searchBar(AppState state, {bool wrapFilters = false}) {
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    const chipPadding = EdgeInsets.symmetric(horizontal: 6, vertical: 0);
    const chipLabelPadding = EdgeInsets.symmetric(horizontal: 4);
    final filterChips = <Widget>[
      if (state.inTrashFolder)
        ActionChip(
          avatar: const Icon(Icons.delete_forever_outlined, size: 16),
          label: Text(t('清空垃圾箱', 'Empty Trash')),
          onPressed: _batchBusy ? null : () => _emptyTrash(state),
        ),
      ChoiceChip(
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: chipPadding,
        labelPadding: chipLabelPadding,
        label: Text(t('人际', 'People'), style: const TextStyle(fontSize: 12)),
        selected: _triageFilter == 'PEOPLE',
        onSelected: (enabled) =>
            setState(() => _triageFilter = enabled ? 'PEOPLE' : null),
      ),
      ChoiceChip(
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: chipPadding,
        labelPadding: chipLabelPadding,
        label: Text(t('通知', 'Updates'), style: const TextStyle(fontSize: 12)),
        selected: _triageFilter == 'NOTIFICATIONS',
        onSelected: (enabled) => setState(
          () => _triageFilter = enabled ? 'NOTIFICATIONS' : null,
        ),
      ),
      FilterChip(
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: chipPadding,
        labelPadding: chipLabelPadding,
        label: Text(t('仅未读', 'Unread'), style: const TextStyle(fontSize: 12)),
        selected: _unreadOnly,
        onSelected: (enabled) {
          setState(() {
            _unreadOnly = enabled;
            if (!enabled) {
              _unreadVersion++;
              _unreadLoading = false;
              _unreadResults = null;
            }
          });
          if (_fullTextResults != null) {
            unawaited(_runFullTextSearch(state, refresh: true));
          } else if (_shouldQueryUnread(state)) {
            unawaited(_loadUnreadInbox(state));
          }
        },
      ),
      FilterChip(
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: chipPadding,
        labelPadding: chipLabelPadding,
        label: Text(t('仅收藏', 'Starred'), style: const TextStyle(fontSize: 12)),
        selected: _starredOnly,
        onSelected: (enabled) => setState(() => _starredOnly = enabled),
      ),
      FilterChip(
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: chipPadding,
        labelPadding: chipLabelPadding,
        label: Text(
          t('含附件', 'Attachments'),
          style: const TextStyle(fontSize: 12),
        ),
        selected: _attachmentsOnly,
        onSelected: (enabled) {
          setState(() => _attachmentsOnly = enabled);
          if (_fullTextResults != null) {
            unawaited(_runFullTextSearch(state, refresh: true));
          } else if (_shouldQueryUnread(state)) {
            unawaited(_loadUnreadInbox(state, refresh: true));
          }
        },
      ),
      FilterChip(
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: chipPadding,
        labelPadding: chipLabelPadding,
        label: Text(
          t('按主题聚合', 'Threaded'),
          style: const TextStyle(fontSize: 12),
        ),
        selected: _threadMode,
        onSelected: (enabled) => setState(() => _threadMode = enabled),
      ),
      if (state.activeSnoozedCount > 0 || _snoozedOnly)
        FilterChip(
          visualDensity: VisualDensity.compact,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: chipPadding,
          labelPadding: chipLabelPadding,
          avatar: const Icon(Icons.schedule_rounded, size: 14),
          label: Text(
            t(
              '稍后提醒 (${state.activeSnoozedCount})',
              'Snoozed (${state.activeSnoozedCount})',
            ),
            style: const TextStyle(fontSize: 12),
          ),
          selected: _snoozedOnly,
          onSelected: (enabled) => setState(() => _snoozedOnly = enabled),
        ),
      if (state.labels.isNotEmpty)
        PopupMenuButton<String>(
          tooltip: t('按标签筛选', 'Filter by label'),
          onSelected: (value) => unawaited(
            _selectLabelFilter(state, value.isEmpty ? null : value),
          ),
          itemBuilder: (_) => [
            PopupMenuItem(value: '', child: Text(t('全部标签', 'All labels'))),
            for (final l in state.labels)
              PopupMenuItem(
                value: l.id,
                child: Row(
                  children: [
                    CircleAvatar(
                      radius: 5,
                      backgroundColor: parseHexColor(l.color),
                    ),
                    const SizedBox(width: 8),
                    Text(l.name),
                  ],
                ),
              ),
          ],
          child: Chip(
            visualDensity: VisualDensity.compact,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            padding: chipPadding,
            labelPadding: chipLabelPadding,
            avatar: const Icon(Icons.label_outline, size: 15),
            label: Text(
              _filterLabelId == null
                  ? t('标签', 'Labels')
                  : state.labels
                        .where((l) => l.id == _filterLabelId)
                        .map((l) => l.name)
                        .firstOrNull ??
                    t('标签', 'Labels'),
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ),
      ActionChip(
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: chipPadding,
        labelPadding: chipLabelPadding,
        avatar: Icon(
          _selecting ? Icons.check_box : Icons.checklist_outlined,
          size: 16,
        ),
        label: Text(
          _selecting ? t('完成多选', 'Done') : t('多选', 'Select'),
          style: const TextStyle(fontSize: 12),
        ),
        onPressed: () => setState(() {
          _selecting = !_selecting;
          if (!_selecting) _selectedIds.clear();
        }),
      ),
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _search,
            focusNode: _searchFocus,
            onChanged: (value) {
              if (_fullTextResults != null && value.trim().isEmpty) {
                setState(() {
                  _fullTextResults = null;
                  _fullTextSearching = false;
                  _searchVersion++;
                });
              }
              state.setFilter(value);
            },
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _runFullTextSearch(state),
            decoration: InputDecoration(
              hintText: t(
                '筛选当前邮件，回车全文搜索',
                'Filter mail, press Enter to search all',
              ),
              prefixIcon: const Icon(Icons.search, size: 20),
              suffixIcon: _search.text.isEmpty
                  ? null
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: t(
                            '全文搜索已缓存邮件，可用 in:archive、in:trash、in:anywhere',
                            'Search cached mail with in:archive, in:trash, in:anywhere',
                          ),
                          onPressed: _fullTextSearching
                              ? null
                              : () => _runFullTextSearch(state),
                          icon: _fullTextSearching
                              ? const SizedBox.square(
                                  dimension: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.manage_search, size: 19),
                        ),
                        IconButton(
                          tooltip: t('清空邮件筛选文字', 'Clear search'),
                          onPressed: () {
                            setState(() {
                              _fullTextResults = null;
                              _fullTextSearching = false;
                              _searchVersion++;
                            });
                            _search.clear();
                            state.setFilter('');
                          },
                          icon: const Icon(Icons.close, size: 18),
                        ),
                      ],
                    ),
              isDense: true,
            ),
          ),
          const SizedBox(height: 8),
          if (wrapFilters)
            Wrap(spacing: 6, runSpacing: 6, children: filterChips)
          else
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (var i = 0; i < filterChips.length; i++) ...[
                    if (i > 0) const SizedBox(width: 6),
                    filterChips[i],
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}
