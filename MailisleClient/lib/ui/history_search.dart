import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../locale.dart';
import '../mail_history.dart';
import '../models.dart';
import 'chat_widgets.dart';

enum _HistoryPage { first, earlier }

typedef _HistoryMatches = ({
  List<MailAccount> accounts,
  Set<String> accountIds,
  List<ChatEntry> entries,
  Map<String, int> indices,
});

class HistorySearchScreen extends StatefulWidget {
  const HistorySearchScreen({super.key, this.keyword = '', this.accountId});
  final String keyword;
  final String? accountId;

  @override
  State<HistorySearchScreen> createState() => _HistorySearchScreenState();
}

class _HistorySearchScreenState extends State<HistorySearchScreen> {
  late final _keyword = TextEditingController(text: widget.keyword);
  late String? _accountId = widget.accountId;
  DateTimeRange? _dates;
  bool _attachmentName = false;
  _HistoryPage? _loadingPage;
  bool get _loading => _loadingPage != null;
  MailHistory? _history;
  List<ChatEntry> _matches = const [];
  _HistoryMatches? _sortedMatches;
  final _resultTiles = <ChatEntry, ({String time, ListTile tile})>{};

  static int _compareEntries(ChatEntry a, ChatEntry b) {
    final time = b.summary.receivedAt.compareTo(a.summary.receivedAt);
    return time == 0 ? a.id.compareTo(b.id) : time;
  }

  int _insertionIndex(ChatEntry entry, int start) {
    var end = _matches.length;
    while (start < end) {
      final middle = start + (end - start) ~/ 2;
      if (_compareEntries(_matches[middle], entry) < 0) {
        start = middle + 1;
      } else {
        end = middle;
      }
    }
    return start;
  }

  void _mergePage(List<ChatEntry> entries) {
    if (entries.isEmpty) return;
    final incoming = {for (final entry in entries) entry.id: entry};
    final page = incoming.values.toList()..sort(_compareEntries);
    final cached = _sortedMatches;
    // The visible index can rule out duplicates when it covers every match.
    final allNew =
        cached != null &&
        cached.entries.length == _matches.length &&
        !incoming.keys.any(cached.indices.containsKey);
    if (allNew &&
        _matches.isNotEmpty &&
        _compareEntries(_matches.last, page.first) < 0) {
      _matches.addAll(page);
      _appendVisible(cached, page);
      return;
    }
    // Only merge the affected range when none of the old rows can be replaced.
    final start = allNew ? _insertionIndex(page.first, 0) : 0;
    final end = allNew ? _insertionIndex(page.last, start) : _matches.length;
    final merged = _matches.sublist(0, start);
    var next = 0;
    for (var index = start; index < end; index++) {
      final entry = _matches[index];
      if (!allNew && incoming.containsKey(entry.id)) continue;
      while (next < page.length && _compareEntries(page[next], entry) < 0) {
        merged.add(page[next++]);
      }
      merged.add(entry);
    }
    merged.addAll(page.skip(next));
    merged.addAll(_matches.getRange(end, _matches.length));
    _matches = merged;
    _sortedMatches = null;
  }

  void _appendVisible(_HistoryMatches visible, List<ChatEntry> entries) {
    for (final entry in entries) {
      if (!visible.accountIds.contains(entry.summary.accountId)) continue;
      visible.indices[entry.id] = visible.entries.length;
      visible.entries.add(entry);
    }
  }

  _HistoryMatches _visibleMatches(List<MailAccount> accounts) {
    final cached = _sortedMatches;
    if (cached != null && identical(cached.accounts, accounts)) {
      return cached;
    }
    final visible = (
      accounts: accounts,
      accountIds: accounts.map((account) => account.id).toSet(),
      entries: <ChatEntry>[],
      indices: <String, int>{},
    );
    _appendVisible(visible, _matches);
    return _sortedMatches = visible;
  }

  void _clearMatches() {
    _matches = const [];
    _sortedMatches = null;
    _resultTiles.clear();
  }

  void _changeCriteria(VoidCallback update) => setState(() {
    _history?.cancel();
    _history = null;
    _loadingPage = null;
    _clearMatches();
    update();
  });

