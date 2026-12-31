part of 'mail_shell.dart';

extension _MailShellList on _MailShellState {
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
              (map[_MailShellState.normalizeThreadKey(msg)] ??= []).add(msg);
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
                      : () => _update(() {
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
                  onPressed: () => _update(() {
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
                                  _update(() {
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
                    controller: _listScroll,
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
                            _update(() => _hoveredMessageId = m.id);
                          }
                        },
                        onExit: (_) {
                          if (_hoveredMessageId == m.id) {
                            _update(() => _hoveredMessageId = null);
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
                                _update(() {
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

}
