import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../mail_media.dart';
import '../models.dart';
import 'chat_widgets.dart';
import 'chat_text.dart';
import 'chat_link_text.dart';
import 'chat_media.dart';
import 'theme.dart';

enum ChatMailAction { star, unstar, archive, spam, trash }

final _replyAttribution = RegExp(r'^On .+wrote:$');
typedef _BubbleBody = ({ChatLinkText Function() full, ChatLinkText? preview});
final _bubbleBodies = Expando<_BubbleBody>();

class ChatBubble extends StatefulWidget {
  const ChatBubble({
    super.key,
    required this.entry,
    required this.future,
    required this.onOriginal,
    required this.onRetry,
    this.initialDetail,
    this.showSubject = true,
    this.onAction,
    this.actionPending = false,
    this.onDispose,
  });
  final ChatEntry entry;
  final bool showSubject, actionPending;
  final Future<MailDetail> future;
  final MailDetail? initialDetail;
  final VoidCallback onOriginal, onRetry;
  final Future<void> Function(ChatMailAction action)? onAction;
  final VoidCallback? onDispose;
  @override
  State<ChatBubble> createState() => ChatBubbleState();
}

class ChatBubbleState extends State<ChatBubble> {
  bool _expanded = false, _acting = false;
  MailDetail? _lastBodyMail;

  @override
  void dispose() {
    widget.onDispose?.call();
    super.dispose();
  }

  Future<void> _action(ChatMailAction action) async {
    if (_acting || widget.actionPending) return;
    setState(() => _acting = true);
    try {
      await widget.onAction?.call(action);
    } catch (error) {
      if (mounted) showError(context, error);
    } finally {
      if (mounted) setState(() => _acting = false);
    }
  }

  static String _withoutQuote(String value) {
    for (var start = 0; start < value.length;) {
      final newline = value.indexOf('\n', start);
      final end = newline < 0 ? value.length : newline;
      final line = value.substring(start, end).trim();
      if (line.startsWith('>') ||
          _replyAttribution.hasMatch(line) ||
          line == '—— 原始邮件 ——') {
        if (start == 0) return value;
        final prefix = value.substring(0, start - 1).trimRight();
        return prefix.isEmpty ? value : prefix;
      }
      start = end + 1;
    }
    return value;
  }

  static _BubbleBody _body(MailDetail mail) {
    final document = mailBodyDocument(
      mail,
      onParsedHtml: (fragment) => mailImages(mail, parsedHtml: fragment),
    );
    late final full = ChatLinkText(
      text: document.text.isEmpty
          ? trLocale('（无文字正文）', '(No text content)')
          : document.text,
      links: document.links,
    );
    final compact = _withoutQuote(document.text);
    final visible = compact.length <= 1600
        ? compact
        : compact.characters.take(1600).toString();
    final preview = visible == document.text
        ? null
        : ChatLinkText(
            text: visible.length < compact.length ? '$visible…' : visible,
            links: document.linksThrough(visible.length),
          );
    return (full: () => full, preview: preview);
  }

