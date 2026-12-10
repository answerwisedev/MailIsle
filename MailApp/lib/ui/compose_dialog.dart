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
import 'draft_attachments.dart';
import 'theme.dart';

Future<void> showCompose(
  BuildContext context, {
  MailDetail? reply,
  DraftSummary? draft,
}) async {
  final state = context.read<AppState>();
  if (state.accounts.isEmpty) {
    showError(context, '请先连接一个邮箱');
    return;
  }
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => ComposeDialog(reply: reply, draft: draft),
  );
}

class ComposeDialog extends StatefulWidget {
  const ComposeDialog({super.key, this.reply, this.draft});
  final MailDetail? reply;
  final DraftSummary? draft;
  @override
  State<ComposeDialog> createState() => _ComposeDialogState();
}

class _ComposeDialogState extends State<ComposeDialog> {
  final _form = GlobalKey<FormState>();
  final _draftNotice = ValueNotifier<String?>(null);
  final _to = TextEditingController(),
      _cc = TextEditingController(),
      _subject = TextEditingController(),
      _body = TextEditingController();
  late AppState _state;
  late String _scope;
  late DraftSync _draftSync;
  Timer? _saveTimer, _retryTimer;
  AppLifecycleListener? _lifecycle;
  String? _accountId, _from, _error, _status, _inReplyTo;
  String _requestId = const Uuid().v4();
  bool _busy = false,
      _bound = false,
      _restoring = false,
      _pickingAttachments = false;
  Json? _submitted;
  List<DraftAttachment> _attachments = [];
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_bound) return;
    _bound = true;
    final state = context.read<AppState>(), reply = widget.reply;
    _state = state;
    _scope = state.scope;
    final slot =
        widget.draft?.slot ??
        (reply == null
            ? 'draft'
            : 'reply-draft:${sha256.convert(utf8.encode('${reply.summary.accountId}|${reply.summary.id}'))}');
    _draftSync = DraftSync(state, slot, selected: widget.draft);
    final a = reply == null
        ? state.accounts.first
        : state.account(reply.summary.accountId) ?? state.accounts.first;
    _accountId = a.id;
    _from = a.email;
    if (reply != null) {
      _inReplyTo = reply.messageId;
      _from =
          a.identities
              .where(
                (i) => reply.to.any(
                  (r) => r.email.toLowerCase() == i.email.toLowerCase(),
                ),
              )
              .firstOrNull
              ?.email ??
          a.email;
      _to.text = reply.summary.from.email;
      _subject.text = reply.summary.subject.toLowerCase().startsWith('re:')
          ? reply.summary.subject
          : 'Re: ${reply.summary.subject}';
      _body.text =
          '\n\n—— 原始邮件 ——\n> ${reply.bodyText.replaceAll('\n', '\n> ')}';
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

  @override
  void dispose() {
    if (_bound) _draftSync.cancelRestore();
    if (_saveTimer?.isActive == true && !_busy && !_restoring) {
      unawaited(_persist().catchError((Object _) {}));
    }
    _saveTimer?.cancel();
    _retryTimer?.cancel();
    _lifecycle?.dispose();
    _draftNotice.dispose();
    for (final c in [_to, _cc, _subject, _body]) {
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
    'subject': _subject.text,
    'bodyText': _body.text,
    'requestId': _requestId,
    'status': _status,
    'submitted': _submitted,
    'inReplyTo': _inReplyTo,
  };

  Future<void> _persist({bool waitForLookup = true}) async {
    if (_state.scope != _scope || _state.account(_accountId ?? '') == null) {
      return;
    }
    await _draftSync.save(
      _draft(),
      _attachments,
      waitForLookup: waitForLookup,
      meaningful:
          _attachments.isNotEmpty ||
          [
            _to,
            _cc,
            _subject,
            _body,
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
        _status != null ||
        !_form.currentState!.validate()) {
      return;
    }
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('发送这封邮件？'),
        content: Text(
          '发件人：$_from\n收件人：${_addresses(_to.text).join('，')}'
          '${_attachments.isEmpty ? '' : '\n附件：${_attachments.length} 个'}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('继续编辑'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('发送'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    final state = context.read<AppState>();
    final client = state.api, token = state.api.token;
    _saveTimer?.cancel();
    final message = <String, dynamic>{
      'requestId': _requestId,
      'accountId': _accountId,
      'from': _from,
      'to': _addresses(_to.text),
      'cc': _addresses(_cc.text),
      'subject': _subject.text,
      'bodyText': _body.text,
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
    final waiting = _busy || _restoring || _pickingAttachments;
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
                        widget.reply == null ? '写一封邮件' : '回复邮件',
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
                          onChanged: (_) => _scheduleSave(),
                          enabled: !locked,
                          decoration: const InputDecoration(
                            labelText: '收件人',
                            hintText: '多个地址用逗号分隔',
                          ),
                          validator: (v) =>
                              _addresses(v ?? '').isEmpty ? '请填写收件人' : null,
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          controller: _cc,
                          onChanged: (_) => _scheduleSave(),
                          enabled: !locked,
                          decoration: const InputDecoration(
                            labelText: '抄送（可选）',
                          ),
                        ),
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
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            onPressed:
                                locked ||
                                    _attachments.length >= maxSendAttachments
                                ? null
                                : _addAttachments,
                            icon: const Icon(Icons.attach_file),
                            label: const Text('添加附件'),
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
                                color: const Color(0xFFFFF6DE),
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
                    TextButton.icon(
                      onPressed: waiting ? null : _discard,
                      icon: const Icon(Icons.delete_outline),
                      label: const Text('放弃草稿'),
                    ),
                    TextButton(
                      onPressed: waiting ? null : _close,
                      child: const Text('保存并关闭'),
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
                    else
                      FilledButton.icon(
                        onPressed: waiting ? null : _send,
                        icon: const Icon(Icons.send_outlined),
                        label: const Text('发送邮件'),
                      ),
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