  @override
  void dispose() {
    _history?.cancel();
    _keyword.dispose();
    super.dispose();
  }

  Future<void> _pickDates() async {
    final dates = await showDateRangePicker(
      context: context,
      firstDate: DateTime(1970, 1, 2),
      lastDate: DateTime.now(),
      initialDateRange: _dates,
    );
    if (dates != null && mounted) _changeCriteria(() => _dates = dates);
  }

  MailHistory? _retryableHistory(String? accountId) {
    final history = _history;
    return history != null &&
            history.errors.isNotEmpty &&
            accountId == _accountId &&
            history.criteria['keyword'] == _keyword.text.trim()
        ? history
        : null;
  }

  Future<void> _search() async {
    final keyword = _keyword.text.trim();
    if (keyword.isEmpty || _loading) return;
    final state = context.read<AppState>();
    final id = _accountId;
    final account = id == null ? null : state.account(id);
    if (_retryableHistory(account?.id) case final history?) {
      await _next(history, _HistoryPage.first, failedOnly: true);
      return;
    }
    final end = _dates?.end;
    final history = MailHistory(
      state,
      account == null ? state.accounts : [account],
      {
        'keyword': keyword,
        'attachmentName': _attachmentName,
        if (_dates case final dates?)
          'since': dates.start.millisecondsSinceEpoch,
        if (end != null)
          'before': DateTime(
            end.year,
            end.month,
            end.day + 1,
          ).millisecondsSinceEpoch,
      },
    );
    _history?.cancel();
    setState(() {
      _accountId = account?.id;
      _history = history;
      _clearMatches();
    });
    await _next(history, _HistoryPage.first);
  }

