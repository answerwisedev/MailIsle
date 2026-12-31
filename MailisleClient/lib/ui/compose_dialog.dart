import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../app_state.dart';
import '../api_client.dart';
import '../draft_attachment.dart';
import '../draft_sync.dart';
import '../models.dart';
import '../offline_outbox.dart';
import '../platform/desktop_clipboard.dart';
import '../platform/desktop_file_drop.dart';
import 'draft_attachments.dart';
import 'theme.dart';

String normalizeReplySubject(String subject) {
  final trimmed = subject.trim();
  if (trimmed.isEmpty) return 'Re:';
  return RegExp(r'^re\s*:', caseSensitive: false).hasMatch(trimmed)
      ? trimmed
      : 'Re: $trimmed';
}

String normalizeForwardSubject(String subject) {
  final trimmed = subject.trim();
  if (trimmed.isEmpty) return 'Fwd:';
  return RegExp(r'^(fwd?|fw)\s*:', caseSensitive: false).hasMatch(trimmed)
      ? trimmed
      : 'Fwd: $trimmed';
}

({List<String> to, List<String> cc}) buildReplyAllRecipients(
  MailDetail detail,
  Iterable<String> ownAddresses,
) {
  final own = ownAddresses
      .map((e) => e.trim().toLowerCase())
      .where((e) => e.isNotEmpty)
      .toSet();
  final toSeen = <String>{};
  final to = <String>[];
  void addTo(String raw) {
    final addr = raw.trim();
    final key = addr.toLowerCase();
    if (addr.isEmpty || own.contains(key) || !toSeen.add(key)) return;
    to.add(addr);
  }

  final replyTargets = detail.summary.replyTo.isNotEmpty
      ? detail.summary.replyTo
      : [detail.summary.from];
  for (final item in replyTargets) {
    addTo(item.email);
  }
  for (final item in detail.to) {
    addTo(item.email);
  }
  if (to.isEmpty) {
    final fallback = detail.summary.from.email.trim();
    if (fallback.isNotEmpty) {
      to.add(fallback);
      toSeen.add(fallback.toLowerCase());
    }
  }

  final ccSeen = <String>{...toSeen};
  final cc = <String>[];
  for (final item in detail.cc) {
    final addr = item.email.trim();
    final key = addr.toLowerCase();
    if (addr.isEmpty || own.contains(key) || !ccSeen.add(key)) continue;
    cc.add(addr);
  }
  return (to: to, cc: cc);
}

String _formatIdentity(SenderIdentity id) =>
    id.name.trim().isNotEmpty ? '${id.name.trim()} <${id.email}>' : id.email;

String buildForwardBody(MailDetail detail) {
  final time = DateTime.fromMillisecondsSinceEpoch(detail.summary.receivedAt)
      .toLocal()
      .toString()
      .substring(0, 16);
  final headerLines = <String>[
    trLocale(
      '---------- 转发的邮件 ----------',
      '---------- Forwarded message ----------',
    ),
    trLocale(
      '发件人: ${_formatIdentity(detail.summary.from)}',
      'From: ${_formatIdentity(detail.summary.from)}',
    ),
    trLocale('时间: $time', 'Date: $time'),
    trLocale(
      '主题: ${detail.summary.subject}',
      'Subject: ${detail.summary.subject}',
    ),
    if (detail.to.isNotEmpty)
      trLocale(
        '收件人: ${detail.to.map(_formatIdentity).join(', ')}',
        'To: ${detail.to.map(_formatIdentity).join(', ')}',
      ),
    if (detail.cc.isNotEmpty)
      trLocale(
        '抄送: ${detail.cc.map(_formatIdentity).join(', ')}',
        'Cc: ${detail.cc.map(_formatIdentity).join(', ')}',
      ),
  ];
  return '\n\n${headerLines.join('\n')}\n\n${detail.bodyText}';
}

String composeBodyWithSignature(String signature, [String quote = '']) {
  final sig = signature.trim();
  if (sig.isEmpty) return quote;
  if (quote.isEmpty) return '\n\n-- \n$sig';
  return '\n\n-- \n$sig$quote';
}

final _attachmentIntentRe = RegExp(
  r'(?:附件|见附|附上|附带|附寄|\b(?:attached|attaching|attachment|attachments|enclosed|find\s+attached|see\s+attached|i(?:\x27ve|\s+have)\s+attached)\b)',
  caseSensitive: false,
);

/// Detects whether newly authored subject/body text mentions an attachment
/// when no files are attached. Strips quoted replies and signatures to avoid
/// false positives.
bool mentionsForgottenAttachment(
  String subject,
  String bodyText,
  bool hasAttachments,
) {
  if (hasAttachments) return false;
  final lines = bodyText.split(RegExp(r'\r?\n'));
  final authored = <String>[];
  for (final line in lines) {
    final trimmed = line.trim();
    if (trimmed == '--' ||
        RegExp(r'^-{2,}\s*(Original Message|Forwarded message|转发的邮件|转发邮件)\s*-{2,}$', caseSensitive: false).hasMatch(trimmed) ||
        RegExp(r'^—{2,}\s*(原始邮件|Original Message)\s*—{2,}$', caseSensitive: false).hasMatch(trimmed)) {
      break;
    }
    if (trimmed.startsWith('>')) continue;
    authored.add(line);
  }
  final combined = '$subject\n${authored.join('\n')}'.trim();
  if (combined.isEmpty) return false;
  return _attachmentIntentRe.hasMatch(combined);
}

const _consumerEmailDomains = <String>{
  'gmail.com',
  'googlemail.com',
  'outlook.com',
  'hotmail.com',
  'live.com',
  'msn.com',
  'icloud.com',
  'me.com',
  'mac.com',
  'qq.com',
  'foxmail.com',
  '163.com',
  '126.com',
  'yeah.net',
  'sina.com',
  'sohu.com',
  'aliyun.com',
  'yahoo.com',
  'yahoo.co.jp',
  'proton.me',
  'protonmail.com',
  'fastmail.com',
  'zoho.com',
  'gmx.com',
  'aol.com',
};

String? _extractEmailDomain(String raw) {
  final cleaned = raw.trim().toLowerCase();
  final at = cleaned.lastIndexOf('@');
  if (at <= 0 || at >= cleaned.length - 1) return null;
  final domain = cleaned.substring(at + 1).replaceAll(RegExp(r'[>\s,;]+$'), '');
  return domain.contains('.') ? domain : null;
}

({int count, List<String> domains}) detectExternalRecipients(
  String fromEmail,
  Iterable<String> recipients,
) {
  final ownDomain = _extractEmailDomain(fromEmail);
  if (ownDomain == null || _consumerEmailDomains.contains(ownDomain)) {
    return (count: 0, domains: const []);
  }
  final externalDomains = <String>{};
  var count = 0;
  for (final addr in recipients) {
    final d = _extractEmailDomain(addr);
    if (d == null || d == ownDomain) continue;
    count++;
    externalDomains.add(d);
  }
  return (count: count, domains: externalDomains.toList(growable: false));
}

final _slashTemplateRe = RegExp(r'(?:^|[\s\n])/([^\s/]{0,30})$');

String? extractSlashTemplateQuery(String bodyText) {
  final m = _slashTemplateRe.firstMatch(bodyText);
  return m?.group(1)?.toLowerCase();
}

