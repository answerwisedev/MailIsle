part of 'mail_shell.dart';

extension _MailShellSearch on _MailShellState {
  void _resetSearch() {
    _update(() {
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
    _update(() {
      _unreadOnly = false;
      _starredOnly = false;
      _attachmentsOnly = false;
      _snoozedOnly = false;
      _triageFilter = null;
    });
    state.setFilter('');
  }

  void _insertSearchOperator(
    AppState state,
    String token, {
    required bool runImmediately,
  }) {
    final current = _search.text.trim();
    final next = current.isEmpty ? token : '$current $token';
    _search.text = next;
    _search.selection = TextSelection.collapsed(offset: next.length);
    state.setFilter(next);
    if (runImmediately) {
      unawaited(_runFullTextSearch(state, refresh: true));
    } else {
      _searchFocus.requestFocus();
    }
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
            _update(() => _triageFilter = enabled ? 'PEOPLE' : null),
      ),
      ChoiceChip(
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: chipPadding,
        labelPadding: chipLabelPadding,
        label: Text(t('通知', 'Updates'), style: const TextStyle(fontSize: 12)),
        selected: _triageFilter == 'NOTIFICATIONS',
        onSelected: (enabled) => _update(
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
          _update(() {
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
        onSelected: (enabled) => _update(() => _starredOnly = enabled),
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
          _update(() => _attachmentsOnly = enabled);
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
        onSelected: (enabled) => _update(() => _threadMode = enabled),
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
          onSelected: (enabled) => _update(() => _snoozedOnly = enabled),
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
        onPressed: () => _update(() {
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
                _update(() {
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
                '筛选或回车全文搜索（支持 from:、filename:、newer_than:7d、-排除）',
                'Filter or Enter to search (from:, filename:, newer_than:7d, -exclude)',
              ),
              prefixIcon: const Icon(Icons.search, size: 20),
              suffixIcon: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PopupMenuButton<String>(
                    tooltip: t('高级搜索语法快捷插入', 'Insert search operator'),
                    icon: const Icon(Icons.filter_list_rounded, size: 18),
                    onSelected: (value) {
                      final isPrefix = value.endsWith(':');
                      _insertSearchOperator(
                        state,
                        value,
                        runImmediately: !isPrefix,
                      );
                    },
                    itemBuilder: (_) => [
                      PopupMenuItem(
                        value: 'newer_than:7d',
                        child: Text(t('近 7 天 (newer_than:7d)', 'Last 7 days (newer_than:7d)')),
                      ),
                      PopupMenuItem(
                        value: 'newer_than:30d',
                        child: Text(t('近 30 天 (newer_than:30d)', 'Last 30 days (newer_than:30d)')),
                      ),
                      PopupMenuItem(
                        value: 'filename:pdf',
                        child: Text(t('含 PDF 附件 (filename:pdf)', 'PDF attachment (filename:pdf)')),
                      ),
                      PopupMenuItem(
                        value: 'in:anywhere',
                        child: Text(t('搜索全部文件夹 (in:anywhere)', 'Search all folders (in:anywhere)')),
                      ),
                      const PopupMenuDivider(),
                      PopupMenuItem(
                        value: 'from:',
                        child: Text(t('指定发件人 (from:)', 'From sender (from:)')),
                      ),
                      PopupMenuItem(
                        value: '-from:',
                        child: Text(t('排除发件人 (-from:)', 'Exclude sender (-from:)')),
                      ),
                      PopupMenuItem(
                        value: 'filename:',
                        child: Text(t('按附件名 (filename:)', 'Attachment name (filename:)')),
                      ),
                      PopupMenuItem(
                        value: 'after:',
                        child: Text(t('晚于日期 (after:YYYY-MM-DD)', 'After date (after:YYYY-MM-DD)')),
                      ),
                    ],
                  ),
                  if (_search.text.isNotEmpty) ...[
                    IconButton(
                      tooltip: t(
                        '全文搜索已缓存邮件，支持 from:、filename:、newer_than:7d、after:、in:anywhere',
                        'Full-text search with from:, filename:, newer_than:7d, after:, in:anywhere',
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
                      tooltip: t('保存为智能视图', 'Save as Smart View'),
                      onPressed: () => unawaited(_promptSaveSmartView(state)),
                      icon: const Icon(Icons.bookmark_add_outlined, size: 18),
                    ),
                    IconButton(
                      tooltip: t('清空邮件筛选文字', 'Clear search'),
                      onPressed: () {
                        _update(() {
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
