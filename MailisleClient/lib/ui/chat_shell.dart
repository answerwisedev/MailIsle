import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../draft_sync.dart';
import '../models.dart';
import 'account_dialog.dart';
import 'chat_widgets.dart';
import 'conversation_pane.dart';
import 'compose_dialog.dart';
import 'draft_list.dart';
import 'history_search.dart';
import 'mail_shell.dart';
import 'settings_dialog.dart';
import 'theme.dart';

class ChatShell extends StatefulWidget {
  const ChatShell({super.key, this.autoSync = true});
  final bool autoSync;
  @override
  State<ChatShell> createState() => _ChatShellState();
}

class _ChatShellState extends State<ChatShell> with WidgetsBindingObserver {
  final _search = TextEditingController();
  final _searchIndex = Expando<String>();
  final _rowIndices = Expando<Map<String, int>>();
  List<ChatConversation>? _filterSource;
  final _filters = <(String?, bool, String?, String), List<ChatConversation>>{};
  ChatConversation? _selected;
  ChatEntry? _focused;
  DraftSummary? _draft;
  Completer<bool>? _openingTimeline;
  int _paneRevision = 0;
  String? _accountFilter;
  String? _categoryFilter;
  bool _unreadOnly = false;
  bool _markingRead = false;
  bool _classicOpen = false;
  Timer? _timer;
  // Periodic sync catches what the two server-side monitoring paths miss.
  ({bool live, bool fastPolling}) _monitoring = (
    live: false,
    fastPolling: false,
  );
  int _watchGeneration = 0;
  Completer<void>? _watchAbort;
  Timer? _watchDelay, _snapshotRetry;
  Completer<void>? _watchPause;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scheduleAutoSync();
    _watchChanges();
    if (widget.autoSync) {
      unawaited(context.read<AppState>().registerMobilePush());
    }
  }

  /// Re-reads the lists whenever the server's change feed moves, so new mail
  /// and changes from other devices show without waiting for the timer.
  Future<void> _watchChanges() async {
    final generation = ++_watchGeneration;
    _stopWatching();
    final abort = _watchAbort = Completer<void>();
    bool current() {
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      return mounted &&
          widget.autoSync &&
          generation == _watchGeneration &&
          (lifecycle == null || lifecycle == AppLifecycleState.resumed);
    }

    final state = context.read<AppState>();
    int? revision;
    var failures = 0;
    var snapshotRequest = 0;
    var needsSnapshot = false;
    // Keep polling while an older refresh is pending. Multiple changes can share
    // its follow-up read, but a failed read still needs a fresh snapshot.
    Future<void> readSnapshot(int version) async {
      final request = ++snapshotRequest;
      _snapshotRetry?.cancel();
      needsSnapshot = true;
      bool active() => current() && request == snapshotRequest &&
          version == state.sessionVersion;
      try {
        await state.refreshChangedConversations(null);
        if (active()) needsSnapshot = false;
      } catch (_) {
        if (!active()) return;
        _snapshotRetry = Timer(const Duration(seconds: 5), () {
          if (active()) unawaited(readSnapshot(version));
        });
      }
    }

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
        _setMonitoring(live: change.live, fastPolling: change.fastPolling);
        // A new login starts from the revision its first answer reports.
        if (version != state.sessionVersion) {
          revision = null;
          continue;
        }
        if (revision != null && change.revision != revision) {
          // An in-flight list read needs a fresh base before further deltas can apply.
          if (needsSnapshot || !state.applyConversationChanges(change.delta)) {
            unawaited(readSnapshot(version));
          }
        } else if (revision != null &&
            DateTime.now().difference(asked) < const Duration(seconds: 2)) {
          // The server normally holds an unchanged poll; never spin on one.
          await _pause(const Duration(seconds: 5));
        }
        revision = change.revision;
      } catch (_) {
        if (!current()) break;
        _setMonitoring();
        failures++;
        await _pause(Duration(seconds: (5 * failures).clamp(5, 60)));
      }
    }
    if (generation == _watchGeneration) _setMonitoring();
  }

  void _setMonitoring({bool live = false, bool fastPolling = false}) {
    final next = (live: live, fastPolling: fastPolling);
    if (_monitoring == next) return;
    if (mounted) {
      setState(() => _monitoring = next);
    } else {
      _monitoring = next;
    }
    // Restart a pending periodic sync with the interval that now applies.
    final pending = _timer;
    if (pending != null) {
      pending.cancel();
      _timer = null;
      _scheduleAutoSync();
    }
  }

  /// A wait that [_stopWatching] cancels, so no timer outlives the shell.
  Future<void> _pause(Duration duration) {
    final done = _watchPause = Completer<void>();
    _watchDelay = Timer(duration, () {
      if (!done.isCompleted) done.complete();
    });
    return done.future;
  }

  void _stopWatching() {
    _snapshotRetry?.cancel();
    _snapshotRetry = null;
    final abort = _watchAbort, pause = _watchPause;
    _watchAbort = null;
    _watchPause = null;
    _watchDelay?.cancel();
    _watchDelay = null;
    if (abort != null && !abort.isCompleted) abort.complete();
    if (pause != null && !pause.isCompleted) pause.complete();
  }

  void _scheduleAutoSync({bool immediately = false}) {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (!mounted ||
        !widget.autoSync ||
        _timer != null ||
        (lifecycle != null && lifecycle != AppLifecycleState.resumed)) {
      return;
    }
    // Keep the current deadline through short interruptions. If it expires
    // in the background, schedule the next refresh on resume.
    final monitored = _monitoring.live || _monitoring.fastPolling;
    _timer = Timer(Duration(seconds: monitored ? 60 : 15), () {
      _timer = null;
      _scheduleAutoSync(immediately: true);
    });
    if (immediately) unawaited(context.read<AppState>().refresh());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _scheduleAutoSync(immediately: true);
      _watchChanges();
      if (widget.autoSync) {
        unawaited(context.read<AppState>().registerMobilePush());
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      // Release the waiting request while the app is in the background.
      _watchGeneration++;
      _stopWatching();
    }
  }

  @override
  void dispose() {
    final opening = _openingTimeline;
    if (opening != null && !opening.isCompleted) opening.complete(false);
    _timer?.cancel();
    _watchGeneration++;
    _stopWatching();
    WidgetsBinding.instance.removeObserver(this);
    _search.dispose();
    super.dispose();
  }

  void _open(
    ChatConversation c,
    bool wide, {
    ChatEntry? focused,
    DraftSummary? draft,
    Completer<bool>? openingTimeline,
  }) {
    if (wide) {
      final previous = _openingTimeline;
      if (previous != null && !previous.isCompleted) previous.complete(false);
      setState(() {
        _selected = c;
        _focused = focused;
        _draft = draft;
        _openingTimeline = openingTimeline;
        _paneRevision++;
      });
    } else {
      Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => Scaffold(
            body: SafeArea(
              child: ChatPane(
                conversation: c,
                focused: focused,
                draft: draft,
                openingTimeline: openingTimeline,
                onBack: () => Navigator.pop(context),
              ),
            ),
          ),
        ),
      );
    }
  }

  Future<void> _openDraft(bool wide) async {
    final state = context.read<AppState>();
    final scope = state.scope;
    final draft = await showDraftList(context);
    if (!mounted ||
        draft == null ||
        !state.authenticated ||
        state.scope != scope) {
      return;
    }
    final email = draft.contactEmail, account = state.account(draft.accountId);
    if (account == null) return;
    if (email == null) {
      await showCompose(context, draft: draft);
      return;
    }
    final id = sha256.convert(utf8.encode('contact|$email')).toString();
    final existing = state.conversation(id);
    _open(
      ChatConversation(
        id: id,
        accountId: account.id,
        accountName: account.name,
        accountEmail: account.email,
        participants: existing?.participants ?? [SenderIdentity(email, '')],
        title: existing?.title ?? email,
        lastSubject: existing?.lastSubject ?? draft.subject,
        lastAt: existing?.lastAt ?? draft.updatedAt,
        accountIds: [...?existing?.accountIds, account.id],
        legacyConversationIds: existing?.legacyConversationIds ?? {},
      ),
      wide,
      draft: draft,
    );
  }

  Future<void> _searchHistory(bool wide) async {
    final state = context.read<AppState>();
    final scope = state.scope;
    final result = await Navigator.push<ChatEntry>(
      context,
      MaterialPageRoute(
        builder: (_) => HistorySearchScreen(
          keyword: _search.text,
          accountId: _accountFilter,
        ),
      ),
    );
    if (!mounted ||
        result == null ||
        !state.authenticated ||
        state.scope != scope) {
      return;
    }
    final account = state.account(result.summary.accountId);
    final person = result.participants.firstOrNull;
    if (account == null || person == null) return;
    final existing = state.conversations
        .where((c) => c.id == result.conversationId)
        .firstOrNull;
    _open(
      existing != null
          ? existing.withSendingAccount(account)
          : ChatConversation(
              id: result.conversationId,
              accountId: account.id,
              accountName: account.name,
              accountEmail: account.email,
              participants: [person],
              title: person.name.isEmpty ? person.email : person.name,
              lastSubject: result.summary.subject,
              lastAt: result.summary.receivedAt,
            ),
      wide,
      focused: state.withCachedHistoryBody(result),
    );
  }

  Future<void> _markAllRead(String? accountId) async {
    if (_markingRead) return;
    setState(() => _markingRead = true);
    try {
      final result = await context.read<AppState>().markAllRead(accountId);
      if (!mounted) return;
      final message = switch (result) {
        (:final marked, :final remaining, hasFailures: _) when remaining > 0 =>
          trLocale(
            '已标记 $marked 封，$remaining 封未能更新',
            'Marked $marked; $remaining failed to update',
          ),
        (:final marked, remaining: _, hasFailures: true) => trLocale(
          '已标记 $marked 封，部分邮箱未能更新',
          'Marked $marked; some mailboxes failed to update',
        ),
        (marked: 0, remaining: _, hasFailures: false) => trLocale(
          '当前邮箱没有待标记的未读邮件',
          'No unread messages to mark in this mailbox',
        ),
        (:final marked, remaining: _, hasFailures: false) => trLocale(
          '已将 $marked 封邮件标为已读',
          'Marked $marked message(s) as read',
        ),
      };
      showError(context, message);
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _markingRead = false);
    }
  }

  Future<void> _new(bool wide) async {
    if (context.read<AppState>().accounts.isEmpty) {
      await showAccountDialog(context);
      return;
    }
    final result = await showDialog<ChatConversation>(
      context: context,
      builder: (_) => const _NewChatDialog(),
    );
    if (result != null && mounted) _open(result, wide);
  }

  void _classic() {
    if (_classicOpen) return;
    _classicOpen = true;
    final state = context.read<AppState>();
    final version = state.sessionVersion;
    var closed = false;
    void closeReads() {
      if (closed) return;
      closed = true;
      if (mounted && state.sessionVersion == version) state.closeMailView();
    }

    final accountId = state.selectedAccountId;
    unawaited(
      accountId != null && state.folders.isEmpty
          ? state.selectMailbox(accountId, state.folder)
          : state.loadInbox(showCached: true),
    );
    final route = MaterialPageRoute<void>(
      builder: (_) => Scaffold(
        appBar: AppBar(title: Text(trLocale('邮件视图', 'Mail View'))),
        body: const MailShell(),
      ),
    );
    unawaited(Navigator.push(context, route).whenComplete(closeReads));
    unawaited(
      route.completed.whenComplete(() {
        _classicOpen = false;
        closeReads();
      }),
    );
  }

  List<ChatConversation> _filterConversations(
    List<ChatConversation> conversations,
    String? accountId,
    String keyword,
  ) {
    // AppState replaces the list when a new conversation snapshot arrives.
    if (!identical(_filterSource, conversations)) {
      _filterSource = conversations;
      _filters.clear();
    }
    if (accountId == null &&
        !_unreadOnly &&
        _categoryFilter == null &&
        keyword.isEmpty &&
        !conversations.any((c) => c.archived)) {
      return conversations;
    }
    final key = (accountId, _unreadOnly, _categoryFilter, keyword);
    final cached = _filters.remove(key);
    if (cached != null) {
      _filters[key] = cached;
      return cached;
    }
    var candidates = conversations;
    for (final entry in _filters.entries) {
      final (account, unreadOnly, category, term) = entry.key;
      // A broader mailbox or read filter can still cover the current search.
      if ((account == null || account == accountId) &&
          (!unreadOnly || _unreadOnly) &&
          (category == _categoryFilter ||
              (category == null && _categoryFilter != 'ARCHIVED')) &&
          keyword.contains(term) &&
          entry.value.length <= candidates.length) {
        candidates = entry.value;
      }
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final matches = candidates.where((conversation) {
      if ((accountId != null && !conversation.includesAccount(accountId)) ||
          (_unreadOnly && conversation.unreadForAccount(accountId) <= 0)) {
        return false;
      }
      final isSnoozed =
          conversation.snoozedUntil != null && conversation.snoozedUntil! > now;
      final isMuted = conversation.muted;
      if (_categoryFilter == 'ARCHIVED') {
        if (!conversation.archived) return false;
      } else if (conversation.archived) {
        return false;
      } else if (_categoryFilter == 'SNOOZED') {
        if (!isSnoozed) return false;
      } else if (_categoryFilter == 'MUTED') {
        if (!isMuted) return false;
      } else {
        if (isSnoozed || isMuted) return false;
        if (_categoryFilter != null &&
            conversation.category != _categoryFilter) {
          return false;
        }
      }
      if (keyword.isEmpty) return true;
      final text = _searchIndex[conversation] ??=
          '${conversation.title} ${conversation.lastSubject} '
                  '${conversation.participants.map((person) => person.email).join(' ')}'
              .toLowerCase();
      return text.contains(keyword);
    }).toList();
    _filters[key] = matches;
    if (_filters.length > 3) _filters.remove(_filters.keys.first);
    return matches;
  }

  @override
  Widget build(BuildContext context) {
    final view = context.select(
      (AppState state) => (
        accounts: state.accounts,
        conversations: state.visibleConversations,
        error: state.error,
        warnings: state.mailboxWarnings,
        offline: state.offline,
      ),
    );
    final state = context.read<AppState>();
    if (view.accounts.isNotEmpty) preloadMailFont();
    final width = MediaQuery.sizeOf(context).width;
    final wide = width >= 800;
    final accountFilter = view.accounts.any((a) => a.id == _accountFilter)
        ? _accountFilter
        : null;
    final opened = _selected;
    var selected = opened == null
        ? null
        : state.conversation(opened.id) ?? opened;
    if (selected != null &&
        !selected.accountIds.any((id) => state.account(id) != null)) {
      selected = null;
    }
    final sending = opened == null ? null : state.account(opened.accountId);
    if (selected != null && sending != null) {
      selected = selected.withSendingAccount(sending);
    }
    final keyword = _search.text.trim().toLowerCase();
    final visible = _filterConversations(
      view.conversations,
      accountFilter,
      keyword,
    );
    final canMarkRead =
        !view.offline &&
        keyword.isEmpty &&
        visible.any((item) => item.unreadForAccount(_accountFilter) > 0);
    final list = ColoredBox(
      color: surfaceBg(context),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(22, 24, 10, 16),
            child: Row(
              children: [
                const BrandMark(size: 36),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        trLocale('信屿', 'MailIsle'),
                        style: const TextStyle(
                          fontSize: 21,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      Text(
                        trLocale('用邮件，聊起来', 'Chat through email'),
                        style: const TextStyle(fontSize: 11, color: muted),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  onPressed: _classic,
                  tooltip: trLocale('邮件视图', 'Mail View'),
                  icon: const Icon(Icons.mail_outline_rounded, size: 21),
                ),
                IconButton(
                  onPressed: () => showSettings(context),
                  tooltip: trLocale('邮箱设置', 'Mailbox settings'),
                  icon: const Icon(Icons.tune_rounded, size: 21),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _search,
                    onChanged: (_) => setState(() {}),
                    textInputAction: TextInputAction.search,
                    onSubmitted: (_) => _searchHistory(wide),
                    decoration: InputDecoration(
                      suffixIcon: _search.text.isEmpty
                          ? null
                          : IconButton(
                              tooltip: trLocale('清空搜索', 'Clear search'),
                              onPressed: () => setState(_search.clear),
                              icon: const Icon(Icons.close, size: 18),
                            ),
                      hintText: trLocale('搜索联系人或邮件主题', 'Search contacts or subjects'),
                      prefixIcon: const Icon(Icons.search, size: 20),
                      isDense: true,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: trLocale('搜索历史邮件', 'Search mail history'),
                  onPressed: view.accounts.isEmpty
                      ? null
                      : () => _searchHistory(wide),
                  icon: const Icon(Icons.manage_search),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: Row(
              children: [
                Expanded(
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: accountFilter ?? '',
                      isExpanded: true,
                      isDense: true,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurface,
                      ),
                      borderRadius: BorderRadius.circular(12),
                      items: [
                        DropdownMenuItem(
                          value: '',
                          child: Text(trLocale('全部邮箱', 'All Mailboxes')),
                        ),
                        ...view.accounts.map(
                          (a) => DropdownMenuItem(
                            value: a.id,
                            child: Text(
                              a.email,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                      ],
                      onChanged: (v) =>
                          setState(() => _accountFilter = v == '' ? null : v),
                    ),
                  ),
                ),
                TextButton.icon(
                  onPressed: canMarkRead && !_markingRead
                      ? () => _markAllRead(accountFilter)
                      : null,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    textStyle: const TextStyle(fontSize: 12),
                  ),
                  label: Text(
                    _markingRead
                        ? trLocale('标记中', 'Marking...')
                        : trLocale('全部标为已读', 'Mark All Read'),
                  ),
                  icon: _markingRead
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.done_all_rounded, size: 18),
                ),
                IconButton(
                  onPressed: () => showAccountDialog(context),
                  tooltip: trLocale('连接邮箱', 'Add Mailbox'),
                  icon: const Icon(Icons.add, size: 19),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
            child: Row(
              children: [
                for (final unread in [false, true])
                  TextButton(
                    onPressed: () => setState(() => _unreadOnly = unread),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(48, 34),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      foregroundColor: _unreadOnly == unread
                          ? accentColor(context)
                          : muted,
                      backgroundColor: _unreadOnly == unread
                          ? selectedTileBg(context)
                          : null,
                    ),
                    child: Text(
                      unread ? trLocale('未读', 'Unread') : trLocale('全部', 'All'),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: _unreadOnly == unread
                            ? FontWeight.w700
                            : FontWeight.w400,
                      ),
                    ),
                  ),
                const Spacer(),
                IconButton(
                  onPressed: () => _openDraft(wide),
                  tooltip: trLocale('同步草稿', 'Synced drafts'),
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.drafts_outlined, size: 19),
                ),
                Selector<AppState, bool>(
                  selector: (_, state) => state.showsSyncProgress,
                  builder: (_, syncing, _) => IconButton(
                    // During a silent background sync this joins it and shows its progress.
                    onPressed: syncing
                        ? null
                        : () => state.refresh(watched: true),
                    tooltip: trLocale('同步邮件', 'Sync mail'),
                    icon: const Icon(Icons.sync, size: 19),
                  ),
                ),
                IconButton(
                  onPressed: () => _new(wide),
                  tooltip: trLocale('新建对话', 'New conversation'),
                  icon: const Icon(Icons.edit_square, size: 19),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final item in [
                    (label: trLocale('人际对话', 'People'), value: 'PEOPLE'),
                    (label: trLocale('系统通知', 'Notifications'), value: 'NOTIFICATIONS'),
                    (label: trLocale('稍后处理', 'Snoozed'), value: 'SNOOZED'),
                    (label: trLocale('已静音', 'Muted'), value: 'MUTED'),
                    (label: trLocale('已归档', 'Archived'), value: 'ARCHIVED'),
                  ]) ...[
                    ChoiceChip(
                      label: Text(
                        item.label,
                        style: const TextStyle(fontSize: 11),
                      ),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      selected: _categoryFilter == item.value,
                      onSelected: (selected) => setState(
                        () => _categoryFilter = selected ? item.value : null,
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                ],
              ),
            ),
          ),
          Selector<AppState, bool>(
            selector: (_, state) => state.showsSyncProgress,
            builder: (_, syncing, _) => syncing
                ? const LinearProgressIndicator(minHeight: 2)
                : const Divider(),
          ),
          if (view.error != null || view.warnings.isNotEmpty)
            Container(
              width: double.infinity,
              color: warningBg(context),
              padding: const EdgeInsets.all(12),
              child: Text(
                view.error ?? view.warnings.join('\n'),
                style: const TextStyle(fontSize: 12, color: Color(0xFF805C25)),
              ),
            ),
          Expanded(
            child: view.accounts.isEmpty
                ? _Welcome(onConnect: () => showAccountDialog(context))
                : visible.isEmpty
                ? Selector<AppState, bool>(
                    selector: (_, state) =>
                        view.conversations.isEmpty && state.syncingChats,
                    builder: (_, syncing, _) => Center(
                      child: Padding(
                        padding: const EdgeInsets.all(32),
                        child: Text(
                          syncing
                              ? trLocale('正在同步对话…', 'Syncing conversations...')
                              : keyword.isEmpty
                              ? (_unreadOnly
                                    ? trLocale('暂时没有未读对话', 'No unread conversations')
                                    : trLocale(
                                        '这里还没有对话\n同步邮件，或开始一段新的往来。',
                                        'No conversations yet\nSync mail or start a new one.',
                                      ))
                              : trLocale('没有匹配的对话', 'No matching conversations'),
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: muted),
                        ),
                      ),
                    ),
                  )
                : ListView.builder(
                    itemCount: visible.length,
                    findChildIndexCallback: (key) {
                      if (key is! ValueKey<String>) return null;
                      final indices = _rowIndices[visible] ??= {
                        for (final (index, chat) in visible.indexed)
                          chat.id: index,
                      };
                      return indices[key.value];
                    },
                    itemBuilder: (context, index) {
                      final c = visible[index];
                      final unread = c.unreadForAccount(_accountFilter);
                      return InkWell(
                        key: ValueKey(c.id),
                        onTap: () {
                          if (wide &&
                              selected?.id == c.id &&
                              selected?.accountId == c.accountId &&
                              _focused == null &&
                              _draft == null) {
                            unawaited(state.markConversationRead(c));
                            return;
                          }
                          final timeline = unread > 0
                              ? Completer<bool>()
                              : null;
                          unawaited(
                            state.markConversationRead(
                              c,
                              afterTimeline: timeline?.future,
                            ),
                          );
                          _open(c, wide, openingTimeline: timeline);
                        },
                        child: Container(
                          color: selected?.id == c.id && wide
                              ? selectedTileBg(context)
                              : null,
                          padding: const EdgeInsets.fromLTRB(18, 13, 18, 13),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Stack(
                                clipBehavior: Clip.none,
                                children: [
                                  ChatAvatar(
                                    label: c.title,
                                    group: c.participants.length > 1,
                                  ),
                                  if (unread > 0)
                                    Positioned(
                                      right: -5,
                                      top: -5,
                                      child: UnreadBadge(count: unread),
                                    ),
                                ],
                              ),
                              const SizedBox(width: 13),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            c.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontWeight: unread > 0
                                                  ? FontWeight.w700
                                                  : FontWeight.w500,
                                            ),
                                          ),
                                        ),
                                        Text(
                                          conversationTime(c.lastAt),
                                          style: const TextStyle(
                                            fontSize: 10,
                                            color: muted,
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      '${c.lastOutgoing ? trLocale('我：', 'Me: ') : ''}${c.lastSubject}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 13,
                                        color: muted,
                                      ),
                                    ),
                                    if (accountFilter == null &&
                                        view.accounts.length > 1) ...[
                                      const SizedBox(height: 4),
                                      Text(
                                        c.contactEmail,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 10,
                                          color: muted,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
          const Divider(),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
            child: Row(
              children: [
                Icon(
                  view.offline ? Icons.cloud_off_outlined : Icons.lock_outline,
                  size: 13,
                  color: muted,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    view.offline
                        ? trLocale(
                            '服务暂不可用 · 显示缓存对话',
                            'Service unavailable · Showing cached conversations',
                          )
                        : _monitoring.live
                        ? trLocale(
                            '邮件连接 · 新邮件实时推送',
                            'Mail connected · Real-time push',
                          )
                        : _monitoring.fastPolling
                        ? trLocale(
                            '邮件连接 · 服务端快速检查新邮件',
                            'Mail connected · Fast server checks',
                          )
                        : trLocale(
                            '邮件连接 · 前台每 15 秒同步',
                            'Mail connected · Syncs every 15s in foreground',
                          ),
                    style: const TextStyle(fontSize: 10, color: muted),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    return Scaffold(
      floatingActionButton: !wide && view.accounts.isNotEmpty
          ? FloatingActionButton(
              onPressed: () => _new(false),
              tooltip: trLocale('新建对话', 'New conversation'),
              child: const Icon(Icons.add_comment_outlined),
            )
          : null,
      body: SafeArea(
        child: wide
            ? Row(
                children: [
                  SizedBox(width: width < 1100 ? 300 : 340, child: list),
                  const VerticalDivider(width: 1),
                  Expanded(
                    child:
                        selected == null ||
                            state.account(selected.accountId) == null
                        ? const _ChatEmpty()
                        : ChatPane(
                            key: ValueKey(
                              '${selected.id}:${selected.accountId}:$_paneRevision',
                            ),
                            conversation: selected,
                            focused: _focused,
                            draft: _draft,
                            openingTimeline: _openingTimeline,
                          ),
                  ),
                ],
              )
            : list,
      ),
    );
  }
}

class _Welcome extends StatelessWidget {
  const _Welcome({required this.onConnect});
  final VoidCallback onConnect;
  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.forum_outlined, size: 48, color: accent),
          const SizedBox(height: 22),
          Text(
            trLocale('欢迎来到你的信屿', 'Welcome to MailIsle'),
            style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 12),
          Text(
            trLocale(
              '连接现有邮箱，让每一封往来\n回到与人的对话中。',
              'Connect your mailbox and turn every email\ninto a conversation with people.',
            ),
            textAlign: TextAlign.center,
            style: const TextStyle(color: muted),
          ),
          const SizedBox(height: 24),
          FilledButton.icon(
            onPressed: onConnect,
            icon: const Icon(Icons.add),
            label: Text(trLocale('连接邮箱', 'Add Mailbox')),
          ),
        ],
      ),
    ),
  );
}

class _ChatEmpty extends StatelessWidget {
  const _ChatEmpty();
  @override
  Widget build(BuildContext context) => ColoredBox(
    color: chatCanvasBg(context),
    child: Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.all(28),
            decoration: BoxDecoration(
              color: surfaceBg(context).withValues(alpha: .75),
              borderRadius: BorderRadius.circular(28),
            ),
            child: Icon(
              Icons.chat_bubble_outline_rounded,
              size: 56,
              color: accentColor(context),
            ),
          ),
          const SizedBox(height: 26),
          Text(
            trLocale('从一封信，开始一段对话', 'Start a conversation from an email'),
            style: const TextStyle(fontSize: 25, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 12),
          Text(
            trLocale('选择左侧联系人，接着聊。', 'Select a contact on the left to continue.'),
            style: const TextStyle(color: muted),
          ),
          const SizedBox(height: 48),
          Text(
            trLocale('MAILISLE  /  邮件里的日常', 'MAILISLE  /  Everyday email'),
            style: const TextStyle(fontSize: 10, letterSpacing: 2, color: muted),
          ),
        ],
      ),
    ),
  );
}

class _NewChatDialog extends StatefulWidget {
  const _NewChatDialog();
  @override
  State<_NewChatDialog> createState() => _NewChatDialogState();
}

class _NewChatDialogState extends State<_NewChatDialog> {
  final _to = TextEditingController(), _subject = TextEditingController();
  String? _accountId, _error;
  @override
  void dispose() {
    _to.dispose();
    _subject.dispose();
    super.dispose();
  }

  void _open() {
    final state = context.read<AppState>();
    final email = _to.text.trim().toLowerCase();
    if (!RegExp(r'^[^\s@<>,，;；]+@[^\s@<>,，;；]+\.[^\s@<>,，;；]+$')
        .hasMatch(email)) {
      setState(
        () => _error = trLocale('请填写一位联系人的邮箱地址', 'Please enter a contact email address'),
      );
      return;
    }
    final a = state.account(_accountId ?? '') ?? state.accounts.first;
    final id = sha256.convert(utf8.encode('contact|$email')).toString();
    final existing = state.conversation(id);
    final peers = existing?.participants ?? [SenderIdentity(email, '')];
    Navigator.pop(
      context,
      ChatConversation(
        id: id,
        accountId: a.id,
        accountName: a.name,
        accountEmail: a.email,
        participants: peers,
        title: peers
            .map((p) => p.name.isEmpty ? p.email.substringBeforeAt : p.name)
            .join('、'),
        lastSubject: _subject.text.trim().isEmpty
            ? existing?.lastSubject ??
                  trLocale(
                    '与 ${peers.first.email.split('@').first} 的往来',
                    'Conversation with ${peers.first.email.split('@').first}',
                  )
            : _subject.text.trim(),
        lastAt: DateTime.now().millisecondsSinceEpoch,
        accountIds: existing?.accountIds ?? [a.id],
        legacyConversationIds: existing?.legacyConversationIds ?? {},
        unreadCount: existing?.unreadCount ?? 0,
        messageCount: existing?.messageCount ?? 0,
        draftTo: [email],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = context.read<AppState>();
    return AlertDialog(
      title: Text(trLocale('开始一段对话', 'Start a Conversation')),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<String>(
                initialValue: state.accounts.first.id,
                decoration: InputDecoration(
                  labelText: trLocale('使用邮箱', 'Send from'),
                ),
                items: state.accounts
                    .map(
                      (a) =>
                          DropdownMenuItem(value: a.id, child: Text(a.email)),
                    )
                    .toList(),
                onChanged: (v) => _accountId = v,
              ),
              const SizedBox(height: 14),
              TextField(
                controller: _to,
                keyboardType: TextInputType.emailAddress,
                decoration: InputDecoration(
                  labelText: trLocale('对方的邮箱地址', 'Recipient email'),
                  hintText: trLocale('一个邮箱就是一位联系人', 'One email address per contact'),
                ),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: _subject,
                decoration: InputDecoration(
                  labelText: trLocale('邮件主题（可选）', 'Subject (optional)'),
                ),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    _error!,
                    style: const TextStyle(color: Colors.red),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(trLocale('取消', 'Cancel')),
        ),
        FilledButton(
          onPressed: _open,
          child: Text(trLocale('开始对话', 'Start')),
        ),
      ],
    );
  }
}

extension on String {
  String get substringBeforeAt => split('@').first;
}