Future<void> showCompose(
  BuildContext context, {
  MailDetail? reply,
  bool replyAll = false,
  MailDetail? forward,
  DraftSummary? draft,
  String? initialTo,
  String? initialSubject,
  String? initialBody,
}) async {
  final state = context.read<AppState>();
  if (state.accounts.isEmpty) {
    showError(context, trLocale('请先连接一个邮箱', 'Connect a mailbox first'));
    return;
  }
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => ComposeDialog(
      reply: reply,
      replyAll: replyAll,
      forward: forward,
      draft: draft,
      initialTo: initialTo,
      initialSubject: initialSubject,
      initialBody: initialBody,
    ),
  );
}

class ComposeDialog extends StatefulWidget {
  const ComposeDialog({
    super.key,
    this.reply,
    this.replyAll = false,
    this.forward,
    this.draft,
    this.initialTo,
    this.initialSubject,
    this.initialBody,
  });
  final MailDetail? reply;
  final bool replyAll;
  final MailDetail? forward;
  final DraftSummary? draft;
  final String? initialTo, initialSubject, initialBody;
  @override
  State<ComposeDialog> createState() => _ComposeDialogState();
}

class _ComposeDialogState extends State<ComposeDialog> {
  final _form = GlobalKey<FormState>();
  final _draftNotice = ValueNotifier<String?>(null);
  final _to = TextEditingController(),
      _cc = TextEditingController(),
      _bcc = TextEditingController(),
      _subject = TextEditingController(),
      _body = TextEditingController();
  late AppState _state;
  late String _scope;
  late DraftSync _draftSync;
  Timer? _saveTimer, _retryTimer, _contactTimer, _undoTimer;
  AppLifecycleListener? _lifecycle;
  String? _accountId, _from, _error, _status, _inReplyTo;
  String _requestId = const Uuid().v4();
  bool _busy = false,
      _bound = false,
      _restoring = false,
      _pickingAttachments = false,
      _loadingForwardAttachments = false,
      _showBcc = false,
      _richHtml = false,
      _previewMarkdown = false,
      _dragHovering = false;
  VoidCallback? _dropUnsub;
  int _undoSecondsLeft = 0;
  String? _activeRecipientField;
  List<ContactSuggestion> _contactSuggestions = const [];
  Json? _submitted;
  List<DraftAttachment> _attachments = [];
  String? _defaultSignatureOnly;
  final _forwardAbort = Completer<void>();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_bound) return;
    _bound = true;
    final state = context.read<AppState>();
    final reply = widget.reply;
    final forward = widget.forward;
    final source = reply ?? forward;
    _state = state;
    _scope = state.scope;
    _dropUnsub = subscribeDesktopFileDrop(
      onFilesDropped: _handleDroppedFiles,
      onDragHover: (hovering) {
        if (mounted && _dragHovering != hovering) {
          setState(() => _dragHovering = hovering);
        }
      },
    );
    if (state.templates.isEmpty) {
      unawaited(state.loadTemplates().catchError((_) {}));
    }
    final slot =
        widget.draft?.slot ??
        (reply != null
            ? '${widget.replyAll ? 'reply-all-draft' : 'reply-draft'}:${sha256.convert(utf8.encode('${reply.summary.accountId}|${reply.summary.id}'))}'
            : forward != null
            ? 'forward-draft:${sha256.convert(utf8.encode('${forward.summary.accountId}|${forward.summary.id}'))}'
            : 'draft');
    _draftSync = DraftSync(state, slot, selected: widget.draft);
    final a = source == null
        ? state.accounts.first
        : state.account(source.summary.accountId) ?? state.accounts.first;
    _accountId = a.id;
    _from = a.email;
    if (source != null) {
      _from =
          a.identities
              .where(
                (i) => source.to.any(
                  (r) => r.email.toLowerCase() == i.email.toLowerCase(),
                ),
              )
              .firstOrNull
              ?.email ??
          a.email;
    }
    final sig = state.signatureFor(a.id, _from);
    if (reply != null) {
      _inReplyTo = reply.messageId;
      if (widget.replyAll) {
        final recipients = buildReplyAllRecipients(reply, state.ownAddresses);
        _to.text = recipients.to.join(', ');
        _cc.text = recipients.cc.join(', ');
      } else {
        final replyTo = reply.summary.replyTo.isNotEmpty
            ? reply.summary.replyTo.first.email
            : reply.summary.from.email;
        _to.text = replyTo;
      }
      _subject.text = normalizeReplySubject(reply.summary.subject);
      final quote =
          '\n\n${trLocale('—— 原始邮件 ——', '—— Original Message ——')}\n> ${reply.bodyText.replaceAll('\n', '\n> ')}';
      _body.text = composeBodyWithSignature(sig, quote);
    } else if (forward != null) {
      _subject.text = normalizeForwardSubject(forward.summary.subject);
      _body.text = composeBodyWithSignature(sig, buildForwardBody(forward));
    } else if (widget.initialTo != null ||
        widget.initialSubject != null ||
        widget.initialBody != null) {
      if (widget.initialTo != null) _to.text = widget.initialTo!;
      if (widget.initialSubject != null) _subject.text = widget.initialSubject!;
      if (widget.initialBody != null) {
        _body.text = composeBodyWithSignature(sig, '\n\n${widget.initialBody!}');
      }
    } else if (sig.isNotEmpty) {
      _body.text = composeBodyWithSignature(sig);
      _defaultSignatureOnly = _body.text.trim();
    }
    _restoring = true;
    unawaited(_restoreDraft());
    _retryTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (_draftSync.needsSync) _scheduleSave();
    });
    _lifecycle = AppLifecycleListener(
      onInactive: _flush,
      onResume: () {
        if (_draftSync.needsSync) _flush();
      },
    );
  }

  Future<void> _restoreDraft() async {
    final state = context.read<AppState>();
    final route = ModalRoute.of(context);
    bool active() => mounted && route?.isActive != false;
    final scope = state.scope;
    final initialBody = _body.text, initialSubject = _subject.text;
    var previewing = false, resumeUpload = false;
    try {
      final snapshot = await _draftSync.restore(
        onPendingUpload: () {
          if (!active()) return;
          if (_restoring) {
            resumeUpload = true;
          } else {
            _scheduleSave();
          }
        },
        onTextPreview: (text) {
          if (!active()) return;
          previewing = true;
          if (text.subject case final subject?) _subject.text = subject;
          if (text.body case final body?) _body.text = body;
        },
      );
      if (!active()) return;
      if (snapshot == null || !state.authenticated || state.scope != scope) {
        if (previewing) {
          _subject.text = initialSubject;
          _body.text = initialBody;
        }
        if (widget.forward != null && state.authenticated && state.scope == scope) {
          unawaited(_loadForwardAttachments(widget.forward!));
        }
        return;
      }
      final saved = snapshot.data;
      final account = state.account(saved['accountId'] ?? '');
      if (account != null) {
        _accountId = account.id;
        _from = account.identities.any((i) => i.email == saved['from'])
            ? saved['from']
            : account.email;
      }
      _to.text = saved['toText'] ?? '';
      _cc.text = saved['ccText'] ?? '';
      _bcc.text = saved['bccText'] ?? '';
      if (_bcc.text.trim().isNotEmpty) _showBcc = true;
      _subject.text = saved['subject'] ?? '';
      _body.text = saved['bodyText'] ?? '';
      previewing = false;
      _requestId = saved['requestId'] ?? const Uuid().v4();
      _status = saved['status'];
      _submitted = saved['submitted'] as Json?;
      _inReplyTo = saved['inReplyTo'];
      _attachments = snapshot.files;
    } catch (error) {
      if (active()) {
        if (previewing) {
          _subject.text = initialSubject;
          _body.text = initialBody;
        }
        _error = trLocale('草稿读取失败：$error', 'Failed to load draft: $error');
      }
    } finally {
      if (active()) {
        _draftNotice.value = _draftSync.notice;
        setState(() => _restoring = false);
        if (resumeUpload) _scheduleSave();
      }
    }
  }

  Future<void> _loadForwardAttachments(MailDetail forward) async {
    final candidates = forward.attachments.where((a) => !a.inline).toList();
    if (candidates.isEmpty) return;
    if (mounted) setState(() => _loadingForwardAttachments = true);
    var totalBytes = _attachments.fold<int>(0, (sum, f) => sum + f.bytes.length);
    final loaded = <DraftAttachment>[];
    var skipped = 0;
    try {
      for (final att in candidates) {
        if (!mounted || _forwardAbort.isCompleted) return;
        if (_attachments.length + loaded.length >= maxSendAttachments) {
          skipped++;
          continue;
        }
        if (att.size > 0 && totalBytes + att.size > maxSendAttachmentBytes) {
          skipped++;
          continue;
        }
        try {
          final bytes = await _state.api.attachment(
            att.downloadMessageId ?? forward.summary.id,
            att.part,
            abortTrigger: _forwardAbort.future,
            rejectFileSize: (size) =>
                totalBytes + size > maxSendAttachmentBytes
                ? ApiFailure(
                    trLocale(
                      '附件总大小超出 10 MB 限制',
                      'Total attachment size exceeds 10 MB limit',
                    ),
                  )
                : null,
          );
          if (!mounted || _forwardAbort.isCompleted) return;
          if (totalBytes + bytes.length > maxSendAttachmentBytes) {
            skipped++;
            continue;
          }
          totalBytes += bytes.length;
          loaded.add(DraftAttachment(const Uuid().v4(), att.name, bytes));
        } catch (_) {
          skipped++;
        }
      }
      if (mounted && !_forwardAbort.isCompleted) {
        setState(() {
          if (loaded.isNotEmpty) {
            _attachments = [..._attachments, ...loaded];
          }
          if (skipped > 0) {
            _error = trLocale(
              '已携带 ${loaded.length} 个原附件，另有 $skipped 个附件因超过限制或读取失败未能附带。',
              'Attached ${loaded.length} original files; $skipped skipped due to size limit or read error.',
            );
          }
        });
        if (loaded.isNotEmpty) _scheduleSave();
      }
    } finally {
      if (mounted) setState(() => _loadingForwardAttachments = false);
    }
  }

  @override
  void dispose() {
    _dropUnsub?.call();
    _dropUnsub = null;
    if (!_forwardAbort.isCompleted) _forwardAbort.complete();
    if (_bound) _draftSync.cancelRestore();
    if (_saveTimer?.isActive == true && !_busy && !_restoring) {
      unawaited(_persist().catchError((Object _) {}));
    }
    _saveTimer?.cancel();
    _retryTimer?.cancel();
    _contactTimer?.cancel();
    _undoTimer?.cancel();
    _lifecycle?.dispose();
    _draftNotice.dispose();
    for (final c in [_to, _cc, _bcc, _subject, _body]) {
      c.dispose();
    }
    super.dispose();
  }

  List<String> _addresses(String value) => value
      .split(RegExp(r'[,，;；\n]+'))
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList();
  Json _draft() => {
    'accountId': _accountId,
    'from': _from,
    'toText': _to.text,
    'ccText': _cc.text,
    if (_bcc.text.trim().isNotEmpty) 'bccText': _bcc.text,
    'subject': _subject.text,
    'bodyText': _body.text,
    'requestId': _requestId,
    'status': _status,
    'submitted': _submitted,
    'inReplyTo': _inReplyTo,
  };

  void _queryContacts(String field, String value) {
    _activeRecipientField = field;
    final parts = value.split(RegExp(r'[,，;；]'));
    final trailing = parts.isEmpty ? '' : parts.last.trim();
    _contactTimer?.cancel();
    if (trailing.isEmpty) {
      if (_contactSuggestions.isNotEmpty) {
        setState(() => _contactSuggestions = const []);
      }
      return;
    }
    _contactTimer = Timer(const Duration(milliseconds: 140), () async {
      final results = await _state.searchContacts(query: trailing, limit: 6);
      if (!mounted || _activeRecipientField != field) return;
      setState(() => _contactSuggestions = results);
    });
  }

  void _pickContact(ContactSuggestion item) {
    final controller = switch (_activeRecipientField) {
      'cc' => _cc,
      'bcc' => _bcc,
      _ => _to,
    };
    final parts = controller.text.split(RegExp(r'[,，;；]'));
    final prefix = parts
        .take(parts.length > 1 ? parts.length - 1 : 0)
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (!prefix.any((e) => e.toLowerCase() == item.email.toLowerCase())) {
      prefix.add(item.email);
    }
    controller.text = '${prefix.join(', ')}, ';
    controller.selection = TextSelection.collapsed(
      offset: controller.text.length,
    );
    setState(() {
      _contactSuggestions = const [];
      _activeRecipientField = null;
    });
    _scheduleSave();
  }

  Widget _contactSuggestionsList(String field) {
    if (_activeRecipientField != field || _contactSuggestions.isEmpty) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Material(
        color: subtleBg(context),
        shape: RoundedRectangleBorder(
          side: BorderSide(color: borderLine(context)),
          borderRadius: BorderRadius.circular(10),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: [
            for (final item in _contactSuggestions)
              ListTile(
                dense: true,
                visualDensity: VisualDensity.compact,
                title: Text(
                  item.name.isNotEmpty
                      ? '${item.name} <${item.email}>'
                      : item.email,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12),
                ),
                trailing: Text(
                  item.category == 'PEOPLE'
                      ? trLocale('联系人', 'Contact')
                      : trLocale('通知', 'Alert'),
                  style: const TextStyle(fontSize: 10, color: muted),
                ),
                onTap: () => _pickContact(item),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _persist({bool waitForLookup = true}) async {
    if (_state.scope != _scope || _state.account(_accountId ?? '') == null) {
      return;
    }
    final bodyTrimmed = _body.text.trim();
    final hasBody =
        bodyTrimmed.isNotEmpty && bodyTrimmed != _defaultSignatureOnly;
    await _draftSync.save(
      _draft(),
      _attachments,
      waitForLookup: waitForLookup,
      meaningful:
          _attachments.isNotEmpty ||
          hasBody ||
          [
            _to,
            _cc,
            _bcc,
            _subject,
          ].any((controller) => controller.text.trim().isNotEmpty),
    );
    if (mounted) {
      _draftNotice.value = _draftSync.notice;
      if (_busy) setState(() {});
    }
  }

  void _scheduleSave() {
    if (_restoring || _busy) return;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 350), _flush);
  }

  void _flush() {
    if (_restoring || _busy || !mounted) return;
    _saveTimer?.cancel();
    unawaited(
      _persist(waitForLookup: false).catchError((Object error) {
        if (mounted) {
          setState(
            () => _error = trLocale(
              '草稿保存失败：$error',
              'Failed to save draft: $error',
            ),
          );
        }
      }),
    );
  }

  Future<void> _close() async {
    if (_restoring) {
      _draftSync.cancelRestore();
      Navigator.pop(context);
      return;
    }
    _saveTimer?.cancel();
    setState(() => _busy = true);
    try {
      await _persist();
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = trLocale(
            '草稿保存失败：$error',
            'Failed to save draft: $error',
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _discard() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(trLocale('放弃这封草稿？', 'Discard this draft?')),
        content: Text(
          trLocale(
            '这版草稿也会从其他设备移除。',
            'This draft will also be removed from other devices.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(trLocale('保留', 'Keep')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(trLocale('放弃草稿', 'Discard')),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    _saveTimer?.cancel();
    setState(() => _busy = true);
    try {
      await _draftSync.discard();
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _finish(Json result) async {
    _status = result['status'];
    if (_status == 'SENT') {
      await _draftSync.sent();
      if (!mounted || _state.scope != _scope) return;
      final account = _state.account(_accountId!);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            account?.saveSentCopy == true && result['sentCopySaved'] != true
                ? trLocale(
                    '邮件已提交，但额外的已发送副本未保存。请在原邮箱检查。',
                    'Email submitted, but the extra Sent copy was not saved. Check your original mailbox.',
                  )
                : trLocale('邮件已提交给发信服务器。', 'Email submitted to mail server.'),
          ),
        ),
      );
      Navigator.pop(context);
    } else {
      await _persist();
      if (mounted) setState(() {});
    }
  }

  void _handleDroppedFiles(List<DroppedAttachment> dropped) {
    if (!mounted ||
        _busy ||
        _restoring ||
        _status != null ||
        _undoSecondsLeft > 0 ||
        dropped.isEmpty) {
      return;
    }
    try {
      final updated = appendMemoryAttachments(_attachments, dropped);
      setState(() {
        _dragHovering = false;
        _attachments = updated;
        _error = null;
      });
      _scheduleSave();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text(
            trLocale(
              '已拖入 ${dropped.length} 个附件',
              'Added ${dropped.length} dropped attachment(s)',
            ),
          ),
        ),
      );
    } catch (error) {
      if (mounted) {
        setState(() => _dragHovering = false);
        showError(context, error);
      }
    }
  }

  void _swapSignatureIfUntouched(String? nextAccountId, String? nextFrom) {
    if (nextAccountId == null) return;
    final nextSig = _state.signatureFor(nextAccountId, nextFrom).trim();
    final currentBody = _body.text.trim();
    final prevDefault = _defaultSignatureOnly?.trim() ?? '';
    final untouched =
        currentBody.isEmpty ||
        (prevDefault.isNotEmpty && currentBody == prevDefault);
    final nextDefault = nextSig.isEmpty ? null : composeBodyWithSignature(nextSig).trim();
    _defaultSignatureOnly = nextDefault;
    if (untouched) {
      _body.text = nextSig.isEmpty ? '' : composeBodyWithSignature(nextSig);
      _body.selection = const TextSelection.collapsed(offset: 0);
    }
  }

  List<MailTemplateView> _matchingSlashTemplates(List<MailTemplateView> all) {
    if (all.isEmpty || _previewMarkdown) return const [];
    final q = extractSlashTemplateQuery(_body.text);
    if (q == null) return const [];
    return all
        .where((tpl) {
          if (q.isEmpty) return true;
          return tpl.name.toLowerCase().contains(q) ||
              tpl.shortcut.toLowerCase().contains(q) ||
              tpl.subject.toLowerCase().contains(q);
        })
        .take(5)
        .toList(growable: false);
  }

  void _applySlashTemplate(MailTemplateView tpl) {
    if (_subject.text.trim().isEmpty && tpl.subject.trim().isNotEmpty) {
      _subject.text = tpl.subject;
    }
    _body.text = _body.text.replaceFirst(RegExp(r'/[^\s/]{0,30}$'), tpl.bodyText);
    _body.selection = TextSelection.collapsed(offset: _body.text.length);
    setState(() {});
    _scheduleSave();
  }

  void _applyMarkdownFormat(String prefix, [String suffix = '', String placeholder = '']) {
    final text = _body.text;
    final sel = _body.selection;
    final start = sel.isValid ? sel.start.clamp(0, text.length) : text.length;
    final end = sel.isValid ? sel.end.clamp(0, text.length) : text.length;
    final selected = text.substring(start, end);
    final inner = selected.isEmpty ? placeholder : selected;
    final inserted = '$prefix$inner$suffix';
    final nextText = text.replaceRange(start, end, inserted);
    _body.value = TextEditingValue(
      text: nextText,
      selection: TextSelection(
        baseOffset: start + prefix.length,
        extentOffset: start + prefix.length + inner.length,
      ),
    );
    setState(() {
      _richHtml = true;
      _previewMarkdown = false;
    });
    _scheduleSave();
  }

  Future<bool> _confirmForgottenAttachmentIfNeeded() async {
    if (!mentionsForgottenAttachment(
      _subject.text,
      _body.text,
      _attachments.isNotEmpty,
    )) {
      return true;
    }
    final decision = await showDialog<String>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: Text(
          trLocale('似乎忘记添加附件？', 'Did you forget an attachment?'),
        ),
        content: Text(
          trLocale(
            '你在邮件中提到了附件，但当前尚未添加任何文件。',
            'You mentioned an attachment in your message, but no files are attached yet.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx, 'cancel'),
            child: Text(trLocale('取消', 'Cancel')),
          ),
          OutlinedButton.icon(
            onPressed: () => Navigator.pop(dialogCtx, 'attach'),
            icon: const Icon(Icons.attach_file, size: 16),
            label: Text(trLocale('添加附件', 'Attach file')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogCtx, 'send'),
            child: Text(trLocale('仍然发送', 'Send anyway')),
          ),
        ],
      ),
    );
    if (!mounted) return false;
    if (decision == 'attach') {
      unawaited(_addAttachments());
      return false;
    }
    return decision == 'send';
  }

  Future<void> _send() async {
    if (_busy ||
        _restoring ||
        _pickingAttachments ||
        _undoSecondsLeft > 0 ||
        _status != null ||
        !_form.currentState!.validate()) {
      return;
    }
    if (!await _confirmForgottenAttachmentIfNeeded()) return;
    if (!mounted) return;
    final choice = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(trLocale('发送这封邮件？', 'Send this email?')),
        content: Text(
          trLocale(
            '发件人：$_from\n收件人：${_addresses(_to.text).join('，')}'
            '${_addresses(_bcc.text).isEmpty ? '' : '\n密送：${_addresses(_bcc.text).join('，')}'}'
            '${_attachments.isEmpty ? '' : '\n附件：${_attachments.length} 个'}',
            'From: $_from\nTo: ${_addresses(_to.text).join(', ')}'
            '${_addresses(_bcc.text).isEmpty ? '' : '\nBcc: ${_addresses(_bcc.text).join(', ')}'}'
            '${_attachments.isEmpty ? '' : '\nAttachments: ${_attachments.length}'}',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(trLocale('继续编辑', 'Keep Editing')),
          ),
          OutlinedButton(
            onPressed: () => Navigator.pop(context, 'undo'),
            child: Text(trLocale('5秒后发送（可撤销）', 'Send in 5s (Undoable)')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, 'now'),
            child: Text(trLocale('发送', 'Send')),
          ),
        ],
      ),
    );
    if (choice == null || !mounted) return;
    if (choice == 'undo') {
      _startUndoCountdown();
      return;
    }
    await _dispatchSend();
  }

  void _startUndoCountdown() {
    _undoTimer?.cancel();
    setState(() {
      _undoSecondsLeft = 5;
      _error = null;
    });
    _undoTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_undoSecondsLeft <= 1) {
        timer.cancel();
        setState(() => _undoSecondsLeft = 0);
        unawaited(_dispatchSend());
      } else {
        setState(() => _undoSecondsLeft--);
      }
    });
  }

  void _cancelUndoCountdown() {
    _undoTimer?.cancel();
    setState(() => _undoSecondsLeft = 0);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          trLocale('已撤销发送，可继续编辑', 'Send cancelled. You can keep editing.'),
        ),
      ),
    );
  }

  Future<void> _dispatchSend() async {
    if (_busy || !mounted) return;
    final state = context.read<AppState>();
    final client = state.api, token = state.api.token;
    _saveTimer?.cancel();
    final message = <String, dynamic>{
      'requestId': _requestId,
      'accountId': _accountId,
      'from': _from,
      'to': _addresses(_to.text),
      'cc': _addresses(_cc.text),
      'bcc': _addresses(_bcc.text),
      'subject': _subject.text,
      'bodyText': _body.text,
      if (_richHtml && _body.text.trim().isNotEmpty)
        'bodyHtml': simpleMarkdownToHtml(_body.text),
      if (_inReplyTo != null &&
          RegExp(r'^<[^\s<>]+@[^\s<>]+>$').hasMatch(_inReplyTo!))
        'inReplyTo': _inReplyTo,
    };
    setState(() {
      _busy = true;
      _error = null;
    });
    var submitted = false;
    DraftSendReference? reference;
    try {
      reference = await _draftSync.prepare(_draft(), _attachments);
      if (reference != null) _requestId = reference.revision;
      _submitted = {
        ...message,
        'requestId': _requestId,
        if (reference != null) 'draftId': reference.id,
      };
      _status = 'SENDING';
      await _persist();
      if (!state.authenticated ||
          state.scope != _scope ||
          !identical(state.api, client) ||
          client.token != token ||
          state.account(_accountId!) == null) {
        throw ApiFailure(
          trLocale(
            '登录状态或发件邮箱已改变',
            'Sign-in session or sender mailbox changed',
          ),
        );
      }
      submitted = true;
      await _finish(await client.sendMail(_submitted!, _attachments));
    } catch (e) {
      // Preserve the request ID and frozen content after transport failures; never create an automatic resend.
      _status = !submitted || isPreSubmissionFailure(e, reference)
          ? 'FAILED'
          : 'UNKNOWN';
      _error = '$e';
      if (mounted && state.scope == _scope) {
        try {
          await _persist();
        } catch (_) {}
      }
      if (mounted) setState(() {});
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _queueOffline() async {
    if (_busy || !_form.currentState!.validate()) return;
    if (_attachments.isNotEmpty) {
      setState(
        () => _error = trLocale(
          '离线队列暂仅支持纯文本/HTML 邮件，含附件邮件请在联网后发送',
          'Offline outbox only supports text/HTML emails. Send emails with attachments once online.',
        ),
      );
      return;
    }
    final state = context.read<AppState>();
    final item = OfflineOutboxItem(
      requestId: _requestId,
      accountId: _accountId!,
      from: _from!,
      to: _addresses(_to.text),
      cc: _addresses(_cc.text),
      bcc: _addresses(_bcc.text),
      subject: _subject.text,
      bodyText: _body.text,
      bodyHtml: _richHtml && _body.text.trim().isNotEmpty
          ? simpleMarkdownToHtml(_body.text)
          : null,
      inReplyTo:
          _inReplyTo != null &&
              RegExp(r'^<[^\s<>]+@[^\s<>]+>$').hasMatch(_inReplyTo!)
          ? _inReplyTo
          : null,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    await state.enqueueOfflineMail(item);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(
          trLocale(
            '已加入离线发件箱，恢复网络后将自动投递',
            'Queued in offline outbox. Will send automatically when online.',
          ),
        ),
      ),
    );
    Navigator.pop(context);
  }

  String _localTzLabel([DateTime? dt]) {
    final offset = (dt ?? DateTime.now()).timeZoneOffset;
    if (offset.inMinutes == 0) return 'UTC';
    final sign = offset.inMinutes > 0 ? '+' : '-';
    final absMin = offset.inMinutes.abs();
    final h = absMin ~/ 60;
    final m = absMin % 60;
    return m == 0
        ? 'UTC$sign$h'
        : 'UTC$sign$h:${m.toString().padLeft(2, '0')}';
  }

  String _formatDateTimeWithTz(DateTime dt) {
    final local = dt.toLocal();
    return '${local.toString().substring(0, 16)} (${_localTzLabel(local)})';
  }

  Future<int?> _pickCustomDateTime(DateTime initial) async {
    final now = DateTime.now();
    final date = await showDatePicker(
      context: context,
      initialDate: initial.isAfter(now) ? initial : now,
      firstDate: DateTime(now.year, now.month, now.day),
      lastDate: now.add(const Duration(days: 365)),
    );
    if (date == null || !mounted) return null;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial),
    );
    if (time == null || !mounted) return null;
    final chosen = DateTime(
      date.year,
      date.month,
      date.day,
      time.hour,
      time.minute,
    );
    if (chosen.isBefore(DateTime.now().add(const Duration(seconds: 30)))) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            behavior: SnackBarBehavior.floating,
            content: Text(
              trLocale(
                '请选择晚于当前时间的发送时刻',
                'Please choose a future delivery time',
              ),
            ),
          ),
        );
      }
      return null;
    }
    return chosen.millisecondsSinceEpoch;
  }

  Future<void> _scheduleSend() async {
    if (_busy ||
        _restoring ||
        _pickingAttachments ||
        _undoSecondsLeft > 0 ||
        _status != null ||
        !_form.currentState!.validate()) {
      return;
    }
    if (!await _confirmForgottenAttachmentIfNeeded()) return;
    if (!mounted) return;
    final now = DateTime.now();
    final inOneHour = now.add(const Duration(hours: 1));
    var tonight = DateTime(now.year, now.month, now.day, 18);
    if (tonight.isBefore(now.add(const Duration(minutes: 2)))) {
      tonight = tonight.add(const Duration(days: 1));
    }
    final tomorrowMorning = DateTime(now.year, now.month, now.day + 1, 9);
    final daysUntilMonday = (DateTime.monday - now.weekday + 7) % 7;
    final nextMonday = DateTime(
      now.year,
      now.month,
      now.day + (daysUntilMonday == 0 ? 7 : daysUntilMonday),
      9,
    );
    final tz = _localTzLabel(now);
    final picked = await showDialog<int>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Row(
          children: [
            Expanded(child: Text(trLocale('定时发送', 'Schedule Send'))),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: softAccentBg(dialogContext),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                tz,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: accentColor(dialogContext),
                ),
              ),
            ),
          ],
        ),
        children: [
          SimpleDialogOption(
            onPressed: () =>
                Navigator.pop(dialogContext, inOneHour.millisecondsSinceEpoch),
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.schedule_rounded, size: 18),
              title: Text(trLocale('1 小时后', 'In 1 hour')),
              subtitle: Text(_formatDateTimeWithTz(inOneHour)),
            ),
          ),
          SimpleDialogOption(
            onPressed: () =>
                Navigator.pop(dialogContext, tonight.millisecondsSinceEpoch),
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.nights_stay_outlined, size: 18),
              title: Text(trLocale('今晚 18:00', 'Tonight 18:00')),
              subtitle: Text(_formatDateTimeWithTz(tonight)),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(
              dialogContext,
              tomorrowMorning.millisecondsSinceEpoch,
            ),
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.wb_sunny_outlined, size: 18),
              title: Text(trLocale('明早 09:00', 'Tomorrow 09:00')),
              subtitle: Text(_formatDateTimeWithTz(tomorrowMorning)),
            ),
          ),
          SimpleDialogOption(
            onPressed: () =>
                Navigator.pop(dialogContext, nextMonday.millisecondsSinceEpoch),
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.date_range_outlined, size: 18),
              title: Text(trLocale('下周一 09:00', 'Next Monday 09:00')),
              subtitle: Text(_formatDateTimeWithTz(nextMonday)),
            ),
          ),
          const Divider(height: 12),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialogContext, -1),
            child: ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.edit_calendar_outlined, size: 18),
              title: Text(trLocale('自定义日期与时间…', 'Pick custom date & time…')),
              subtitle: Text(trLocale('按本地时区 ($tz)', 'Using local time ($tz)')),
            ),
          ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    final sendAt = picked == -1
        ? await _pickCustomDateTime(tomorrowMorning)
        : picked;
    if (sendAt == null || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final message = <String, dynamic>{
        'requestId': _requestId,
        'accountId': _accountId,
        'from': _from,
        'to': _addresses(_to.text),
        'cc': _addresses(_cc.text),
        'bcc': _addresses(_bcc.text),
        'subject': _subject.text,
        'bodyText': _body.text,
        if (_richHtml && _body.text.trim().isNotEmpty)
          'bodyHtml': simpleMarkdownToHtml(_body.text),
        if (_inReplyTo != null &&
            RegExp(r'^<[^\s<>]+@[^\s<>]+>$').hasMatch(_inReplyTo!))
          'inReplyTo': _inReplyTo,
      };
      await _state.scheduleSend(message, sendAt, _attachments);
      await _draftSync.sent();
      if (!mounted) return;
      final when = _formatDateTimeWithTz(
        DateTime.fromMillisecondsSinceEpoch(sendAt),
      );
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            trLocale('已设定定时发送（$when）', 'Scheduled to send ($when)'),
          ),
        ),
      );
      Navigator.pop(context);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _addAttachments() async {
    setState(() => _pickingAttachments = true);
    try {
      final files = await pickDraftAttachments(_attachments);
      if (mounted) {
        _attachments = files;
        _scheduleSave();
      }
    } catch (error) {
      if (mounted) showError(context, error);
    } finally {
      if (mounted) setState(() => _pickingAttachments = false);
    }
  }

  Future<void> _pasteClipboardAttachments({bool quietIfEmpty = false}) async {
    if (_pickingAttachments || _busy || _restoring || _status != null) return;
    setState(() => _pickingAttachments = true);
    try {
      final items = await readDesktopClipboardAttachments();
      if (!mounted) return;
      if (items.isEmpty) {
        if (!quietIfEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                trLocale(
                  '剪贴板中没有可粘贴的图片或文件',
                  'No image or file found on clipboard',
                ),
              ),
            ),
          );
        }
        return;
      }
      final updated = appendMemoryAttachments(_attachments, items);
      setState(() => _attachments = updated);
      _scheduleSave();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            trLocale(
              '已从剪贴板添加 ${items.length} 个附件',
              'Added ${items.length} attachment(s) from clipboard',
            ),
          ),
        ),
      );
    } catch (error) {
      if (mounted) showError(context, error);
    } finally {
      if (mounted) setState(() => _pickingAttachments = false);
    }
  }

  KeyEventResult _handleComposeKeyEvent(KeyEvent event, bool locked) {
    if (locked || event is! KeyDownEvent) return KeyEventResult.ignored;
    final hw = HardwareKeyboard.instance;
    final primaryMod = (hw.isControlPressed || hw.isMetaPressed) && !hw.isAltPressed;
    if (!primaryMod) return KeyEventResult.ignored;

    if (!hw.isShiftPressed &&
        (event.logicalKey == LogicalKeyboardKey.enter ||
            event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
      unawaited(_send());
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyV &&
        hasNativeClipboardImageOrFiles()) {
      unawaited(_pasteClipboardAttachments(quietIfEmpty: true));
      return KeyEventResult.handled;
    }
    if (_richHtml && !_previewMarkdown && !hw.isShiftPressed) {
      if (event.logicalKey == LogicalKeyboardKey.keyB) {
        _applyMarkdownFormat('**', '**', trLocale('粗体', 'bold'));
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.keyI) {
        _applyMarkdownFormat('*', '*', trLocale('斜体', 'italic'));
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  Future<void> _check() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _finish(
        await context.read<AppState>().api.request('GET', '/send/$_requestId')
            as Json,
      );
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final accounts = context.select((AppState state) => state.accounts);
    final account = _state.account(_accountId ?? '') ?? accounts.firstOrNull;
    if (account == null) {
      return AlertDialog(
        content: Text(trLocale('请先连接一个邮箱', 'Connect a mailbox first')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(trLocale('关闭', 'Close')),
          ),
        ],
      );
    }
    final waiting =
        _busy ||
        _restoring ||
        _pickingAttachments ||
        _loadingForwardAttachments ||
        _undoSecondsLeft > 0;
    final locked = _status != null || waiting;
    final height = MediaQuery.sizeOf(context).height;
    return PopScope(
      canPop: false,
      child: Focus(
        onKeyEvent: (_, event) => _handleComposeKeyEvent(event, locked),
        child: Dialog(
        insetPadding: const EdgeInsets.all(16),
        child: SizedBox(
          width: 800,
          height: (height - 48).clamp(420, 850),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 18, 14, 12),
                child: Row(
                  children: [
                    const Icon(Icons.edit_outlined, color: accent),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        widget.forward != null
                            ? trLocale('转发邮件', 'Forward Email')
                            : widget.reply != null
                            ? (widget.replyAll
                                  ? trLocale('回复全部', 'Reply All')
                                  : trLocale('回复邮件', 'Reply'))
                            : trLocale('写一封邮件', 'Compose Email'),
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      tooltip: _restoring
                          ? trLocale('关闭写信窗口', 'Close composer')
                          : trLocale('保存草稿并关闭', 'Save draft & close'),
                      onPressed: _busy || _pickingAttachments ? null : _close,
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              ),
              const Divider(),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(24),
                  child: Form(
                    key: _form,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        DropdownButtonFormField<String>(
                          key: ValueKey(account.id),
                          initialValue: account.id,
                          decoration: InputDecoration(
                            labelText: trLocale('发信账户', 'Account'),
                          ),
                          items: accounts
                              .map(
                                (a) => DropdownMenuItem(
                                  value: a.id,
                                  child: Text(a.name),
                                ),
                              )
                              .toList(),
                          onChanged: locked
                              ? null
                              : (id) {
                                  setState(() {
                                    _accountId = id;
                                    _from = _state.account(id!)!.email;
                                  });
                                  _scheduleSave();
                                },
                        ),
                        const SizedBox(height: 12),
                        DropdownButtonFormField<String>(
                          key: ValueKey('${account.id}:$_from'),
                          initialValue:
                              account.identities.any((i) => i.email == _from)
                              ? _from
                              : account.email,
                          isExpanded: true,
                          decoration: InputDecoration(
                            labelText: trLocale('发件人', 'From'),
                          ),
                          items: account.identities
                              .map(
                                (i) => DropdownMenuItem(
                                  value: i.email,
                                  child: Text(
                                    i.email,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              )
                              .toList(),
                          onChanged: locked
                              ? null
                              : (v) {
                                  setState(() {
                                    _from = v;
                                    _swapSignatureIfUntouched(_accountId, v);
                                  });
                                  _scheduleSave();
                                },
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          controller: _to,
                          onChanged: (value) {
                            _scheduleSave();
                            _queryContacts('to', value);
                          },
                          enabled: !locked,
                          decoration: InputDecoration(
                            labelText: trLocale('收件人', 'To'),
                            hintText: trLocale(
                              '多个地址用逗号分隔，输入可匹配联系人',
                              'Separate addresses with commas; type to match contacts',
                            ),
                            suffixIcon: _showBcc
                                ? null
                                : TextButton(
                                    onPressed: locked
                                        ? null
                                        : () => setState(() => _showBcc = true),
                                    child: Text(
                                      trLocale('+ 密送', '+ Bcc'),
                                      style: const TextStyle(fontSize: 12),
                                    ),
                                  ),
                          ),
                          validator: (v) => _addresses(v ?? '').isEmpty
                              ? trLocale('请填写收件人', 'Enter at least one recipient')
                              : null,
                        ),
                        _contactSuggestionsList('to'),
                        const SizedBox(height: 12),
                        TextFormField(
                          controller: _cc,
                          onChanged: (value) {
                            _scheduleSave();
                            _queryContacts('cc', value);
                          },
                          enabled: !locked,
                          decoration: InputDecoration(
                            labelText: trLocale('抄送（可选）', 'Cc (optional)'),
                          ),
                        ),
                        _contactSuggestionsList('cc'),
                        if (_showBcc) ...[
                          const SizedBox(height: 12),
                          TextFormField(
                            controller: _bcc,
                            onChanged: (value) {
                              _scheduleSave();
                              _queryContacts('bcc', value);
                            },
                            enabled: !locked,
                            decoration: InputDecoration(
                              labelText: trLocale(
                                '密送 Bcc（可选）',
                                'Bcc (optional)',
                              ),
                            ),
                          ),
                          _contactSuggestionsList('bcc'),
                        ],
                        ListenableBuilder(
                          listenable: Listenable.merge([_to, _cc, _bcc]),
                          builder: (ctx, _) {
                            final ext = detectExternalRecipients(
                              _from ?? account.email,
                              [
                                ..._addresses(_to.text),
                                ..._addresses(_cc.text),
                                ..._addresses(_bcc.text),
                              ],
                            );
                            if (ext.count == 0) return const SizedBox.shrink();
                            return Container(
                              margin: const EdgeInsets.only(top: 10),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 7,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFFFDF9EE),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: const Color(0xFFE5D2A4),
                                ),
                              ),
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.info_outline_rounded,
                                    size: 16,
                                    color: Color(0xFF6E5214),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      trLocale(
                                        '包含 ${ext.count} 个外部域名收件人：${ext.domains.take(3).join('、')}',
                                        'Includes ${ext.count} external recipient(s): ${ext.domains.take(3).join(', ')}',
                                      ),
                                      style: const TextStyle(
                                        fontSize: 12,
                                        color: Color(0xFF6E5214),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          controller: _subject,
                          onChanged: (_) => _scheduleSave(),
                          enabled: !locked,
                          maxLength: 998,
                          decoration: InputDecoration(
                            labelText: trLocale('主题', 'Subject'),
                            counterText: '',
                          ),
                        ),
                        const SizedBox(height: 14),
                        if (_dragHovering)
                          Container(
                            width: double.infinity,
                            margin: const EdgeInsets.only(bottom: 10),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 10,
                            ),
                            decoration: BoxDecoration(
                              color: softAccentBg(context),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: accentColor(context),
                                width: 1.5,
                              ),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.file_upload_outlined,
                                  size: 18,
                                  color: accentColor(context),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  trLocale(
                                    '松开鼠标即可添加为邮件附件',
                                    'Drop files here to attach',
                                  ),
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: accentColor(context),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        if (_richHtml)
                          Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: subtleBg(context),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: borderLine(context)),
                            ),
                            child: Wrap(
                              spacing: 2,
                              runSpacing: 2,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                IconButton(
                                  tooltip: trLocale('粗体 (**文字**)', 'Bold'),
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.format_bold, size: 18),
                                  onPressed: locked
                                      ? null
                                      : () => _applyMarkdownFormat(
                                          '**',
                                          '**',
                                          trLocale('粗体文字', 'bold'),
                                        ),
                                ),
                                IconButton(
                                  tooltip: trLocale('斜体 (*文字*)', 'Italic'),
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.format_italic, size: 18),
                                  onPressed: locked
                                      ? null
                                      : () => _applyMarkdownFormat(
                                          '*',
                                          '*',
                                          trLocale('斜体文字', 'italic'),
                                        ),
                                ),
                                IconButton(
                                  tooltip: trLocale('列表 (- 项目)', 'Bullet list'),
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(
                                    Icons.format_list_bulleted,
                                    size: 18,
                                  ),
                                  onPressed: locked
                                      ? null
                                      : () => _applyMarkdownFormat(
                                          '\n- ',
                                          '',
                                          trLocale('列表项', 'List item'),
                                        ),
                                ),
                                IconButton(
                                  tooltip: trLocale('引用 (> 内容)', 'Quote'),
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(
                                    Icons.format_quote_outlined,
                                    size: 18,
                                  ),
                                  onPressed: locked
                                      ? null
                                      : () => _applyMarkdownFormat(
                                          '\n> ',
                                          '',
                                          trLocale('引用内容', 'Quote'),
                                        ),
                                ),
                                IconButton(
                                  tooltip: trLocale('行内代码 (`code`)', 'Inline code'),
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.code_rounded, size: 18),
                                  onPressed: locked
                                      ? null
                                      : () => _applyMarkdownFormat('`', '`', 'code'),
                                ),
                                IconButton(
                                  tooltip: trLocale('插入链接', 'Insert link'),
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.link_rounded, size: 18),
                                  onPressed: locked
                                      ? null
                                      : () => _applyMarkdownFormat(
                                          '[',
                                          '](https://)',
                                          trLocale('链接文字', 'link'),
                                        ),
                                ),
                                const SizedBox(width: 6),
                                ChoiceChip(
                                  visualDensity: VisualDensity.compact,
                                  label: Text(
                                    _previewMarkdown
                                        ? trLocale('返回编辑', 'Edit')
                                        : trLocale('预览排版', 'Preview'),
                                    style: const TextStyle(fontSize: 11),
                                  ),
                                  selected: _previewMarkdown,
                                  onSelected: (v) =>
                                      setState(() => _previewMarkdown = v),
                                ),
                              ],
                            ),
                          ),
                        if (_richHtml && _previewMarkdown)
                          Container(
                            width: double.infinity,
                            constraints: const BoxConstraints(minHeight: 200),
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: subtleBg(context),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: borderLine(context)),
                            ),
                            child: _body.text.trim().isEmpty
                                ? Text(
                                    trLocale('暂无正文内容', 'No content to preview'),
                                    style: const TextStyle(color: muted),
                                  )
                                : HtmlWidget(simpleMarkdownToHtml(_body.text)),
                          )
                        else
                          TextFormField(
                            controller: _body,
                            onChanged: (_) {
                              setState(() {});
                              _scheduleSave();
                            },
                            enabled: !locked,
                            minLines: 10,
                            maxLines: null,
                            maxLength: 200000,
                            decoration: InputDecoration(
                              hintText: trLocale(
                                '从这里开始写下你的消息…',
                                'Write your message here…',
                              ),
                              counterText: '',
                              alignLabelWithHint: true,
                            ),
                          ),
                        ListenableBuilder(
                          listenable: _body,
                          builder: (ctx, _) {
                            final tpls = ctx.select((AppState s) => s.templates);
                            final matches = _matchingSlashTemplates(tpls);
                            if (matches.isEmpty) return const SizedBox.shrink();
                            return Container(
                              margin: const EdgeInsets.only(top: 6),
                              decoration: BoxDecoration(
                                color: softAccentBg(ctx),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(color: borderLine(ctx)),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(10, 6, 10, 2),
                                    child: Text(
                                      trLocale(
                                        '快捷模板 (/)：点击插入',
                                        'Quick template (/): tap to insert',
                                      ),
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: accentColor(ctx),
                                      ),
                                    ),
                                  ),
                                  for (final tpl in matches)
                                    ListTile(
                                      dense: true,
                                      visualDensity: VisualDensity.compact,
                                      title: Text(
                                        tpl.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontSize: 12),
                                      ),
                                      trailing: tpl.shortcut.isEmpty
                                          ? null
                                          : Text(
                                              '/${tpl.shortcut}',
                                              style: const TextStyle(
                                                fontSize: 11,
                                                fontFamily: 'monospace',
                                                color: muted,
                                              ),
                                            ),
                                      onTap: () => _applySlashTemplate(tpl),
                                    ),
                                ],
                              ),
                            );
                          },
                        ),
                        Row(
                          children: [
                            TextButton.icon(
                              onPressed:
                                  locked ||
                                      _attachments.length >= maxSendAttachments
                                  ? null
                                  : _addAttachments,
                              icon: const Icon(Icons.attach_file),
                              label: Text(trLocale('添加附件', 'Attach')),
                            ),
                            if (supportsDesktopClipboardAttachmentPaste)
                              TextButton.icon(
                                onPressed:
                                    locked ||
                                        _attachments.length >=
                                            maxSendAttachments
                                    ? null
                                    : () => _pasteClipboardAttachments(),
                                icon: const Icon(
                                  Icons.content_paste_go_rounded,
                                  size: 18,
                                ),
                                label: Text(
                                  trLocale('粘贴截图', 'Paste image'),
                                ),
                              ),
                            const Spacer(),
                            FilterChip(
                              label: Text(
                                trLocale('富文本排版', 'Rich formatting'),
                                style: const TextStyle(fontSize: 12),
                              ),
                              visualDensity: VisualDensity.compact,
                              selected: _richHtml,
                              onSelected: locked
                                  ? null
                                  : (v) => setState(() {
                                      _richHtml = v;
                                      if (!v) _previewMarkdown = false;
                                    }),
                            ),
                          ],
                        ),
                        if (_richHtml)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Text(
                              trLocale(
                                '支持 **粗体**、*斜体*、- 列表、> 引用、[文字](https://...)，发送时自动附带安全 HTML 版本。',
                                'Supports **bold**, *italic*, - lists, > quotes, [text](https://...). A sanitized HTML version is included on send.',
                              ),
                              style: const TextStyle(fontSize: 11, color: muted),
                            ),
                          ),
                        if (_loadingForwardAttachments)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Text(
                              trLocale(
                                '正在携带原邮件附件…',
                                'Attaching original files…',
                              ),
                              style: const TextStyle(fontSize: 12, color: muted),
                            ),
                          ),
                        if (_attachments.isNotEmpty)
                          DraftAttachmentChips(
                            files: _attachments,
                            onRemove: locked
                                ? null
                                : (file) {
                                    setState(
                                      () => _attachments = _attachments
                                          .where((item) => item.id != file.id)
                                          .toList(),
                                    );
                                    _scheduleSave();
                                  },
                          ),
                        ValueListenableBuilder<String?>(
                          valueListenable: _draftNotice,
                          builder: (_, notice, _) => notice == null
                              ? const SizedBox.shrink()
                              : Text(
                                  notice,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: muted,
                                  ),
                                ),
                        ),
                        if (_status != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 18),
                            child: Container(
                              padding: const EdgeInsets.all(16),
                              decoration: BoxDecoration(
                                color: warningBg(context),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Text(
                                _status == 'FAILED'
                                    ? trLocale(
                                        '发信服务器尚未接受邮件。可以修改后重新发送。',
                                        'The mail server did not accept this message. You can edit and retry.',
                                      )
                                    : trLocale(
                                        '发送状态：$_status。请查询状态并检查原邮箱，避免重复发送。',
                                        'Delivery status: $_status. Check status and your mailbox to avoid duplicates.',
                                      ),
                              ),
                            ),
                          ),
                        if (_error != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Text(
                              _error!,
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.error,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
              if (_undoSecondsLeft > 0)
                Container(
                  width: double.infinity,
                  color: softAccentBg(context),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          trLocale(
                            '将在 $_undoSecondsLeft 秒后发送（尚未提交发信服务器）',
                            'Sending in $_undoSecondsLeft s (not yet submitted)',
                          ),
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: accent,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: _cancelUndoCountdown,
                        child: Text(trLocale('撤销发送', 'Undo')),
                      ),
                      const SizedBox(width: 6),
                      FilledButton(
                        onPressed: () {
                          _undoTimer?.cancel();
                          setState(() => _undoSecondsLeft = 0);
                          unawaited(_dispatchSend());
                        },
                        child: Text(trLocale('立即发送', 'Send Now')),
                      ),
                    ],
                  ),
                ),
              const Divider(),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 22,
                  vertical: 16,
                ),
                child: Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  alignment: WrapAlignment.end,
                  children: [
                    Selector<AppState, List<MailTemplateView>>(
                      selector: (_, s) => s.templates,
                      builder: (_, templates, _) => templates.isEmpty
                          ? const SizedBox.shrink()
                          : PopupMenuButton<MailTemplateView>(
                              tooltip: trLocale('插入常用模板', 'Insert template'),
                              enabled: !waiting,
                              onSelected: (tpl) {
                                if (_subject.text.trim().isEmpty &&
                                    tpl.subject.isNotEmpty) {
                                  _subject.text = tpl.subject;
                                }
                                final cur = _body.text;
                                _body.text = cur.trim().isEmpty
                                    ? tpl.bodyText
                                    : '$cur\n\n${tpl.bodyText}';
                                _scheduleSave();
                              },
                              itemBuilder: (_) => [
                                for (final tpl in templates)
                                  PopupMenuItem(
                                    value: tpl,
                                    child: Text(tpl.name),
                                  ),
                              ],
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(
                                      Icons.description_outlined,
                                      size: 18,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(trLocale('模板', 'Templates')),
                                  ],
                                ),
                              ),
                            ),
                    ),
                    TextButton.icon(
                      onPressed: waiting ? null : _discard,
                      icon: const Icon(Icons.delete_outline),
                      label: Text(trLocale('放弃草稿', 'Discard')),
                    ),
                    TextButton(
                      onPressed: waiting ? null : _close,
                      child: Text(trLocale('保存并关闭', 'Save & Close')),
                    ),
                    if (_status == 'FAILED' && _attachments.isEmpty)
                      OutlinedButton.icon(
                        onPressed: _busy ? null : _queueOffline,
                        icon: const Icon(Icons.outbox_rounded, size: 18),
                        label: Text(trLocale('存入离线发件箱', 'Save to Outbox')),
                      ),
                    if (_status == 'FAILED')
                      OutlinedButton(
                        onPressed: _busy
                            ? null
                            : () => setState(() {
                                _status = null;
                                _requestId = const Uuid().v4();
                                _submitted = null;
                                _draftSync.retrySend();
                              }),
                        child: Text(trLocale('修改后重试', 'Edit & Retry')),
                      ),
                    if (_status != null)
                      FilledButton.icon(
                        onPressed: _busy ? null : _check,
                        icon: const Icon(Icons.sync),
                        label: Text(trLocale('查询发送状态', 'Check Status')),
                      )
                    else ...[
                      if (_state.offline && _attachments.isEmpty)
                        OutlinedButton.icon(
                          onPressed: waiting ? null : _queueOffline,
                          icon: const Icon(Icons.outbox_rounded, size: 18),
                          label: Text(trLocale('离线队列发送', 'Queue Offline')),
                        ),
                      OutlinedButton.icon(
                        onPressed: waiting ? null : _scheduleSend,
                        icon: const Icon(Icons.schedule_send_outlined, size: 18),
                        label: Text(trLocale('定时发送', 'Schedule')),
                      ),
                      FilledButton.icon(
                        onPressed: waiting ? null : _send,
                        icon: const Icon(Icons.send_outlined),
                        label: Text(trLocale('发送邮件', 'Send')),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      ),
    );
  }
}
