import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../api_client.dart';
import '../app_state.dart';
import '../models.dart';
import 'attachment_preview.dart';
import 'compose_dialog.dart';
import 'theme.dart';
import 'chat_text.dart';
import 'mail_html_body.dart';

class MessageReader extends StatefulWidget {
  const MessageReader({
    super.key,
    required this.future,
    this.initialDetail,
    this.allowPermanentDelete = false,
    this.onDeleted,
  });
  final Future<MailDetail> future;
  final MailDetail? initialDetail;
  final bool allowPermanentDelete;
  final VoidCallback? onDeleted;
  @override
  State<MessageReader> createState() => _MessageReaderState();
}

class _MessageReaderState extends State<MessageReader> {
  bool _html = true;
  bool _deleting = false;
  String? _downloading;
  MailDetail? _displayedMail;
  final _downloadLifetime = Completer<void>();

  @override
  void dispose() {
    _downloadLifetime.complete();
    super.dispose();
  }

  Future<void> _download(MailDetail mail, MailAttachment attachment) async {
    setState(() => _downloading = attachment.part);
    try {
      final bytes = await context
          .read<AppState>()
          .mediaSession(mail)
          .fileForSave(attachment, lifetime: _downloadLifetime);
      if (!mounted || ModalRoute.of(context)?.isActive == false) return;
      await saveMailAttachment(
        context,
        bytes,
        attachment.name,
        attachment.contentType,
      );
    } catch (e) {
      if (mounted && ModalRoute.of(context)?.isActive != false) {
        showError(context, e);
      }
    } finally {
      if (mounted) setState(() => _downloading = null);
    }
  }

  Future<void> _markUnread(MailSummary summary) async {
    try {
      await context.read<AppState>().markSeen(summary, false);
      if (mounted) showError(context, '已标记为未读');
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _permanentlyDelete(MailSummary summary) async {
    setState(() => _deleting = true);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('永久删除这封邮件？'),
          content: Text(
            '「${summary.subject}」将从 ${summary.accountEmail} 的垃圾箱永久删除，无法恢复。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('永久删除'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      final onDeleted = widget.onDeleted;
      await context.read<AppState>().permanentlyDelete(summary);
      onDeleted?.call();
    } catch (e) {
      if (mounted && ModalRoute.of(context)?.isCurrent != false) {
        showError(
          context,
          e is ApiFailure &&
                  (e.connectionUnavailable || e.temporarilyUnavailable)
              ? '永久删除结果待确认，请刷新并检查原邮箱'
              : e,
        );
      }
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  Widget _readingWidth(Widget child) => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 860),
      child: child,
    ),
  );

  Widget _attachmentRow(MailDetail mail, MailAttachment attachment) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: ListTile(
      shape: RoundedRectangleBorder(
        side: const BorderSide(color: line),
        borderRadius: BorderRadius.circular(12),
      ),
      leading: const Icon(Icons.insert_drive_file_outlined, color: accent),
      title: Text(attachment.name),
      subtitle: Text(
        attachment.size < 0
            ? attachment.contentType
            : '${(attachment.size / 1024).toStringAsFixed(1)} KB',
      ),
      trailing: _downloading == attachment.part
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : IconButton(
              onPressed: _downloading != null
                  ? null
                  : () => _download(mail, attachment),
              tooltip: '下载或保存附件',
              icon: const Icon(Icons.download_outlined),
            ),
    ),
  );