  _BubbleBody _bodyFor(MailDetail mail) {
    final previous = _lastBodyMail;
    _lastBodyMail = mail;
    final cached = _bubbleBodies[mail];
    if (cached != null) return cached;
    final previousBody =
        previous != null && reuseMailBodyDocument(mail, from: previous)
        ? _bubbleBodies[previous]
        : null;
    return _bubbleBodies[mail] = previousBody ?? _body(mail);
  }

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry, own = entry.outgoing, s = entry.summary;
    final acting = _acting || widget.actionPending;
    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: own
            ? MainAxisAlignment.end
            : MainAxisAlignment.start,
        children: [
          if (!own) ...[
            ChatAvatar(label: s.from.name.isEmpty ? s.from.email : s.from.name),
            const SizedBox(width: 10),
          ],
          Flexible(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 600),
              child: Column(
                crossAxisAlignment: own
                    ? CrossAxisAlignment.end
                    : CrossAxisAlignment.start,
                children: [
                  if (!own)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 5),
                      child: Text(
                        s.from.name.isEmpty ? s.from.email : s.from.name,
                        style: const TextStyle(fontSize: 11, color: muted),
                      ),
                    ),
                  Container(
                    padding: const EdgeInsets.fromLTRB(15, 12, 15, 8),
                    decoration: BoxDecoration(
                      color: own ? ownBubbleBg(context) : surfaceBg(context),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (widget.showSubject && s.subject.isNotEmpty) ...[
                          Text(
                            s.subject,
                            style: TextStyle(
                              fontSize: 11,
                              color: mutedColor(context),
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 9),
                        ],
                        FutureBuilder<MailDetail>(
                          future: widget.future,
                          initialData: widget.initialDetail,
                          builder: (context, snapshot) {
                            if (snapshot.hasError &&
                                ModalRoute.of(context)?.isActive != false) {
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '${snapshot.error}',
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: muted,
                                    ),
                                  ),
                                  TextButton(
                                    onPressed: widget.onRetry,
                                    child: Text(trLocale('重试加载', 'Retry')),
                                  ),
                                ],
                              );
                            }
                            if (!snapshot.hasData) {
                              return const Padding(
                                padding: EdgeInsets.all(8),
                                child: SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                ),
                              );
                            }
                            final mail = snapshot.data!;
                            final body = _bodyFor(mail);
                            final otp = own
                                ? null
                                : extractVerificationCode(
                                    s.subject,
                                    mail.bodyText,
                                  );
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                (_expanded ? null : body.preview) ??
                                    body.full(),
                                if (body.preview != null)
                                  TextButton(
                                    onPressed: () =>
                                        setState(() => _expanded = !_expanded),
                                    child: Text(
                                      _expanded
                                          ? trLocale('收起引用和长文', 'Collapse quoted text')
                                          : trLocale('展开完整正文', 'Expand full message'),
                                    ),
                                  ),
                                ChatMailMedia(mail: mail),
                                if (otp != null)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 6),
                                    child: ActionChip(
                                      avatar: Icon(
                                        Icons.key_outlined,
                                        size: 15,
                                        color: accentColor(context),
                                      ),
                                      visualDensity: VisualDensity.compact,
                                      label: Text(
                                        trLocale('复制验证码 $otp', 'Copy code $otp'),
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.w700,
                                          color: accentColor(context),
                                        ),
                                      ),
                                      onPressed: () {
                                        unawaited(
                                          Clipboard.setData(
                                            ClipboardData(text: otp),
                                          ),
                                        );
                                        ScaffoldMessenger.of(
                                          context,
                                        ).showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              trLocale('已复制验证码：$otp', 'Copied code: $otp'),
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                  ),
                              ],
                            );
                          },
                        ),
                        Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              chatTime(s.receivedAt),
                              style: TextStyle(
                                fontSize: 10,
                                color: mutedColor(context),
                              ),
                            ),
                            if (own) ...[
                              const SizedBox(width: 5),
                              Tooltip(
                                message: trLocale('已提交给邮件服务器', 'Submitted to mail server'),
                                child: Icon(
                                  Icons.check,
                                  size: 13,
                                  color: accentColor(context),
                                ),
                              ),
                            ],
                            if (s.starred) ...[
                              const SizedBox(width: 6),
                              Tooltip(
                                message: trLocale('已收藏', 'Starred'),
                                child: const Icon(
                                  Icons.star_rounded,
                                  size: 16,
                                  color: Color(0xFFC79327),
                                ),
                              ),
                            ],
                            const SizedBox(width: 10),
                            TextButton(
                              onPressed: widget.onOriginal,
                              style: TextButton.styleFrom(
                                minimumSize: const Size(0, 30),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                ),
                              ),
                              child: Text(
                                trLocale('原始邮件', 'Original'),
                                style: const TextStyle(fontSize: 10),
                              ),
                            ),
                            if (widget.onAction != null)
                              PopupMenuButton<ChatMailAction>(
                                tooltip: trLocale('邮件操作', 'Message actions'),
                                enabled: !acting,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                  minWidth: 176,
                                ),
                                iconSize: 17,
                                style: IconButton.styleFrom(
                                  minimumSize: const Size(30, 30),
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                ),
                                icon: Icon(
                                  acting
                                      ? Icons.hourglass_empty_rounded
                                      : Icons.more_horiz,
                                  color: muted,
                                ),
                                onSelected: _action,
                                itemBuilder: (_) => s.id.startsWith('local:') || s.id.startsWith('pending:')
                                    ? [
                                        PopupMenuItem(
                                          enabled: false,
                                          child: Text(
                                            trLocale('等待邮箱归档后可操作', 'Available after mailbox sync'),
                                          ),
                                        ),
                                      ]
                                    : [
                                        PopupMenuItem(
                                          value: s.starred
                                              ? ChatMailAction.unstar
                                              : ChatMailAction.star,
                                          child: Row(
                                            children: [
                                              Icon(
                                                s.starred
                                                    ? Icons.star_outline
                                                    : Icons.star_rounded,
                                                size: 19,
                                                color: accent,
                                              ),
                                              const SizedBox(width: 10),
                                              Text(
                                                s.starred
                                                    ? trLocale('取消收藏', 'Unstar')
                                                    : trLocale('收藏邮件', 'Star'),
                                              ),
                                            ],
                                          ),
                                        ),
                                        PopupMenuItem(
                                          enabled: !s.isArchived,
                                          value: ChatMailAction.archive,
                                          child: Row(
                                            children: [
                                              const Icon(
                                                Icons.archive_outlined,
                                                size: 19,
                                                color: muted,
                                              ),
                                              const SizedBox(width: 10),
                                              Text(
                                                s.isArchived
                                                    ? trLocale('已归档', 'Archived')
                                                    : trLocale('归档邮件', 'Archive'),
                                              ),
                                            ],
                                          ),
                                        ),
                                        PopupMenuItem(
                                          value: ChatMailAction.spam,
                                          child: Row(
                                            children: [
                                              const Icon(
                                                Icons.report_gmailerrorred_outlined,
                                                size: 19,
                                                color: muted,
                                              ),
                                              const SizedBox(width: 10),
                                              Text(trLocale('标记垃圾邮件', 'Report spam')),
                                            ],
                                          ),
                                        ),
                                        PopupMenuItem(
                                          value: ChatMailAction.trash,
                                          child: Row(
                                            children: [
                                              const Icon(
                                                Icons.delete_outline,
                                                size: 19,
                                                color: muted,
                                              ),
                                              const SizedBox(width: 10),
                                              Text(trLocale('移入垃圾箱', 'Move to Trash')),
                                            ],
                                          ),
                                        ),
                                      ],
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (own) ...[
            const SizedBox(width: 10),
            ChatAvatar(label: trLocale('我', 'Me'), own: true),
          ],
        ],
      ),
    );
  }
}
