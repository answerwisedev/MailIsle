import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import '../platform/desktop_notifications.dart';
import 'account_dialog.dart';
import 'compose_dialog.dart';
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
  bool _threadMode = false;
  String? _triageFilter; // null | 'PEOPLE' | 'NOTIFICATIONS'
  bool _selecting = false;
  bool _batchBusy = false;
  bool _fullTextSearching = false;
  List<MailSummary>? _fullTextResults;
  String? _filterLabelId;
  List<MailSummary>? _labelResults;
  final _expandedThreads = <String>{};
  final _selectedIds = <String>{};
  final _pendingArchiveIds = <String>{};
  final _pendingArchiveTimers = <String, Timer>{};
  final _pendingArchiveItems = <String, MailSummary>{};
  final _seenDesktopIds = <String>{};
  bool _desktopSeeded = false;
  bool _desktopShowPreview = true;
  bool _markingAllRead = false;
  int _lastDesktopBadge = -1;
  Timer? _syncTimer;
  int _watchGeneration = 0;
  Completer<void>? _watchAbort;
  Timer? _watchDelay;
  Completer<void>? _watchPause;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.autoSync) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final state = context.read<AppState>();
        if (state.authenticated) {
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
          unawaited(state.registerMobilePush());
          _scheduleAutoSync();
          unawaited(_watchChanges());
        }
      });
    }
  }

  void _scheduleAutoSync() {
    _syncTimer?.cancel();
    if (!widget.autoSync) return;
    _syncTimer = Timer.periodic(const Duration(seconds: 60), (_) {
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
        if (revision != null && change.revision != revision) {
          unawaited(
            state
                .loadInbox(cached: true)
                .then((_) {
                  if (!mounted) return;
                  _handleDesktopNotifications(state);
                  unawaited(state.prefetchTopMessages());
                })
                .catchError((Object _) {}),
          );
        } else if (revision != null &&
            DateTime.now().difference(asked) < const Duration(seconds: 2)) {
          await _pauseWatch(const Duration(seconds: 5));
        }
        revision = change.revision;
      } catch (_) {
        if (!current()) break;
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
    for (final entry in _pendingArchiveTimers.entries.toList()) {
      entry.value.cancel();
      final mail = _pendingArchiveItems.remove(entry.key);
      if (mail != null) {
        unawaited(context.read<AppState>().archiveMessage(mail).catchError((_) {}));
      }
    }
    _pendingArchiveTimers.clear();
    WidgetsBinding.instance.removeObserver(this);
    _syncTimer?.cancel();
    _watchGeneration++;
    _stopWatching();
    _cancelDetail?.call();
    _search.dispose();
    _searchFocus.dispose();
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
    if (!DesktopNotifications.supported || !widget.autoSync) return;
    if (state.selectedAccountId != null || state.folder != 'INBOX') return;
    final list = state.messages;
    final unreadCount = list.where((m) => m.unread && !m.inTrash).length;
    if (unreadCount != _lastDesktopBadge) {
      _lastDesktopBadge = unreadCount;
      unawaited(DesktopNotifications.setBadge(unreadCount));
    }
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
          !m.inTrash &&
          !m.outgoing &&
          m.receivedAt >= cutoff &&
          notified < 3) {
        final sender = m.from.name.trim().isNotEmpty
            ? m.from.name.trim()
            : m.from.email.trim();
        final subject = m.subject.trim().isNotEmpty ? m.subject.trim() : '（无主题）';
        unawaited(
          DesktopNotifications.show(
            id: m.id,
            title: _desktopShowPreview
                ? (sender.isEmpty ? '新邮件' : sender)
                : '信屿 MailIsle',
            body: _desktopShowPreview ? subject : '收到一封新邮件',
          ),
        );
        notified++;
      }
    }
    while (_seenDesktopIds.length > 500) {
      _seenDesktopIds.remove(_seenDesktopIds.first);
    }
  }

  void _scheduleSwipeArchive(AppState state, MailSummary m) {
    HapticFeedback.mediumImpact();
    _pendingArchiveTimers.remove(m.id)?.cancel();
    _pendingArchiveItems[m.id] = m;
    setState(() => _pendingArchiveIds.add(m.id));
    Future<void> commit() async {
      _pendingArchiveTimers.remove(m.id);
      final target = _pendingArchiveItems.remove(m.id);
      if (target == null) return;
      try {
        await state.archiveMessage(target);
        if (mounted) setState(() => _pendingArchiveIds.remove(target.id));
      } catch (e) {
        if (mounted) {
          setState(() => _pendingArchiveIds.remove(target.id));
          showError(context, e);
        }
      }
    }

    _pendingArchiveTimers[m.id] = Timer(
      const Duration(milliseconds: 3200),
      () => unawaited(commit()),
    );
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 3),
        content: const Text('已归档'),
        action: SnackBarAction(
          label: '撤销',
          onPressed: () {
            _pendingArchiveTimers.remove(m.id)?.cancel();
            _pendingArchiveItems.remove(m.id);
            if (mounted) setState(() => _pendingArchiveIds.remove(m.id));
          },
        ),
      ),
    );
  }

  Future<void> _selectLabelFilter(AppState state, String? labelId) async {
    setState(() {
      _filterLabelId = labelId;
      _selectedIds.clear();
    });
    if (labelId == null) {
      setState(() => _labelResults = null);
      return;
    }
    try {
      final results = await state.getMessagesForLabel(labelId);
      if (mounted && _filterLabelId == labelId) {
        setState(() => _labelResults = results);
      }
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  void _open(MailSummary summary, bool wide) {
    final state = context.read<AppState>();
    final inTrash = state.isTrashMessage(summary);
    final preview = state.messagePreview(summary);
    final future = state.openMessage(summary);
    void cancel() => state.cancelMessageLoad(future);
    void showDeleted() {
      if (mounted) showError(context, '邮件已永久删除');
    }

    if (wide) {
      _cancelDetail = cancel;
      setState(() {
        _detail = MessageReader(
          key: ValueKey(summary.id),
          future: future,
          initialDetail: preview,
          allowPermanentDelete: inTrash,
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
            appBar: AppBar(title: const Text('邮件')),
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

  Widget _navigation(AppState state, {bool drawer = false}) => SafeArea(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(22, 28, 18, 32),
          child: Row(
            children: [
              BrandMark(size: 36),
              SizedBox(width: 12),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '信屿',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
                  ),
                  Text(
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
            onTap: () {
              _search.clear();
              state.selectMailbox(null);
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
                  onTap: () {
                    _search.clear();
                    state.selectMailbox(a.id);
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
                          _search.clear();
                          state.selectMailbox(
                            state.selectedAccountId,
                            f['path'],
                          );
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

  Future<void> _runFullTextSearch(AppState state) async {
    final q = _search.text.trim();
    if (q.isEmpty) {
      setState(() => _fullTextResults = null);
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
      if (mounted) setState(() => _fullTextResults = results);
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _fullTextSearching = false);
    }
  }

  void _toggleSelection(String id) {
    setState(() {
      if (!_selectedIds.add(id)) {
        _selectedIds.remove(id);
      }
      if (_selectedIds.isEmpty) _selecting = false;
    });
  }

  Future<void> _runBatch(
    AppState state,
    List<MailSummary> visible,
    String action, {
    String? folder,
  }) async {
    final targets = visible.where((m) => _selectedIds.contains(m.id)).toList();
    if (targets.isEmpty || _batchBusy) return;
    setState(() => _batchBusy = true);
    try {
      final result = await state.batchMailAction(
        targets,
        action,
        folder: folder,
      );
      if (!mounted) return;
      setState(() {
        _selectedIds.clear();
        _selecting = false;
      });
      final label = switch (action) {
        'MARK_READ' => '标为已读',
        'MARK_UNREAD' => '标为未读',
        'ARCHIVE' => '归档',
        'SPAM' => '标记垃圾邮件',
        'TRASH' => '移入垃圾箱',
        'MOVE' => '移动到 ${folder ?? '目标文件夹'}',
        _ => '处理',
      };
      final text = result.failed.isEmpty
          ? '已将 ${result.succeeded.length} 封邮件$label'
          : '$label：成功 ${result.succeeded.length} 封，失败 ${result.failed.length} 封';
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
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
      showError(context, '批量移动文件夹仅支持选择同一邮箱下的邮件');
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
        title: const Text('批量移动到文件夹'),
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

  Widget _list(AppState state, bool wide) {
    final matchingText =
        _filterLabelId != null
            ? (_labelResults ?? const <MailSummary>[])
            : (_fullTextResults ?? state.visibleMessages);
    final filteringStatus =
        _unreadOnly ||
        _starredOnly ||
        _attachmentsOnly ||
        _triageFilter != null;
    final convCategories = _triageFilter == null
        ? const <String, String>{}
        : {
            for (final c in state.conversations)
              c.contactEmail.trim().toLowerCase(): c.category,
          };
    final messages = (filteringStatus || _pendingArchiveIds.isNotEmpty)
        ? matchingText
              .where((message) {
                if (_pendingArchiveIds.contains(message.id)) return false;
                return (!_unreadOnly || message.unread) &&
                    (!_starredOnly || message.starred) &&
                    (!_attachmentsOnly || message.attachmentNames.isNotEmpty) &&
                    (_triageFilter == null ||
                        _triageCategory(message, convCategories) ==
                            _triageFilter);
              })
              .toList(growable: false)
        : matchingText;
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
                  '已选 ${_selectedIds.length} 封',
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
                    _selectedIds.length == messages.length ? '全不选' : '全选',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                IconButton(
                  tooltip: '标为已读',
                  visualDensity: VisualDensity.compact,
                  onPressed: _batchBusy || _selectedIds.isEmpty
                      ? null
                      : () => _runBatch(state, messages, 'MARK_READ'),
                  icon: const Icon(Icons.mark_email_read_outlined, size: 18),
                ),
                IconButton(
                  tooltip: '标为未读',
                  visualDensity: VisualDensity.compact,
                  onPressed: _batchBusy || _selectedIds.isEmpty
                      ? null
                      : () => _runBatch(state, messages, 'MARK_UNREAD'),
                  icon: const Icon(Icons.mark_email_unread_outlined, size: 18),
                ),
                IconButton(
                  tooltip: '批量归档',
                  visualDensity: VisualDensity.compact,
                  onPressed: _batchBusy || _selectedIds.isEmpty
                      ? null
                      : () => _runBatch(state, messages, 'ARCHIVE'),
                  icon: const Icon(Icons.archive_outlined, size: 18),
                ),
                IconButton(
                  tooltip: '批量标记垃圾邮件',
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
                  tooltip: '批量移动文件夹',
                  visualDensity: VisualDensity.compact,
                  onPressed: _batchBusy || _selectedIds.isEmpty
                      ? null
                      : () => _pickBatchMoveFolder(state, messages),
                  icon: const Icon(Icons.drive_file_move_outline, size: 18),
                ),
                IconButton(
                  tooltip: '批量移入垃圾箱',
                  visualDensity: VisualDensity.compact,
                  onPressed: _batchBusy || _selectedIds.isEmpty
                      ? null
                      : () => _runBatch(state, messages, 'TRASH'),
                  icon: const Icon(Icons.delete_outline, size: 18),
                ),
                IconButton(
                  tooltip: '退出多选',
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
                      state.refreshing && state.messages.isEmpty,
                  builder: (_, loading, _) => loading
                      ? const Center(
                          child: Text(
                            '正在加载邮件…',
                            style: TextStyle(color: muted),
                          ),
                        )
                      : _empty(
                          title: filtering ? '没有匹配的邮件' : '这里很安静',
                          detail: filtering
                              ? '筛选只覆盖当前加载的最近邮件。'
                              : state.offline
                              ? '离线时可以查看已缓存的邮件列表。'
                              : '当前文件夹没有已加载的邮件。点击刷新检查新来信。',
                          action: filtering ? () => _clearFilters(state) : null,
                          actionText: '清除筛选',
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
                                              '${items.length} 封',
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
                      final rowWidget = Material(
                        key: _selecting ? ValueKey(m.id) : null,
                        color: selected || (wide && state.selectedMessageId == m.id)
                            ? selectedTileBg(context)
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
                            padding: const EdgeInsets.symmetric(
                              horizontal: 22,
                              vertical: 20,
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
                                          visualDensity: VisualDensity.compact,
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
                                    if (m.attachmentNames.isNotEmpty) ...[
                                      const SizedBox(width: 6),
                                      Icon(
                                        Icons.attach_file,
                                        size: 15,
                                        color: mutedColor(context),
                                        semanticLabel: '含附件',
                                      ),
                                    ],
                                    if (m.starred) ...[
                                      const SizedBox(width: 8),
                                      const Icon(
                                        Icons.star_rounded,
                                        size: 17,
                                        color: Color(0xFF805638),
                                        semanticLabel: '已收藏',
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
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  m.subject,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14,
                                    height: 1.5,
                                    fontWeight: m.unread
                                        ? FontWeight.w700
                                        : FontWeight.w400,
                                  ),
                                ),
                                const SizedBox(height: 12),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: chipBg(context),
                                        borderRadius: BorderRadius.circular(5),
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
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 7,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: parseHexColor(
                                              lbl.color,
                                            ).withValues(alpha: 0.14),
                                            borderRadius: BorderRadius.circular(
                                              999,
                                            ),
                                          ),
                                          child: Text(
                                            lbl.name,
                                            style: TextStyle(
                                              fontSize: 10,
                                              fontWeight: FontWeight.w600,
                                              color: parseHexColor(lbl.color),
                                            ),
                                          ),
                                        ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                      if (_selecting) return rowWidget;
                      final canArchive =
                          !state.isTrashMessage(m) &&
                          !state.folder.toLowerCase().contains('archive') &&
                          state.folder != '归档';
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
                                m.unread ? '标为已读' : '标为未读',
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
                                '归档',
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
                                content: Text(markRead ? '已标为已读' : '已标为未读'),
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
            Container(
              padding: EdgeInsets.fromLTRB(sidebar ? 28 : 16, 18, 18, 18),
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
                  child: Row(
                    children: [
                      SizedBox(
                        width: wide
                            ? (constraints.maxWidth >= 1280 ? 396 : 372)
                            : null,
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
                        const VerticalDivider(width: 1),
                        Expanded(
                          child:
                              view.messageId == null || _detail == null
                              ? _empty(
                                  title: t('留一点空间，读一封信', 'Select a message to read'),
                                  detail: t(
                                    '从左侧选择邮件，或写下新的消息。',
                                    'Pick any email from the list, or compose a new one.',
                                  ),
                                )
                              : _detail!,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
          ],
        );
        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.keyN, meta: true): () {
              if (view.accounts.isNotEmpty) unawaited(showCompose(context));
            },
            const SingleActivator(LogicalKeyboardKey.keyN, control: true): () {
              if (view.accounts.isNotEmpty) unawaited(showCompose(context));
            },
            const SingleActivator(LogicalKeyboardKey.keyK, meta: true): () =>
                _searchFocus.requestFocus(),
            const SingleActivator(LogicalKeyboardKey.keyK, control: true): () =>
                _searchFocus.requestFocus(),
          },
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
                    SizedBox(width: 232, child: _navigation(state)),
                    const VerticalDivider(width: 1),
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

  void _clearFilters(AppState state) {
    setState(() {
      _unreadOnly = false;
      _starredOnly = false;
      _attachmentsOnly = false;
      _triageFilter = null;
      _filterLabelId = null;
      _labelResults = null;
      _fullTextResults = null;
      _search.clear();
    });
    state.setFilter('');
  }

  Widget _searchBar(AppState state, {bool wrapFilters = false}) {
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    const chipPadding = EdgeInsets.symmetric(horizontal: 6, vertical: 0);
    const chipLabelPadding = EdgeInsets.symmetric(horizontal: 4);
    final filterChips = <Widget>[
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
        onSelected: (enabled) => setState(() => _unreadOnly = enabled),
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
        onSelected: (enabled) => setState(() => _attachmentsOnly = enabled),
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
                setState(() => _fullTextResults = null);
              }
              state.setFilter(value);
            },
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _runFullTextSearch(state),
            decoration: InputDecoration(
              hintText: t('筛选当前邮件，回车全文搜索', 'Filter mail, press Enter to search all'),
              prefixIcon: const Icon(Icons.search, size: 20),
              suffixIcon: _search.text.isEmpty
                  ? null
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: t('全文搜索已缓存邮件', 'Full-text search'),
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
                            setState(() => _fullTextResults = null);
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