  @override
  Widget build(BuildContext context) => FutureBuilder<MailDetail>(
    future: widget.future,
    initialData: widget.initialDetail,
    builder: (context, snapshot) {
      final dismissing = ModalRoute.of(context)?.isActive == false;
      final failure = dismissing ? null : snapshot.error;
      final cached = failure is ApiFailure && failure.temporarilyUnavailable
          ? widget.initialDetail
          : null;
      // A shared request can finish while the reader animates out.
      if (!dismissing) {
        final previous = _displayedMail;
        final next = snapshot.data ?? cached;
        if (previous != null && next != null && !identical(previous, next)) {
          reuseMailBodyDocument(next, from: previous);
        }
        _displayedMail = next;
      }
      if (failure != null && cached == null) {
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.cloud_off_outlined, size: 40, color: muted),
                const SizedBox(height: 16),
                Text(failure.toString(), textAlign: TextAlign.center),
              ],
            ),
          ),
        );
      }
      final mail = _displayedMail;
      if (mail == null) {
        return const Center(child: CircularProgressIndicator());
      }
      final m = mail.summary;
      final attachments = mail.attachments.where((a) => !a.inline).toList();
      final plain = _html && mail.bodyHtml != null
          ? null
          : mailBodyDocument(mail).text;
      final time = DateTime.fromMillisecondsSinceEpoch(m.receivedAt)
          .toLocal()
          .toString()
          .substring(0, 16);
      return ColoredBox(
        color: Colors.white,
        child: Column(
          children: [
            if (cached != null)
              Container(
                width: double.infinity,
                color: const Color(0xFFFFF3E6),
                padding: const EdgeInsets.symmetric(
                  horizontal: 22,
                  vertical: 8,
                ),
                child: Text(
                  '正在显示本机缓存。$failure',
                  style: const TextStyle(fontSize: 12, color: muted),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(22, 12, 12, 10),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      m.accountName,
                      style: const TextStyle(color: muted, fontSize: 12),
                    ),
                  ),
                  if (widget.allowPermanentDelete && m.inTrash)
                    IconButton(
                      tooltip: '永久删除',
                      icon: const Icon(Icons.delete_forever_outlined, size: 20),
                      onPressed:
                          _deleting ||
                              snapshot.hasError ||
                              snapshot.connectionState != ConnectionState.done
                          ? null
                          : () => _permanentlyDelete(m),
                    ),
                  IconButton(
                    onPressed:
                        !snapshot.hasError &&
                            snapshot.connectionState == ConnectionState.done
                        ? () => _markUnread(m)
                        : null,
                    tooltip: '标记未读',
                    icon: const Icon(
                      Icons.mark_email_unread_outlined,
                      size: 20,
                    ),
                  ),
                  IconButton(
                    onPressed: mail.bodyHtml == null
                        ? null
                        : () => setState(() => _html = !_html),
                    tooltip: _html ? '查看纯文本' : '查看排版',
                    icon: Icon(
                      _html ? Icons.subject : Icons.article_outlined,
                      size: 20,
                    ),
                  ),
                  TextButton.icon(
                    onPressed: () => showCompose(context, reply: mail),
                    icon: const Icon(Icons.reply_rounded, size: 20),
                    label: const Text('回复'),
                  ),
                ],
              ),
            ),
            const Divider(),
            Expanded(
              child: SelectionArea(
                child: CustomScrollView(
                  slivers: [
                    SliverPadding(
                      padding: const EdgeInsets.all(24),
                      sliver: SliverMainAxisGroup(
                        slivers: [
                          SliverToBoxAdapter(
                            child: _readingWidth(
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    m.subject,
                                    style: const TextStyle(
                                      fontSize: 25,
                                      height: 1.35,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  const SizedBox(height: 24),
                                  Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      CircleAvatar(
                                        backgroundColor: const Color(
                                          0xFFE8EEE4,
                                        ),
                                        foregroundColor: accent,
                                        child: Text(
                                          (m.from.name.isNotEmpty
                                                      ? m.from.name
                                                      : m.from.email)
                                                  .characters
                                                  .firstOrNull
                                                  ?.toUpperCase() ??
                                              '?',
                                        ),
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              m.from.name.isEmpty
                                                  ? m.from.email
                                                  : m.from.name,
                                              style: const TextStyle(
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                            Text(
                                              m.from.email,
                                              style: const TextStyle(
                                                fontSize: 12,
                                                color: muted,
                                              ),
                                            ),
                                            const SizedBox(height: 4),
                                            Text(
                                              '收件人：${mail.to.map((a) => a.email).join('，')}',
                                              style: const TextStyle(
                                                fontSize: 12,
                                                color: muted,
                                              ),
                                            ),
                                            if (mail.cc.isNotEmpty)
                                              Text(
                                                '抄送：${mail.cc.map((a) => a.email).join('，')}',
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                  color: muted,
                                                ),
                                              ),
                                            const SizedBox(height: 6),
                                            Text(
                                              time,
                                              style: const TextStyle(
                                                fontSize: 11,
                                                color: muted,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 26),
                                  const Divider(),
                                  const SizedBox(height: 24),
                                  if (plain == null)
                                    MailHtmlBody(
                                      key: ValueKey(m.id),
                                      mail: mail,
                                    )
                                  else
                                    Text(
                                      plain.isEmpty ? '（此邮件没有可显示的文本正文）' : plain,
                                      style: const TextStyle(
                                        fontSize: 15,
                                        height: 1.75,
                                      ),
                                    ),
                                  if (attachments.isNotEmpty) ...[
                                    const SizedBox(height: 32),
                                    const Divider(),
                                    const SizedBox(height: 20),
                                    Text(
                                      '附件 · ${attachments.length}',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                  ],
                                ],
                              ),
                            ),
                          ),
                          SliverList.builder(
                            itemCount: attachments.length,
                            itemBuilder: (_, index) => _readingWidth(
                              _attachmentRow(mail, attachments[index]),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    },
  );
}
