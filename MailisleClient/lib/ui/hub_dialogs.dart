import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import '../offline_outbox.dart';
import 'attachment_preview.dart';
import 'theme.dart';

Future<void> showAttachmentsHubDialog(
  BuildContext context, {
  Future<void> Function(String messageId)? onOpenMessage,
}) => showDialog<void>(
  context: context,
  builder: (_) => _AttachmentsHubDialog(onOpenMessage: onOpenMessage),
);

Future<void> showSubscriptionsHubDialog(
  BuildContext context, {
  Future<void> Function(String messageId)? onOpenMessage,
}) => showDialog<void>(
  context: context,
  builder: (_) => _SubscriptionsHubDialog(onOpenMessage: onOpenMessage),
);

Future<void> showOfflineOutboxDialog(BuildContext context) => showDialog<void>(
  context: context,
  builder: (_) => const _OfflineOutboxDialog(),
);

class _AttachmentsHubDialog extends StatefulWidget {
  const _AttachmentsHubDialog({this.onOpenMessage});
  final Future<void> Function(String messageId)? onOpenMessage;

  @override
  State<_AttachmentsHubDialog> createState() => _AttachmentsHubDialogState();
}

class _AttachmentsHubDialogState extends State<_AttachmentsHubDialog> {
  final _search = TextEditingController();
  String _type = 'all';
  bool _loading = true;
  String? _error;
  String? _busyKey;
  AttachmentHubPage _page = const AttachmentHubPage(
    items: [],
    total: 0,
    hasMore: false,
    counts: {},
  );
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final state = context.read<AppState>();
      final page = await state.loadAttachmentsHub(
        accountId: state.selectedAccountId,
        type: _type,
        query: _search.text,
      );
      if (!mounted) return;
      setState(() {
        _page = page;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _download(AttachmentHubItem item) async {
    if (item.part == null || item.needsDetail) {
      await _openSource(item.messageId);
      return;
    }
    final key = '${item.downloadMessageId}:${item.part}';
    setState(() => _busyKey = key);
    try {
      final bytes = await context.read<AppState>().api.attachment(
        item.downloadMessageId,
        item.part!,
      );
      if (!mounted) return;
      await saveMailAttachment(context, bytes, item.name, item.contentType);
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busyKey = null);
    }
  }

  Future<void> _openSource(String messageId) async {
    Navigator.of(context).pop();
    await widget.onOpenMessage?.call(messageId);
  }

  IconData _iconFor(String category) => switch (category) {
    'image' => Icons.image_outlined,
    'pdf' => Icons.picture_as_pdf_outlined,
    'document' => Icons.description_outlined,
    'archive' => Icons.folder_zip_outlined,
    _ => Icons.insert_drive_file_outlined,
  };

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final lc = context.watch<AppState>().localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final types = [
      ('all', t('全部', 'All')),
      ('image', t('图片', 'Images')),
      ('pdf', 'PDF'),
      ('document', t('文档', 'Docs')),
      ('archive', t('压缩包', 'Archives')),
      ('other', t('其他', 'Other')),
    ];

    return Dialog(
      insetPadding: const EdgeInsets.all(20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720, maxHeight: 680),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Icon(Icons.attach_file_rounded, color: accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t('附件中心', 'Attachments Hub'),
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          t(
                            '共 ${_page.counts['all'] ?? _page.total} 个跨邮箱历史附件',
                            '${_page.counts['all'] ?? _page.total} attachments across cached mail',
                          ),
                          style: const TextStyle(fontSize: 12, color: muted),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: t('刷新', 'Refresh'),
                    onPressed: _loading ? null : _load,
                    icon: const Icon(Icons.refresh_rounded, size: 20),
                  ),
                  IconButton(
                    tooltip: t('关闭', 'Close'),
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _search,
                decoration: InputDecoration(
                  isDense: true,
                  prefixIcon: const Icon(Icons.search_rounded, size: 19),
                  hintText: t(
                    '按文件名、主题或发件人搜索附件…',
                    'Search by filename, subject, or sender…',
                  ),
                  suffixIcon: _search.text.isEmpty
                      ? null
                      : IconButton(
                          onPressed: () {
                            _search.clear();
                            unawaited(_load());
                          },
                          icon: const Icon(Icons.close_rounded, size: 18),
                        ),
                ),
                onChanged: (_) {
                  _debounce?.cancel();
                  _debounce = Timer(
                    const Duration(milliseconds: 280),
                    () => unawaited(_load()),
                  );
                },
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final (code, label) in types)
                    ChoiceChip(
                      label: Text(
                        _page.counts[code] != null
                            ? '$label (${_page.counts[code]})'
                            : label,
                        style: const TextStyle(fontSize: 12),
                      ),
                      selected: _type == code,
                      onSelected: (_) {
                        setState(() => _type = code);
                        unawaited(_load());
                      },
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _error != null
                    ? Center(
                        child: Text(
                          _error!,
                          style: const TextStyle(color: Colors.redAccent),
                        ),
                      )
                    : _page.items.isEmpty
                    ? Center(
                        child: Text(
                          t('暂无匹配的附件', 'No matching attachments'),
                          style: const TextStyle(color: muted),
                        ),
                      )
                    : ListView.separated(
                        itemCount: _page.items.length,
                        separatorBuilder: (_, _) => const Divider(height: 1),
                        itemBuilder: (context, index) {
                          final item = _page.items[index];
                          final key = '${item.downloadMessageId}:${item.part}';
                          final busy = _busyKey == key;
                          return ListTile(
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            leading: CircleAvatar(
                              backgroundColor: accent.withValues(alpha: 0.12),
                              child: Icon(
                                _iconFor(item.category),
                                size: 19,
                                color: accent,
                              ),
                            ),
                            title: Text(
                              item.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 13.5,
                              ),
                            ),
                            subtitle: Text(
                              '${item.fromLabel} · ${item.subject.isEmpty ? t('(无主题)', '(No subject)') : item.subject}'
                              '${item.size > 0 ? ' · ${_formatSize(item.size)}' : ''}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 12,
                                color: muted,
                              ),
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  tooltip: t('打开原邮件', 'Open email'),
                                  onPressed: () => _openSource(item.messageId),
                                  icon: const Icon(
                                    Icons.open_in_new_rounded,
                                    size: 18,
                                  ),
                                ),
                                busy
                                    ? const SizedBox(
                                        width: 20,
                                        height: 20,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : IconButton(
                                        tooltip: item.needsDetail
                                            ? t('打开邮件下载', 'Open to download')
                                            : t('下载附件', 'Download'),
                                        onPressed: () => _download(item),
                                        icon: const Icon(
                                          Icons.download_rounded,
                                          size: 19,
                                        ),
                                      ),
                              ],
                            ),
                            onTap: () => _download(item),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SubscriptionsHubDialog extends StatefulWidget {
  const _SubscriptionsHubDialog({this.onOpenMessage});
  final Future<void> Function(String messageId)? onOpenMessage;

  @override
  State<_SubscriptionsHubDialog> createState() =>
      _SubscriptionsHubDialogState();
}

class _SubscriptionsHubDialogState extends State<_SubscriptionsHubDialog> {
  final _search = TextEditingController();
  bool _loading = true;
  String? _error;
  String? _busySender;
  SubscriptionHubPage _page = const SubscriptionHubPage(
    items: [],
    totalSenders: 0,
    totalMessages: 0,
  );
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final state = context.read<AppState>();
      final page = await state.loadSubscriptionsHub(
        accountId: state.selectedAccountId,
        query: _search.text,
      );
      if (!mounted) return;
      setState(() {
        _page = page;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _unsubscribe(SubscriptionItem item) async {
    setState(() => _busySender = item.senderEmail);
    try {
      final res = await context.read<AppState>().unsubscribeSubscription(
        messageId: item.sampleMessageId,
        senderEmail: item.senderEmail,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(res.message),
        ),
      );
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busySender = null);
    }
  }

  Future<void> _cleanup(SubscriptionItem item, String action) async {
    final lc = context.read<AppState>().localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final isTrash = action == 'TRASH';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          isTrash
              ? t('批量移入垃圾箱', 'Move all to Trash')
              : t('批量归档订阅邮件', 'Archive all messages'),
        ),
        content: Text(
          t(
            '确定要将来自 ${item.senderName} (${item.senderEmail}) 的 ${item.messageCount} 封邮件${isTrash ? '移入垃圾箱' : '全部归档'}吗？',
            '${isTrash ? 'Move to Trash' : 'Archive'} ${item.messageCount} messages from ${item.senderName} (${item.senderEmail})?',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(t('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(isTrash ? t('确认移入', 'Move to Trash') : t('确认归档', 'Archive')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busySender = item.senderEmail);
    try {
      final state = context.read<AppState>();
      final res = await state.cleanupSubscription(
        item.senderEmail,
        action: action,
        accountId: state.selectedAccountId,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(
            t(
              '已清理 ${res.succeeded.length} 封邮件',
              'Cleaned up ${res.succeeded.length} messages',
            ),
          ),
        ),
      );
      await _load();
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busySender = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final lc = context.watch<AppState>().localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);

    return Dialog(
      insetPadding: const EdgeInsets.all(20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760, maxHeight: 680),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Icon(Icons.unsubscribe_outlined, color: accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t('订阅管理中心', 'Subscriptions & Newsletters'),
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          t(
                            '共识别 ${_page.totalSenders} 个订阅/通知发件源 · ${_page.totalMessages} 封邮件',
                            '${_page.totalSenders} subscription/automated senders · ${_page.totalMessages} messages',
                          ),
                          style: const TextStyle(fontSize: 12, color: muted),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: t('刷新', 'Refresh'),
                    onPressed: _loading ? null : _load,
                    icon: const Icon(Icons.refresh_rounded, size: 20),
                  ),
                  IconButton(
                    tooltip: t('关闭', 'Close'),
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _search,
                decoration: InputDecoration(
                  isDense: true,
                  prefixIcon: const Icon(Icons.search_rounded, size: 19),
                  hintText: t(
                    '按发件人、域名或主题筛选订阅源…',
                    'Filter by sender, domain, or subject…',
                  ),
                ),
                onChanged: (_) {
                  _debounce?.cancel();
                  _debounce = Timer(
                    const Duration(milliseconds: 280),
                    () => unawaited(_load()),
                  );
                },
              ),
              const SizedBox(height: 12),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _error != null
                    ? Center(
                        child: Text(
                          _error!,
                          style: const TextStyle(color: Colors.redAccent),
                        ),
                      )
                    : _page.items.isEmpty
                    ? Center(
                        child: Text(
                          t(
                            '暂未识别到订阅或自动通知邮件',
                            'No newsletters or automated senders found',
                          ),
                          style: const TextStyle(color: muted),
                        ),
                      )
                    : ListView.separated(
                        itemCount: _page.items.length,
                        separatorBuilder: (_, _) => const Divider(height: 1),
                        itemBuilder: (context, index) {
                          final item = _page.items[index];
                          final busy = _busySender == item.senderEmail;
                          return Padding(
                            padding: const EdgeInsets.symmetric(
                              vertical: 10,
                              horizontal: 4,
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                CircleAvatar(
                                  radius: 18,
                                  backgroundColor: accent.withValues(
                                    alpha: 0.12,
                                  ),
                                  child: Text(
                                    item.senderName.isEmpty
                                        ? '@'
                                        : item.senderName.characters.first
                                              .toUpperCase(),
                                    style: const TextStyle(
                                      color: accent,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Flexible(
                                            child: Text(
                                              item.senderName,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                fontWeight: FontWeight.w700,
                                                fontSize: 13.5,
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 1,
                                            ),
                                            decoration: BoxDecoration(
                                              color: accent.withValues(
                                                alpha: 0.12,
                                              ),
                                              borderRadius:
                                                  BorderRadius.circular(999),
                                            ),
                                            child: Text(
                                              t(
                                                '${item.messageCount} 封',
                                                '${item.messageCount}',
                                              ),
                                              style: const TextStyle(
                                                fontSize: 11,
                                                color: accent,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                          ),
                                          if (item.unreadCount > 0) ...[
                                            const SizedBox(width: 6),
                                            Text(
                                              t(
                                                '${item.unreadCount} 未读',
                                                '${item.unreadCount} unread',
                                              ),
                                              style: const TextStyle(
                                                fontSize: 11,
                                                color: Colors.orange,
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                      Text(
                                        item.senderEmail,
                                        style: const TextStyle(
                                          fontSize: 11.5,
                                          color: muted,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        item.latestSubject,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontSize: 12.5),
                                      ),
                                      const SizedBox(height: 8),
                                      Wrap(
                                        spacing: 8,
                                        runSpacing: 6,
                                        children: [
                                          if (item.canUnsubscribe)
                                            FilledButton.tonalIcon(
                                              onPressed: busy
                                                  ? null
                                                  : () => _unsubscribe(item),
                                              icon: const Icon(
                                                Icons.unsubscribe_outlined,
                                                size: 16,
                                              ),
                                              label: Text(
                                                item.oneClickUnsubscribe
                                                    ? t('一键退订', '1-Click Unsub')
                                                    : t('退订', 'Unsubscribe'),
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                ),
                                              ),
                                            ),
                                          OutlinedButton.icon(
                                            onPressed: busy
                                                ? null
                                                : () =>
                                                      _cleanup(item, 'ARCHIVE'),
                                            icon: const Icon(
                                              Icons.archive_outlined,
                                              size: 16,
                                            ),
                                            label: Text(
                                              t('全部归档', 'Archive All'),
                                              style: const TextStyle(
                                                fontSize: 12,
                                              ),
                                            ),
                                          ),
                                          OutlinedButton.icon(
                                            onPressed: busy
                                                ? null
                                                : () => _cleanup(item, 'TRASH'),
                                            icon: const Icon(
                                              Icons.delete_outline_rounded,
                                              size: 16,
                                            ),
                                            label: Text(
                                              t('批量删除', 'Trash All'),
                                              style: const TextStyle(
                                                fontSize: 12,
                                              ),
                                            ),
                                          ),
                                          TextButton(
                                            onPressed: () async {
                                              Navigator.of(context).pop();
                                              await widget.onOpenMessage?.call(
                                                item.sampleMessageId,
                                              );
                                            },
                                            child: Text(
                                              t('查看最新', 'View Latest'),
                                              style: const TextStyle(
                                                fontSize: 12,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _OfflineOutboxDialog extends StatelessWidget {
  const _OfflineOutboxDialog();

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final items = state.offlineOutbox;
    final hasQueued = items.any((e) => e.status == OfflineOutboxStatus.queued);

    return Dialog(
      insetPadding: const EdgeInsets.all(20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640, maxHeight: 560),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Icon(Icons.outbox_rounded, color: accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t('离线发件箱', 'Offline Outbox'),
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          t(
                            '联网后自动投递待发邮件；状态不明的邮件绝不自动重发',
                            'Queued mail sends automatically when back online; ambiguous sends never auto-retry',
                          ),
                          style: const TextStyle(fontSize: 12, color: muted),
                        ),
                      ],
                    ),
                  ),
                  if (hasQueued)
                    FilledButton.tonalIcon(
                      onPressed: state.flushingOutbox
                          ? null
                          : () => unawaited(state.flushOfflineOutbox()),
                      icon: const Icon(Icons.send_rounded, size: 16),
                      label: Text(
                        state.flushingOutbox
                            ? t('发送中…', 'Sending…')
                            : t('立即发送', 'Send Now'),
                      ),
                    ),
                  IconButton(
                    tooltip: t('关闭', 'Close'),
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Expanded(
                child: items.isEmpty
                    ? Center(
                        child: Text(
                          t('离线发件箱为空', 'Offline outbox is empty'),
                          style: const TextStyle(color: muted),
                        ),
                      )
                    : ListView.separated(
                        itemCount: items.length,
                        separatorBuilder: (_, _) => const Divider(height: 1),
                        itemBuilder: (context, index) {
                          final item = items[index];
                          final (badge, color) = switch (item.status) {
                            OfflineOutboxStatus.queued => (
                              t('待联网发送', 'Queued'),
                              accent,
                            ),
                            OfflineOutboxStatus.sending => (
                              t('发送中', 'Sending'),
                              Colors.blue,
                            ),
                            OfflineOutboxStatus.needsConfirmation => (
                              t('待核查（不自动重发）', 'Needs check'),
                              Colors.orange,
                            ),
                            OfflineOutboxStatus.failed => (
                              t('发送失败', 'Failed'),
                              Colors.redAccent,
                            ),
                          };
                          return ListTile(
                            contentPadding: const EdgeInsets.symmetric(
                              vertical: 6,
                              horizontal: 4,
                            ),
                            title: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    item.subject.isEmpty
                                        ? t('(无主题)', '(No subject)')
                                        : item.subject,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w600,
                                      fontSize: 13.5,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: color.withValues(alpha: 0.14),
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    badge,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: color,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            subtitle: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${t('收件人', 'To')}: ${item.to.join(', ')}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: muted,
                                  ),
                                ),
                                if (item.lastError != null &&
                                    item.lastError!.isNotEmpty)
                                  Text(
                                    item.lastError!,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 11.5,
                                      color: Colors.orange,
                                    ),
                                  ),
                              ],
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (item.status ==
                                    OfflineOutboxStatus.needsConfirmation)
                                  TextButton(
                                    onPressed: () async {
                                      try {
                                        final status = await state
                                            .verifyOutboxItemStatus(
                                              item.requestId,
                                            );
                                        if (!context.mounted) return;
                                        ScaffoldMessenger.of(
                                          context,
                                        ).showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              status == 'SENT'
                                                  ? t('已确认发送成功', 'Confirmed sent')
                                                  : t(
                                                      '当前状态：${status ?? '未知'}',
                                                      'Status: ${status ?? 'unknown'}',
                                                    ),
                                            ),
                                          ),
                                        );
                                      } catch (e) {
                                        if (context.mounted) {
                                          showError(context, e);
                                        }
                                      }
                                    },
                                    child: Text(t('核查状态', 'Check')),
                                  ),
                                IconButton(
                                  tooltip: t('移除', 'Remove'),
                                  onPressed: () =>
                                      state.removeOutboxItem(item.requestId),
                                  icon: const Icon(
                                    Icons.delete_outline_rounded,
                                    size: 19,
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
