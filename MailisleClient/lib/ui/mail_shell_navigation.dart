part of 'mail_shell.dart';

extension _MailShellNavigation on _MailShellState {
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
              const Spacer(),
              IconButton(
                tooltip: trCode(
                  state.localeCode,
                  '命令面板 (⌘/Ctrl+K)',
                  'Command Palette (⌘/Ctrl+K)',
                ),
                visualDensity: VisualDensity.compact,
                onPressed: () {
                  if (drawer) Navigator.pop(context);
                  _openCommandPalette(state);
                },
                icon: const Icon(Icons.terminal_rounded, size: 18),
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
          child: Column(
            children: [
              GestureDetector(
                onSecondaryTapDown: (details) => unawaited(
                  _showUnifiedInboxContextMenu(
                    state,
                    details.globalPosition,
                    drawer: drawer,
                  ),
                ),
                child: ListTile(
                  selected:
                      state.selectedAccountId == null &&
                      !_starredOnly &&
                      _search.text.trim().toLowerCase() != 'in:sent',
                  selectedTileColor: selectedTileBg(context),
                  selectedColor: accentColor(context),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  leading: const Icon(Icons.all_inbox_outlined, size: 21),
                  title: Text(
                    trCode(state.localeCode, '统一收件箱', 'Unified Inbox'),
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  trailing: _unreadBadge(
                    context,
                    null,
                    selected:
                        state.selectedAccountId == null &&
                        !_starredOnly &&
                        _search.text.trim().toLowerCase() != 'in:sent',
                  ),
                  onTap: () {
                    _clearFilters(state);
                    state.selectMailbox(null);
                    if (_shouldQueryUnread(state)) {
                      unawaited(_loadUnreadInbox(state));
                    }
                    if (drawer) Navigator.pop(context);
                  },
                ),
              ),
              if (state.accounts.isNotEmpty) ...[
                ListTile(
                  dense: true,
                  selected: state.selectedAccountId == null && _starredOnly,
                  selectedTileColor: selectedTileBg(context),
                  selectedColor: accentColor(context),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  leading: const Icon(Icons.star_outline_rounded, size: 19),
                  title: Text(
                    trCode(state.localeCode, '星标邮件', 'Starred'),
                    style: const TextStyle(fontSize: 13),
                  ),
                  onTap: () => _openUnifiedStarred(state, drawer: drawer),
                ),
                ListTile(
                  dense: true,
                  selected:
                      state.selectedAccountId == null &&
                      _search.text.trim().toLowerCase() == 'in:sent',
                  selectedTileColor: selectedTileBg(context),
                  selectedColor: accentColor(context),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  leading: const Icon(Icons.send_outlined, size: 18),
                  title: Text(
                    trCode(state.localeCode, '已发送', 'Sent'),
                    style: const TextStyle(fontSize: 13),
                  ),
                  onTap: () => _openUnifiedSent(state, drawer: drawer),
                ),
              ],
            ],
          ),
        ),
        if (state.savedSearches.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(26, 14, 18, 6),
            child: Text(
              trCode(state.localeCode, '智能视图', 'SMART VIEWS'),
              style: const TextStyle(
                fontSize: 11,
                color: muted,
                letterSpacing: 1,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Column(
              children: [
                for (final sv in state.savedSearches)
                  ListTile(
                    dense: true,
                    selected:
                        _fullTextResults != null &&
                        _search.text.trim() == sv.query,
                    selectedTileColor: selectedTileBg(context),
                    selectedColor: accentColor(context),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    leading: const Icon(Icons.bookmark_outline_rounded, size: 18),
                    title: Text(
                      sv.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13),
                    ),
                    trailing: IconButton(
                      tooltip: trCode(state.localeCode, '删除智能视图', 'Delete smart view'),
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                      padding: EdgeInsets.zero,
                      icon: const Icon(Icons.close, size: 14),
                      onPressed: () => unawaited(_deleteSmartView(state, sv)),
                    ),
                    onTap: () => _openSmartView(state, sv.query, drawer: drawer),
                  ),
              ],
            ),
          ),
        ],
        Padding(
          padding: const EdgeInsets.fromLTRB(26, 20, 18, 10),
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
                (a) => GestureDetector(
                  onSecondaryTapDown: (details) => unawaited(
                    _showMailboxContextMenu(
                      state,
                      a,
                      details.globalPosition,
                      drawer: drawer,
                    ),
                  ),
                  child: ListTile(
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
              ),
              if (state.selectedAccountId != null)
                ...state.folders
                    .where((f) => f['path'] != 'INBOX')
                    .map(
                      (f) => GestureDetector(
                        onSecondaryTapDown: (details) => unawaited(
                          _showFolderContextMenu(
                            state,
                            state.selectedAccountId!,
                            f,
                            details.globalPosition,
                            drawer: drawer,
                          ),
                        ),
                        child: ListTile(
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
                  trCode(state.localeCode, '草稿箱', 'Drafts'),
                  style: const TextStyle(fontSize: 13, color: muted),
                ),
                onTap: () {
                  if (drawer) Navigator.pop(context);
                  unawaited(_openDraftsPicker());
                },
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
                onTap: () {
                  if (drawer) Navigator.pop(context);
                  unawaited(
                    showAttachmentsHubDialog(
                      context,
                      onOpenMessage: (id) => _openById(state, id),
                    ),
                  );
                },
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
                onTap: () {
                  if (drawer) Navigator.pop(context);
                  unawaited(
                    showSubscriptionsHubDialog(
                      context,
                      onOpenMessage: (id) => _openById(state, id),
                    ),
                  );
                },
              ),
              ListTile(
                leading: const Icon(
                  Icons.auto_awesome_outlined,
                  size: 19,
                  color: muted,
                ),
                title: Text(
                  trCode(state.localeCode, '标签 / 规则 / 模板', 'Labels & Rules'),
                  style: const TextStyle(fontSize: 13, color: muted),
                ),
                onTap: () {
                  if (drawer) Navigator.pop(context);
                  unawaited(showProductivityTools(context));
                },
              ),
              ListTile(
                leading: const Icon(
                  Icons.hub_outlined,
                  size: 19,
                  color: muted,
                ),
                title: Text(
                  trCode(state.localeCode, 'AI / MCP 接入', 'AI / MCP Access'),
                  style: const TextStyle(fontSize: 13, color: muted),
                ),
                onTap: () {
                  if (drawer) Navigator.pop(context);
                  unawaited(showMcpTokensDialog(context));
                },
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
    _update(() => _markingAllRead = true);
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
      if (mounted) _update(() => _markingAllRead = false);
    }
  }

  Future<void> _showUnifiedInboxContextMenu(
    AppState state,
    Offset globalPosition, {
    bool drawer = false,
  }) async {
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        globalPosition.dx,
        globalPosition.dy,
        globalPosition.dx + 1,
        globalPosition.dy + 1,
      ),
      items: [
        PopupMenuItem(
          value: 'markAllRead',
          enabled: state.accounts.isNotEmpty && !_markingAllRead,
          child: Row(
            children: [
              const Icon(Icons.done_all_rounded, size: 18),
              const SizedBox(width: 10),
              Text(t('一键全部已读', 'Mark all as read')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'refresh',
          child: Row(
            children: [
              const Icon(Icons.refresh_rounded, size: 18),
              const SizedBox(width: 10),
              Text(t('刷新收件箱', 'Refresh inbox')),
            ],
          ),
        ),
      ],
    );
    if (!mounted || action == null) return;
    if (drawer) Navigator.pop(context);
    if (action == 'markAllRead') {
      await _markScopedAllRead(
        state,
        accountId: null,
        scopeName: t('统一收件箱', 'Unified Inbox'),
      );
    } else if (action == 'refresh') {
      _clearFilters(state);
      if (state.selectedAccountId != null || state.folder != 'INBOX') {
        state.selectMailbox(null);
      } else {
        unawaited(state.loadInbox().catchError((_) {}));
      }
    }
  }

  Future<void> _showMailboxContextMenu(
    AppState state,
    MailAccount account,
    Offset globalPosition, {
    bool drawer = false,
  }) async {
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        globalPosition.dx,
        globalPosition.dy,
        globalPosition.dx + 1,
        globalPosition.dy + 1,
      ),
      items: [
        PopupMenuItem(
          value: 'markAllRead',
          enabled: !_markingAllRead,
          child: Row(
            children: [
              const Icon(Icons.done_all_rounded, size: 18),
              const SizedBox(width: 10),
              Text(t('此邮箱一键已读', 'Mark mailbox as read')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'newFolder',
          child: Row(
            children: [
              const Icon(Icons.create_new_folder_outlined, size: 18),
              const SizedBox(width: 10),
              Text(t('新建文件夹…', 'New folder…')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'refresh',
          child: Row(
            children: [
              const Icon(Icons.refresh_rounded, size: 18),
              const SizedBox(width: 10),
              Text(t('刷新此邮箱', 'Refresh mailbox')),
            ],
          ),
        ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: 'edit',
          child: Row(
            children: [
              const Icon(Icons.settings_outlined, size: 18),
              const SizedBox(width: 10),
              Text(t('编辑邮箱设置…', 'Mailbox settings…')),
            ],
          ),
        ),
      ],
    );
    if (!mounted || action == null) return;
    if (drawer) Navigator.pop(context);
    switch (action) {
      case 'markAllRead':
        await _markScopedAllRead(
          state,
          accountId: account.id,
          scopeName: account.name,
        );
      case 'newFolder':
        await _createFolder(state, account.id);
      case 'refresh':
        _resetSearch();
        if (state.selectedAccountId != account.id || state.folder != 'INBOX') {
          state.selectMailbox(account.id);
        } else {
          unawaited(state.loadInbox().catchError((_) {}));
        }
      case 'edit':
        await showAccountDialog(context, account: account);
    }
  }

  Future<void> _showFolderContextMenu(
    AppState state,
    String accountId,
    Json folder,
    Offset globalPosition, {
    bool drawer = false,
  }) async {
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final folderPath = (folder['path'] as String?) ?? '';
    final folderName = (folder['name'] as String?) ?? folderPath;
    final inTrash = folder['inTrash'] == true;
    final role = (folder['role'] as String?)?.trim();
    final canDeleteFolder =
        folderPath.isNotEmpty &&
        folderPath.toUpperCase() != 'INBOX' &&
        !inTrash &&
        (role == null || role.isEmpty);

    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        globalPosition.dx,
        globalPosition.dy,
        globalPosition.dx + 1,
        globalPosition.dy + 1,
      ),
      items: [
        PopupMenuItem(
          value: 'markFolderRead',
          enabled: !_markingAllRead,
          child: Row(
            children: [
              const Icon(Icons.done_all_rounded, size: 18),
              const SizedBox(width: 10),
              Text(t('此文件夹一键已读', 'Mark folder as read')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'refresh',
          child: Row(
            children: [
              const Icon(Icons.refresh_rounded, size: 18),
              const SizedBox(width: 10),
              Text(t('刷新此文件夹', 'Refresh folder')),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'newFolder',
          child: Row(
            children: [
              const Icon(Icons.create_new_folder_outlined, size: 18),
              const SizedBox(width: 10),
              Text(t('新建文件夹…', 'New folder…')),
            ],
          ),
        ),
        if (inTrash) ...[
          const PopupMenuDivider(),
          PopupMenuItem(
            value: 'emptyTrash',
            enabled: !_batchBusy,
            child: Row(
              children: [
                const Icon(
                  Icons.delete_sweep_outlined,
                  size: 18,
                  color: Color(0xFFB3261E),
                ),
                const SizedBox(width: 10),
                Text(
                  t('清空垃圾箱…', 'Empty Trash…'),
                  style: const TextStyle(color: Color(0xFFB3261E)),
                ),
              ],
            ),
          ),
        ],
        if (canDeleteFolder) ...[
          const PopupMenuDivider(),
          PopupMenuItem(
            value: 'deleteFolder',
            child: Row(
              children: [
                const Icon(
                  Icons.delete_outline,
                  size: 18,
                  color: Color(0xFFB3261E),
                ),
                const SizedBox(width: 10),
                Text(
                  t('删除文件夹…', 'Delete folder…'),
                  style: const TextStyle(color: Color(0xFFB3261E)),
                ),
              ],
            ),
          ),
        ],
      ],
    );
    if (!mounted || action == null) return;
    if (drawer) Navigator.pop(context);
    switch (action) {
      case 'markFolderRead':
        if (state.selectedAccountId != accountId ||
            state.folder != folderPath) {
          _resetSearch();
          state.selectMailbox(accountId, folderPath);
          await state.loadInbox().catchError((_) {});
          if (!mounted) return;
        }
        await _markAllInboxRead(state);
      case 'refresh':
        _resetSearch();
        if (state.selectedAccountId != accountId ||
            state.folder != folderPath) {
          state.selectMailbox(accountId, folderPath);
        } else {
          unawaited(state.loadInbox().catchError((_) {}));
        }
      case 'newFolder':
        await _createFolder(state, accountId);
      case 'emptyTrash':
        if (state.selectedAccountId != accountId ||
            state.folder != folderPath) {
          _resetSearch();
          state.selectMailbox(accountId, folderPath);
        }
        await _emptyTrash(state);
      case 'deleteFolder':
        await _deleteFolder(state, accountId, folderPath, folderName);
    }
  }

  Future<void> _markScopedAllRead(
    AppState state, {
    required String? accountId,
    required String scopeName,
  }) async {
    if (_markingAllRead) return;
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final unreadTargets = state.messages
        .where((m) => m.unread && (accountId == null || m.accountId == accountId))
        .toList();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(t('全部标为已读？', 'Mark all as read?')),
        content: Text(
          unreadTargets.isNotEmpty
              ? t(
                  '将「$scopeName」中当前 ${unreadTargets.length} 封未读邮件（及收件箱未读会话）一键标为已读。',
                  'Mark ${unreadTargets.length} unread message(s) in "$scopeName" as read.',
                )
              : t(
                  '将「$scopeName」中全部未读邮件一键标为已读。',
                  'Mark all unread messages in "$scopeName" as read.',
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
    _update(() => _markingAllRead = true);
    try {
      var marked = 0;
      var hasFailures = false;
      if (unreadTargets.isNotEmpty &&
          (accountId == null || state.selectedAccountId == accountId)) {
        final res = await state.markInboxAllRead(unreadTargets);
        marked = res.marked;
        hasFailures = res.hasFailures;
      } else {
        final res = await state.markAllRead(accountId);
        marked = res.marked;
        hasFailures = res.hasFailures;
        if (mounted &&
            (accountId == null || state.selectedAccountId == accountId)) {
          await state.loadInbox().catchError((_) {});
        }
      }
      if (!mounted) return;
      _handleDesktopNotifications(state);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            hasFailures
                ? t(
                    '已将 $marked 封邮件标为已读（部分邮箱同步有警告）',
                    'Marked $marked message(s) as read (some mailboxes reported warnings)',
                  )
                : marked > 0
                ? t('已将 $marked 封邮件标为已读', 'Marked $marked message(s) as read')
                : t('所有邮件均已为已读状态', 'All messages are already read'),
          ),
        ),
      );
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) _update(() => _markingAllRead = false);
    }
  }

  Future<void> _deleteFolder(
    AppState state,
    String accountId,
    String path,
    String name,
  ) async {
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(t('删除文件夹？', 'Delete folder?')),
        content: Text(
          t(
            '确认删除自定义文件夹「$name」？部分邮件服务商仅允许删除空文件夹。',
            'Delete custom folder "$name"? Some providers only allow deleting empty folders.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(t('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(t('删除', 'Delete')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await state.deleteFolder(accountId, path);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(t('已删除文件夹「$name」', 'Deleted folder "$name"')),
          ),
        );
      }
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _createFolder(AppState state, String accountId) async {
    final lc = state.localeCode;
    var input = '';
    final name = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(trCode(lc, '新建文件夹', 'New Folder')),
        content: TextField(
          autofocus: true,
          onChanged: (v) => input = v,
          onSubmitted: (v) => Navigator.pop(dialogContext, v.trim()),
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
            onPressed: () => Navigator.pop(dialogContext, input.trim()),
            child: Text(trCode(lc, '创建', 'Create')),
          ),
        ],
      ),
    );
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

}
