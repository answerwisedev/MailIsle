import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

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
  bool _unsubscribing = false;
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

  Future<void> _unsubscribe(MailSummary summary) async {
    if (_unsubscribing) return;
    setState(() => _unsubscribing = true);
    try {
      final result = await context.read<AppState>().unsubscribeMessage(
        summary.id,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(result.message)));
      final target = result.target;
      if (!result.performed &&
          result.method == 'URL' &&
          target != null &&
          (target.startsWith('https://') || target.startsWith('http://'))) {
        final uri = Uri.tryParse(target);
        if (uri != null) {
          unawaited(launchUrl(uri, mode: LaunchMode.externalApplication));
        }
      }
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _unsubscribing = false);
    }
  }

  Future<void> _rsvp(MailDetail mail, String statusLabel) async {
    final invite = mail.calendarInvite;
    final replyTo = mail.summary.replyTo.isNotEmpty
        ? mail.summary.replyTo.first.email
        : mail.summary.from.email;
    await showCompose(
      context,
      initialTo: replyTo,
      initialSubject: '$statusLabel: ${invite?.summary ?? mail.summary.subject}',
      initialBody:
          '您好，我已$statusLabel会议邀请「${invite?.summary ?? mail.summary.subject}」'
          '${invite?.start != null ? '（时间：${invite!.start}）' : ''}。',
    );
  }

  Future<void> _runMutation(
    Future<void> Function() action,
    String successMessage,
  ) async {
    setState(() => _deleting = true);
    try {
      final onDeleted = widget.onDeleted;
      await action();
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(successMessage)));
      }
      onDeleted?.call();
    } catch (e) {
      if (mounted && ModalRoute.of(context)?.isCurrent != false) {
        showError(context, e);
      }
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  Future<void> _moveToFolder(MailSummary summary) async {
    final state = context.read<AppState>();
    setState(() => _deleting = true);
    List<Json> folders;
    try {
      folders = await state.fetchAccountFolders(summary.accountId);
    } catch (e) {
      if (mounted) {
        setState(() => _deleting = false);
        showError(context, e);
      }
      return;
    }
    if (!mounted) return;
    setState(() => _deleting = false);
    final candidates = folders
        .where((f) => (f['path'] as String? ?? '') != summary.folder)
        .toList();
    if (candidates.isEmpty) {
      showError(context, '该邮箱暂无其他可移动的文件夹');
      return;
    }
    final picked = await showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('移动到文件夹'),
        children: [
          for (final folder in candidates)
            SimpleDialogOption(
              onPressed: () =>
                  Navigator.pop(dialogContext, folder['path'] as String),
              child: Text(
                (folder['name'] as String?)?.isNotEmpty == true
                    ? folder['name'] as String
                    : folder['path'] as String,
              ),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    await _runMutation(
      () => state.moveMessage(summary, picked),
      '已移动到 $picked',
    );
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
      final otp = extractVerificationCode(m.subject, mail.bodyText);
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
              padding: const EdgeInsets.fromLTRB(18, 12, 8, 10),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final wide = constraints.maxWidth >= 480;
                  final ready =
                      !_deleting &&
                      !snapshot.hasError &&
                      snapshot.connectionState == ConnectionState.done;
                  return Row(
                    children: [
                      Expanded(
                        child: Text(
                          m.accountName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: muted, fontSize: 12),
                        ),
                      ),
                      if (widget.allowPermanentDelete && m.inTrash)
                        IconButton(
                          tooltip: '永久删除',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(
                            Icons.delete_forever_outlined,
                            size: 20,
                          ),
                          onPressed: ready ? () => _permanentlyDelete(m) : null,
                        ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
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
                        visualDensity: VisualDensity.compact,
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
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: () => showCompose(context, reply: mail),
                        icon: const Icon(Icons.reply_rounded, size: 19),
                        label: const Text('回复'),
                      ),
                      if (wide) ...[
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () => showCompose(
                            context,
                            reply: mail,
                            replyAll: true,
                          ),
                          tooltip: '回复全部',
                          icon: const Icon(Icons.reply_all_rounded, size: 20),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () => showCompose(context, forward: mail),
                          tooltip: '转发',
                          icon: const Icon(Icons.forward_rounded, size: 20),
                        ),
                      ],
                      PopupMenuButton<String>(
                        tooltip: '更多操作',
                        padding: const EdgeInsets.all(4),
                        constraints: const BoxConstraints(
                          minWidth: 36,
                          minHeight: 36,
                        ),
                        onSelected: (value) {
                          if (value == 'replyAll') {
                            unawaited(
                              showCompose(context, reply: mail, replyAll: true),
                            );
                            return;
                          }
                          if (value == 'forward') {
                            unawaited(showCompose(context, forward: mail));
                            return;
                          }
                          if (!ready) return;
                          final state = context.read<AppState>();
                          switch (value) {
                            case 'archive':
                              unawaited(
                                _runMutation(
                                  () => state.archiveMessage(m),
                                  '已归档',
                                ),
                              );
                            case 'spam':
                              unawaited(
                                _runMutation(
                                  () => state.spamMessage(m),
                                  '已标记为垃圾邮件',
                                ),
                              );
                            case 'move':
                              unawaited(_moveToFolder(m));
                            case 'trash':
                              unawaited(
                                _runMutation(
                                  () => state.trashMessage(m),
                                  '已移入垃圾箱',
                                ),
                              );
                          }
                        },
                        itemBuilder: (_) => [
                          if (!wide) ...[
                            const PopupMenuItem(
                              value: 'replyAll',
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.reply_all_rounded,
                                    size: 19,
                                    color: muted,
                                  ),
                                  SizedBox(width: 10),
                                  Text('回复全部'),
                                ],
                              ),
                            ),
                            const PopupMenuItem(
                              value: 'forward',
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.forward_rounded,
                                    size: 19,
                                    color: muted,
                                  ),
                                  SizedBox(width: 10),
                                  Text('转发'),
                                ],
                              ),
                            ),
                          ],
                          PopupMenuItem(
                            value: 'archive',
                            enabled: ready,
                            child: const Row(
                              children: [
                                Icon(
                                  Icons.archive_outlined,
                                  size: 19,
                                  color: muted,
                                ),
                                SizedBox(width: 10),
                                Text('归档'),
                              ],
                            ),
                          ),
                          PopupMenuItem(
                            value: 'spam',
                            enabled: ready,
                            child: const Row(
                              children: [
                                Icon(
                                  Icons.report_gmailerrorred_outlined,
                                  size: 19,
                                  color: muted,
                                ),
                                SizedBox(width: 10),
                                Text('标记垃圾邮件'),
                              ],
                            ),
                          ),
                          PopupMenuItem(
                            value: 'move',
                            enabled: ready,
                            child: const Row(
                              children: [
                                Icon(
                                  Icons.drive_file_move_outline,
                                  size: 19,
                                  color: muted,
                                ),
                                SizedBox(width: 10),
                                Text('移动到文件夹…'),
                              ],
                            ),
                          ),
                          if (!m.inTrash)
                            PopupMenuItem(
                              value: 'trash',
                              enabled: ready,
                              child: const Row(
                                children: [
                                  Icon(
                                    Icons.delete_outline,
                                    size: 19,
                                    color: muted,
                                  ),
                                  SizedBox(width: 10),
                                  Text('移入垃圾箱'),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ],
                  );
                },
              ),
            ),
            const Divider(),
            if (otp != null)
              Container(
                width: double.infinity,
                color: const Color(0xFFEEF8F1),
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    const Icon(Icons.key_outlined, size: 17, color: accent),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '检测到验证码：$otp',
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: accent,
                        ),
                      ),
                    ),
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: () {
                        unawaited(Clipboard.setData(ClipboardData(text: otp)));
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('已复制验证码：$otp')),
                        );
                      },
                      child: const Text('复制验证码'),
                    ),
                  ],
                ),
              ),
            if (mail.unsubscribe != null)
              Container(
                width: double.infinity,
                color: const Color(0xFFF6F8F2),
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 6,
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.unsubscribe_outlined,
                      size: 16,
                      color: muted,
                    ),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        '发件方提供了标准退订通道',
                        style: TextStyle(fontSize: 12, color: muted),
                      ),
                    ),
                    TextButton(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: _unsubscribing ? null : () => _unsubscribe(m),
                      child: Text(
                        _unsubscribing
                            ? '提交中…'
                            : mail.unsubscribe!.oneClick
                            ? '一键退订'
                            : '退订',
                      ),
                    ),
                  ],
                ),
              ),
            if (mail.calendarInvite case final invite?)
              Container(
                width: double.infinity,
                color: const Color(0xFFEEF8F1),
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 10,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '会议邀请：${invite.summary}',
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: accent,
                      ),
                    ),
                    if (invite.start != null)
                      Text(
                        '时间：${invite.start}${invite.end != null ? ' — ${invite.end}' : ''}',
                        style: const TextStyle(fontSize: 12),
                      ),
                    if (invite.location != null)
                      Text(
                        '地点：${invite.location}',
                        style: const TextStyle(fontSize: 12),
                      ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      children: [
                        FilledButton.tonal(
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: () => _rsvp(mail, '接受'),
                          child: const Text('接受'),
                        ),
                        OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: () => _rsvp(mail, '待定'),
                          child: const Text('待定'),
                        ),
                        OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          onPressed: () => _rsvp(mail, '拒绝'),
                          child: const Text('拒绝'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            if (mail.authStatus case final auth?)
              if (auth.spf != null || auth.dkim != null || auth.dmarc != null)
                Container(
                  width: double.infinity,
                  color: [auth.spf, auth.dkim, auth.dmarc].contains('fail')
                      ? const Color(0xFFFDF5F2)
                      : const Color(0xFFF3F8F4),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 4,
                  ),
                  child: Text(
                    '发件认证 · '
                    '${[if (auth.spf != null) 'SPF:${auth.spf}', if (auth.dkim != null) 'DKIM:${auth.dkim}', if (auth.dmarc != null) 'DMARC:${auth.dmarc}'].join(' / ')}',
                    style: TextStyle(
                      fontSize: 11,
                      color: [auth.spf, auth.dkim, auth.dmarc].contains('fail')
                          ? const Color(0xFF8A3A26)
                          : accent,
                    ),
                  ),
                ),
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
