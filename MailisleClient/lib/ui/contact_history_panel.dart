import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import 'theme.dart';

Future<void> showContactHistorySheet(
  BuildContext context, {
  required MailDetail mail,
  required String initialEmail,
  required List<SenderIdentity> participants,
  required void Function(ContactHistoryItem item, String conversationId)
  onSelectEntry,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  backgroundColor: surfaceBg(context),
  shape: const RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
  ),
  builder: (sheetContext) => FractionallySizedBox(
    heightFactor: 0.82,
    child: ContactHistoryPanel(
      mail: mail,
      initialEmail: initialEmail,
      participants: participants,
      onClose: () => Navigator.pop(sheetContext),
      onSelectEntry: (item, conversationId) {
        Navigator.pop(sheetContext);
        onSelectEntry(item, conversationId);
      },
    ),
  ),
);

List<SenderIdentity> extractHistoryParticipants(
  MailDetail mail,
  List<String> ownAddresses,
) {
  final own = ownAddresses.map((e) => e.trim().toLowerCase()).toSet();
  final seen = <String>{};
  final result = <SenderIdentity>[];
  void add(SenderIdentity person) {
    final email = person.email.trim().toLowerCase();
    if (email.isEmpty || !email.contains('@')) return;
    if (!seen.add(email)) return;
    result.add(SenderIdentity(email, person.name));
  }

  final fromEmail = mail.summary.from.email.trim().toLowerCase();
  final isOutgoing = own.contains(fromEmail);
  if (!isOutgoing) {
    add(mail.summary.from);
    for (final r in mail.summary.replyTo) {
      if (!own.contains(r.email.trim().toLowerCase())) add(r);
    }
  }
  for (final r in mail.to) {
    if (!own.contains(r.email.trim().toLowerCase())) add(r);
  }
  for (final r in mail.cc) {
    if (!own.contains(r.email.trim().toLowerCase())) add(r);
  }
  if (result.isEmpty) add(mail.summary.from);
  return result;
}

class ContactHistoryPanel extends StatefulWidget {
  const ContactHistoryPanel({
    super.key,
    required this.mail,
    required this.initialEmail,
    required this.participants,
    required this.onSelectEntry,
    this.onClose,
  });

  final MailDetail mail;
  final String initialEmail;
  final List<SenderIdentity> participants;
  final void Function(ContactHistoryItem item, String conversationId)
  onSelectEntry;
  final VoidCallback? onClose;

  @override
  State<ContactHistoryPanel> createState() => _ContactHistoryPanelState();
}

class _ContactHistoryPanelState extends State<ContactHistoryPanel> {
  late String _activeEmail;
  String _filter = 'ALL'; // ALL, IN, OUT, ATTACH
  bool _loading = true;
  bool _searchingRemote = false;
  String? _error;
  ContactHistoryResponse? _data;
  List<ContactHistoryItem> _remoteExtras = const [];
  Completer<void>? _abort;

  @override
  void initState() {
    super.initState();
    _activeEmail = widget.initialEmail.trim().toLowerCase();
    unawaited(_load(notify: false));
  }

  @override
  void didUpdateWidget(ContactHistoryPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextEmail = widget.initialEmail.trim().toLowerCase();
    if (oldWidget.mail.summary.id != widget.mail.summary.id ||
        oldWidget.initialEmail.trim().toLowerCase() != nextEmail) {
      _activeEmail = nextEmail;
      _remoteExtras = const [];
      _loading = true;
      _error = null;
      unawaited(_load(notify: false));
    }
  }

  @override
  void dispose() {
    _abort?.complete();
    super.dispose();
  }