  Future<void> _next(
    MailHistory history,
    _HistoryPage page, {
    bool failedOnly = false,
  }) async {
    if (_loading || !identical(_history, history)) return;
    setState(() => _loadingPage = page);
    try {
      await history.next(
        failedOnly: failedOnly,
        onPage: (entries) {
          if (!mounted || !identical(_history, history)) return;
          setState(() => _mergePage(entries));
        },
      );
    } finally {
      if (mounted && identical(_history, history)) {
        setState(() => _loadingPage = null);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final accounts = context.select((AppState state) => state.accounts);
    final history = _history;
    final selectedAccount = accounts.any((account) => account.id == _accountId)
        ? _accountId
        : null;
    final retryFailed = _retryableHistory(selectedAccount) != null;
    final results = _visibleMatches(accounts);
    final matches = results.entries;
    // Keep this delegate's bounds if a new page appends to the shared rows.
    final matchCount = matches.length;
    final loadingFirst = _loadingPage == _HistoryPage.first;
    final loadingEarlier = _loadingPage == _HistoryPage.earlier;
    final dateFormat = MaterialLocalizations.of(context);
    final dates = _dates;
    final controls = <Widget>[
      TextField(
        controller: _keyword,
        maxLength: 200,
        textInputAction: TextInputAction.search,
        onChanged: (value) {
          final history = _history;
          if (history != null && value.trim() != history.criteria['keyword']) {
            _changeCriteria(() {});
          }
        },
        onSubmitted: (_) => _search(),
        decoration: InputDecoration(
          labelText: _attachmentName
              ? trLocale('附件名', 'Attachment name')
              : trLocale('邮件主题或联系人', 'Subject or contact'),
          prefixIcon: const Icon(Icons.search),
          counterText: '',
        ),
      ),
      const SizedBox(height: 8),
      DropdownButton<String>(
        isExpanded: true,
        value: selectedAccount ?? '',
        items: [
          DropdownMenuItem(
            value: '',
            child: Text(trLocale('全部邮箱', 'All mailboxes')),
          ),
          for (final account in accounts)
            DropdownMenuItem(
              value: account.id,
              child: Text(account.email, overflow: TextOverflow.ellipsis),
            ),
        ],
        onChanged: (v) =>
            _changeCriteria(() => _accountId = v == '' ? null : v),
      ),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          FilterChip(
            label: Text(trLocale('按附件名', 'By attachment name')),
            selected: _attachmentName,
            onSelected: (v) => _changeCriteria(() => _attachmentName = v),
          ),
          InputChip(
            label: Text(
              dates == null
                  ? trLocale('不限日期', 'Any date')
                  : '${dateFormat.formatShortDate(dates.start)} – ${dateFormat.formatShortDate(dates.end)}',
            ),
            onPressed: _pickDates,
            onDeleted: dates == null
                ? null
                : () => _changeCriteria(() => _dates = null),
          ),
          FilledButton(
            onPressed: _loading ? null : _search,
            child: Text(
              retryFailed
                  ? trLocale('重试失败邮箱', 'Retry failed mailboxes')
                  : trLocale('搜索邮件', 'Search mail'),
            ),
          ),
        ],
      ),
      const SizedBox(height: 12),
      Text(
        trLocale(
          '搜索所选邮箱的收件箱和已发送邮件。附件名搜索按批检查邮件，可按日期缩小范围。',
          'Searches inbox and sent mail for the selected mailbox. Attachment search scans in batches; narrow by date if needed.',
        ),
      ),
      if (loadingFirst) const LinearProgressIndicator(),
      if (history != null) ...[
        for (final warning in [...history.errors.values, ...history.warnings])
          Padding(padding: const EdgeInsets.only(top: 8), child: Text(warning)),
        const Divider(),
        if (!loadingFirst && matches.isEmpty)
          Text(
            history.more
                ? trLocale(
                    '本批暂无匹配邮件，可以继续向前搜索。',
                    'No matches in this batch. You can keep searching earlier mail.',
                  )
                : trLocale('没有找到匹配邮件。', 'No matching mail found.'),
          ),
      ],
    ];
    final showMore =
        history != null && !loadingFirst && (history.more || loadingEarlier);
    final screen = Scaffold(
      appBar: AppBar(title: Text(trLocale('搜索历史邮件', 'Search Mail History'))),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView.builder(
              padding: const EdgeInsets.all(16),
              itemCount: controls.length + matchCount + (showMore ? 1 : 0),
              findChildIndexCallback: (key) {
                final index = key is ValueKey<String>
                    ? results.indices[key.value]
                    : null;
                return index == null || index >= matchCount
                    ? null
                    : controls.length + index;
              },
              itemBuilder: (_, index) {
                if (index < controls.length) return controls[index];
                if (history == null) return null;
                final matchIndex = index - controls.length;
                if (matchIndex < matchCount) {
                  return _resultTile(history, matches[matchIndex]);
                }
                return OutlinedButton(
                  onPressed: loadingEarlier
                      ? null
                      : () => _next(history, _HistoryPage.earlier),
                  child: Text(
                    loadingEarlier
                        ? trLocale('正在搜索更早邮件…', 'Searching earlier mail…')
                        : history.errors.isEmpty
                        ? trLocale('继续搜索更早邮件', 'Search earlier mail')
                        : trLocale('继续搜索或重试', 'Continue or retry'),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
    return PopScope<ChatEntry>(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _history?.cancel();
          _history = null;
        }
      },
      child: screen,
    );
  }

  Widget _resultTile(MailHistory history, ChatEntry entry) {
    final time = chatTime(entry.summary.receivedAt, full: true);
    final cached = _resultTiles.remove(entry);
    if (cached != null && cached.time == time) {
      _resultTiles[entry] = cached;
      return cached.tile;
    }

    final summary = entry.summary;
    final address = entry.participants.firstOrNull?.email ?? summary.from.email;
    final attachmentKeyword = history.criteria['attachmentName'] == true
        ? (history.criteria['keyword'] as String).toLowerCase()
        : null;
    final tile = ListTile(
      key: ValueKey(entry.id),
      title: Text(
        summary.subject,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        [
          '$address · ${summary.accountEmail}',
          time,
          if (attachmentKeyword != null)
            summary.attachmentNames
                .where((name) => name.toLowerCase().contains(attachmentKeyword))
                .join('、'),
        ].join('\n'),
      ),
      onTap: () => Navigator.pop(context, entry),
    );
    _resultTiles[entry] = (time: time, tile: tile);
    if (_resultTiles.length > 32) _resultTiles.remove(_resultTiles.keys.first);
    return tile;
  }
}
