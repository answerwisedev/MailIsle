import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../app_state.dart';
import '../api_client.dart';
import '../draft_attachment.dart';
import '../draft_sync.dart';
import '../models.dart';
import '../offline_outbox.dart';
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
    '---------- 转发的邮件 ----------',
    '发件人: ${_formatIdentity(detail.summary.from)}',
    '时间: $time',
    '主题: ${detail.summary.subject}',
    if (detail.to.isNotEmpty)
      '收件人: ${detail.to.map(_formatIdentity).join(', ')}',
    if (detail.cc.isNotEmpty)
      '抄送: ${detail.cc.map(_formatIdentity).join(', ')}',
  ];
  return '\n\n${headerLines.join('\n')}\n\n${detail.bodyText}';
}

String composeBodyWithSignature(String signature, [String quote = '']) {
  final sig = signature.trim();
  if (sig.isEmpty) return quote;
  if (quote.isEmpty) return '\n\n-- \n$sig';
  return '\n\n-- \n$sig$quote';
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
    showError(context, '请先连接一个邮箱');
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
      _richHtml = false;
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
          '\n\n—— 原始邮件 ——\n> ${reply.bodyText.replaceAll('\n', '\n> ')}';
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
        _error = '草稿读取失败：$error';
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
                ? const ApiFailure('附件总大小超出 10 MB 限制')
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
            _error = '已携带 ${loaded.length} 个原附件，另有 $skipped 个附件因超过限制或读取失败未能附带。';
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
                  item.category == 'PEOPLE' ? '联系人' : '通知',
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
        if (mounted) setState(() => _error = '草稿保存失败：$error');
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
      if (mounted) setState(() => _error = '草稿保存失败：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _discard() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('放弃这封草稿？'),
        content: const Text('这版草稿也会从其他设备移除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('保留'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('放弃草稿'),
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
                ? '邮件已提交，但额外的已发送副本未保存。请在原邮箱检查。'
                : '邮件已提交给发信服务器。',
          ),
        ),
      );
      Navigator.pop(context);
    } else {
      await _persist();
      if (mounted) setState(() {});
    }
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
    final choice = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('发送这封邮件？'),
        content: Text(
          '发件人：$_from\n收件人：${_addresses(_to.text).join('，')}'
          '${_addresses(_bcc.text).isEmpty ? '' : '\n密送：${_addresses(_bcc.text).join('，')}'}'
          '${_attachments.isEmpty ? '' : '\n附件：${_attachments.length} 个'}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('继续编辑'),
          ),
          OutlinedButton(
            onPressed: () => Navigator.pop(context, 'undo'),
            child: const Text('5秒后发送（可撤销）'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, 'now'),
            child: const Text('发送'),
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
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('已撤销发送，可继续编辑')));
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
        throw const ApiFailure('登录状态或发件邮箱已改变');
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
      setState(() => _error = '离线队列暂仅支持纯文本/HTML 邮件，含附件邮件请在联网后发送');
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
      const SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text('已加入离线发件箱，恢复网络后将自动投递'),
      ),
    );
    Navigator.pop(context);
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
    final now = DateTime.now();
    var tonight = DateTime(now.year, now.month, now.day, 18);
    if (tonight.isBefore(now.add(const Duration(minutes: 2)))) {
      tonight = tonight.add(const Duration(days: 1));
    }
    final tomorrowMorning = DateTime(now.year, now.month, now.day + 1, 9);
    final sendAt = await showDialog<int>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('定时发送'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(
              dialogContext,
              now.add(const Duration(hours: 1)).millisecondsSinceEpoch,
            ),
            child: const Text('1 小时后'),
          ),
          SimpleDialogOption(
            onPressed: () =>
                Navigator.pop(dialogContext, tonight.millisecondsSinceEpoch),
            child: const Text('今晚 18:00'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(
              dialogContext,
              tomorrowMorning.millisecondsSinceEpoch,
            ),
            child: const Text('明早 09:00'),
          ),
        ],
      ),
    );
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
      final when = DateTime.fromMillisecondsSinceEpoch(
        sendAt,
      ).toLocal().toString().substring(0, 16);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已设定定时发送（$when）')));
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
        content: const Text('请先连接一个邮箱'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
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
                            ? '转发邮件'
                            : widget.reply != null
                            ? (widget.replyAll ? '回复全部' : '回复邮件')
                            : '写一封邮件',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      tooltip: _restoring ? '关闭写信窗口' : '保存草稿并关闭',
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
                          decoration: const InputDecoration(labelText: '发信账户'),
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
                          decoration: const InputDecoration(labelText: '发件人'),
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
                                  setState(() => _from = v);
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
                            labelText: '收件人',
                            hintText: '多个地址用逗号分隔，输入可匹配联系人',
                            suffixIcon: _showBcc
                                ? null
                                : TextButton(
                                    onPressed: locked
                                        ? null
                                        : () => setState(() => _showBcc = true),
                                    child: const Text(
                                      '+ 密送',
                                      style: TextStyle(fontSize: 12),
                                    ),
                                  ),
                          ),
                          validator: (v) =>
                              _addresses(v ?? '').isEmpty ? '请填写收件人' : null,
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
                          decoration: const InputDecoration(
                            labelText: '抄送（可选）',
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
                            decoration: const InputDecoration(
                              labelText: '密送 Bcc（可选）',
                            ),
                          ),
                          _contactSuggestionsList('bcc'),
                        ],
                        const SizedBox(height: 12),
                        TextFormField(
                          controller: _subject,
                          onChanged: (_) => _scheduleSave(),
                          enabled: !locked,
                          maxLength: 998,
                          decoration: const InputDecoration(
                            labelText: '主题',
                            counterText: '',
                          ),
                        ),
                        const SizedBox(height: 14),
                        TextFormField(
                          controller: _body,
                          onChanged: (_) => _scheduleSave(),
                          enabled: !locked,
                          minLines: 10,
                          maxLines: null,
                          maxLength: 200000,
                          decoration: const InputDecoration(
                            hintText: '从这里开始写下你的消息…',
                            counterText: '',
                            alignLabelWithHint: true,
                          ),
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
                              label: const Text('添加附件'),
                            ),
                            const Spacer(),
                            FilterChip(
                              label: const Text(
                                '富文本排版',
                                style: TextStyle(fontSize: 12),
                              ),
                              visualDensity: VisualDensity.compact,
                              selected: _richHtml,
                              onSelected: locked
                                  ? null
                                  : (v) => setState(() => _richHtml = v),
                            ),
                          ],
                        ),
                        if (_richHtml)
                          const Padding(
                            padding: EdgeInsets.only(bottom: 6),
                            child: Text(
                              '支持 **粗体**、*斜体*、- 列表、> 引用、[文字](https://...)，发送时自动附带安全 HTML 版本。',
                              style: TextStyle(fontSize: 11, color: muted),
                            ),
                          ),
                        if (_loadingForwardAttachments)
                          const Padding(
                            padding: EdgeInsets.only(bottom: 6),
                            child: Text(
                              '正在携带原邮件附件…',
                              style: TextStyle(fontSize: 12, color: muted),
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
                                    ? '发信服务器尚未接受邮件。可以修改后重新发送。'
                                    : '发送状态：$_status。请查询状态并检查原邮箱，避免重复发送。',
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
                          '将在 $_undoSecondsLeft 秒后发送（尚未提交发信服务器）',
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: accent,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: _cancelUndoCountdown,
                        child: const Text('撤销发送'),
                      ),
                      const SizedBox(width: 6),
                      FilledButton(
                        onPressed: () {
                          _undoTimer?.cancel();
                          setState(() => _undoSecondsLeft = 0);
                          unawaited(_dispatchSend());
                        },
                        child: const Text('立即发送'),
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
                              tooltip: '插入常用模板',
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
                              child: const Padding(
                                padding: EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.description_outlined, size: 18),
                                    SizedBox(width: 4),
                                    Text('模板'),
                                  ],
                                ),
                              ),
                            ),
                    ),
                    TextButton.icon(
                      onPressed: waiting ? null : _discard,
                      icon: const Icon(Icons.delete_outline),
                      label: const Text('放弃草稿'),
                    ),
                    TextButton(
                      onPressed: waiting ? null : _close,
                      child: const Text('保存并关闭'),
                    ),
                    if (_status == 'FAILED' && _attachments.isEmpty)
                      OutlinedButton.icon(
                        onPressed: _busy ? null : _queueOffline,
                        icon: const Icon(Icons.outbox_rounded, size: 18),
                        label: const Text('存入离线发件箱'),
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
                        child: const Text('修改后重试'),
                      ),
                    if (_status != null)
                      FilledButton.icon(
                        onPressed: _busy ? null : _check,
                        icon: const Icon(Icons.sync),
                        label: const Text('查询发送状态'),
                      )
                    else ...[
                      if (_state.offline && _attachments.isEmpty)
                        OutlinedButton.icon(
                          onPressed: waiting ? null : _queueOffline,
                          icon: const Icon(Icons.outbox_rounded, size: 18),
                          label: const Text('离线队列发送'),
                        ),
                      OutlinedButton.icon(
                        onPressed: waiting ? null : _scheduleSend,
                        icon: const Icon(Icons.schedule_send_outlined, size: 18),
                        label: const Text('定时发送'),
                      ),
                      FilledButton.icon(
                        onPressed: waiting ? null : _send,
                        icon: const Icon(Icons.send_outlined),
                        label: const Text('发送邮件'),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