  Future<void> _load({bool notify = true}) async {
    _abort?.complete();
    final abort = _abort = Completer<void>();
    if (notify && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final res = await context.read<AppState>().loadContactHistory(
        _activeEmail,
        subject: widget.mail.summary.subject,
        limit: 80,
        abortTrigger: abort.future,
      );
      if (!mounted || abort.isCompleted) return;
      setState(() {
        _data = res;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || abort.isCompleted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _searchRemoteOlder() async {
    if (_searchingRemote) return;
    final state = context.read<AppState>();
    if (state.accounts.isEmpty) return;
    setState(() => _searchingRemote = true);
    try {
      final accountIds = (_data?.accountIds.isNotEmpty == true)
          ? _data!.accountIds
          : state.accounts.map((a) => a.id).toList();
      final own = state.ownAddresses.toSet();
      final existingIds = {
        for (final item in _allEntries) item.summary.id,
      };
      final found = <ContactHistoryItem>[];
      final subjectKey = AppState.normalizeSubjectKey(
        widget.mail.summary.subject,
      );
      for (final accountId in accountIds) {
        try {
          final page = await state.api.request(
            'POST',
            '/conversations/history',
            body: {'accountId': accountId, 'contact': _activeEmail},
          );
          final list = ((page as Json?)?['messages'] as List?) ?? const [];
          for (final raw in list) {
            final summary = MailSummary.fromJson(raw as Json);
            if (!existingIds.add(summary.id)) continue;
            final outgoing = own.contains(summary.from.email.toLowerCase());
            found.add(
              ContactHistoryItem(
                id: summary.id,
                summary: summary,
                outgoing: outgoing,
                sameSubject:
                    subjectKey.isNotEmpty &&
                    AppState.normalizeSubjectKey(summary.subject) == subjectKey,
              ),
            );
          }
        } catch (_) {}
      }
      if (!mounted) return;
      setState(() {
        _remoteExtras = [..._remoteExtras, ...found];
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            found.isEmpty
                ? trLocale('暂未发现更多远端历史邮件', 'No more remote history found')
                : trLocale(
                    '已从远端拉取 ${found.length} 封更早邮件',
                    'Loaded ${found.length} older messages from server',
                  ),
          ),
        ),
      );
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _searchingRemote = false);
    }
  }

  List<ContactHistoryItem> get _allEntries {
    final base = _data?.entries ?? const <ContactHistoryItem>[];
    if (_remoteExtras.isEmpty) return base;
    final seen = <String>{};
    final merged = <ContactHistoryItem>[];
    for (final item in [...base, ..._remoteExtras]) {
      if (seen.add(item.summary.id)) merged.add(item);
    }
    merged.sort((a, b) => b.summary.receivedAt.compareTo(a.summary.receivedAt));
    return merged;
  }

  List<ContactHistoryItem> get _filteredEntries => _allEntries.where((item) {
    return switch (_filter) {
      'IN' => !item.outgoing,
      'OUT' => item.outgoing,
      'ATTACH' => item.summary.attachmentNames.isNotEmpty,
      _ => true,
    };
  }).toList();

  static String _formatTime(int receivedAt) {
    final dt = DateTime.fromMillisecondsSinceEpoch(receivedAt).toLocal();
    final now = DateTime.now();
    if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
      return '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
    }
    if (dt.year == now.year) {
      return '${dt.month}/${dt.day} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
    }
    return '${dt.year}/${dt.month}/${dt.day}';
  }

  @override
  Widget build(BuildContext context) {
    final all = _allEntries;
    final visible = _filteredEntries;
    final conversationId = _data?.conversationId ?? '';
    return ColoredBox(
      color: surfaceBg(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 8, 10),
            child: Row(
              children: [
                Icon(
                  Icons.history_rounded,
                  size: 19,
                  color: accentColor(context),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        trLocale(
                          '往来历史 (${all.length})',
                          'History (${all.length})',
                        ),
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: inkColor(context),
                        ),
                      ),
                      Text(
                        _activeEmail,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: mutedColor(context),
                        ),
                      ),
                    ],
                  ),
                ),
                if (widget.onClose != null)
                  IconButton(
                    tooltip: trLocale('关闭往来历史', 'Close history'),
                    visualDensity: VisualDensity.compact,
                    onPressed: widget.onClose,
                    icon: const Icon(Icons.close, size: 19),
                  ),
              ],
            ),
          ),
          if (widget.participants.length > 1)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final p in widget.participants) ...[
                      ChoiceChip(
                        label: Text(
                          p.name.isNotEmpty ? p.name : p.email,
                          style: const TextStyle(fontSize: 11),
                        ),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        selected: p.email.toLowerCase() == _activeEmail,
                        onSelected: (selected) {
                          if (!selected) return;
                          setState(() {
                            _activeEmail = p.email.toLowerCase();
                            _remoteExtras = const [];
                          });
                          unawaited(_load());
                        },
                      ),
                      const SizedBox(width: 6),
                    ],
                  ],
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final tab in [
                    (key: 'ALL', label: trLocale('全部', 'All')),
                    (key: 'IN', label: trLocale('收到', 'Received')),
                    (key: 'OUT', label: trLocale('发出', 'Sent')),
                    (key: 'ATTACH', label: trLocale('含附件', 'Attachments')),
                  ]) ...[
                    ChoiceChip(
                      label: Text(
                        tab.label,
                        style: const TextStyle(fontSize: 11),
                      ),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      selected: _filter == tab.key,
                      onSelected: (_) => setState(() => _filter = tab.key),
                    ),
                    const SizedBox(width: 6),
                  ],
                ],
              ),
            ),
          ),
          const Divider(),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _error!,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12,
                              color: mutedColor(context),
                            ),
                          ),
                          const SizedBox(height: 10),
                          OutlinedButton(
                            onPressed: _load,
                            child: Text(trLocale('重试', 'Retry')),
                          ),
                        ],
                      ),
                    ),
                  )
                : visible.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        trLocale(
                          '当前筛选下暂无本地缓存的往来记录。\n可点击下方搜索远端更早历史。',
                          'No cached history matches this filter.\nTap below to search older mail on the server.',
                        ),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12,
                          color: mutedColor(context),
                        ),
                      ),
                    ),
                  )
                : ListView.separated(
                    itemCount: visible.length,
                    separatorBuilder: (_, _) => const Divider(indent: 16),
                    itemBuilder: (context, index) {
                      final item = visible[index];
                      final isCurrent =
                          item.summary.id == widget.mail.summary.id ||
                          (widget.mail.messageId != null &&
                              widget.mail.messageId!.isNotEmpty &&
                              item.summary.messageId == widget.mail.messageId);
                      return Material(
                        color: isCurrent
                            ? selectedTileBg(context)
                            : surfaceBg(context),
                        child: InkWell(
                          onTap: isCurrent
                              ? null
                              : () => widget.onSelectEntry(item, conversationId),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 12,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: item.outgoing
                                            ? softAccentBg(context)
                                            : chipBg(context),
                                        borderRadius: BorderRadius.circular(5),
                                      ),
                                      child: Text(
                                        item.outgoing
                                            ? trLocale('发出', 'Sent')
                                            : trLocale('收到', 'Received'),
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.w700,
                                          color: item.outgoing
                                              ? accentColor(context)
                                              : mutedColor(context),
                                        ),
                                      ),
                                    ),
                                    if (isCurrent) ...[
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: accentColor(
                                            context,
                                          ).withValues(alpha: 0.18),
                                          borderRadius: BorderRadius.circular(
                                            5,
                                          ),
                                        ),
                                        child: Text(
                                          trLocale('当前', 'Current'),
                                          style: TextStyle(
                                            fontSize: 10,
                                            fontWeight: FontWeight.w700,
                                            color: accentColor(context),
                                          ),
                                        ),
                                      ),
                                    ] else if (item.sameSubject) ...[
                                      const SizedBox(width: 6),
                                      Text(
                                        trLocale('同主题', 'Same subject'),
                                        style: TextStyle(
                                          fontSize: 10,
                                          color: accentColor(context),
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                    const Spacer(),
                                    if (item
                                        .summary
                                        .attachmentNames
                                        .isNotEmpty) ...[
                                      Icon(
                                        Icons.attach_file,
                                        size: 13,
                                        color: mutedColor(context),
                                      ),
                                      const SizedBox(width: 4),
                                    ],
                                    Text(
                                      _formatTime(item.summary.receivedAt),
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: mutedColor(context),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  item.summary.subject.isEmpty
                                      ? trLocale('(无主题)', '(No subject)')
                                      : item.summary.subject,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: item.summary.unread || isCurrent
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: inkColor(context),
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  item.summary.accountName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: mutedColor(context),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
          const Divider(),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: OutlinedButton.icon(
              onPressed: _searchingRemote ? null : _searchRemoteOlder,
              icon: _searchingRemote
                  ? const SizedBox.square(
                      dimension: 15,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.manage_search, size: 17),
              label: Text(
                _searchingRemote
                    ? trLocale('正在检索远端历史…', 'Searching remote history…')
                    : trLocale('搜索远端更早历史', 'Search older remote history'),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
