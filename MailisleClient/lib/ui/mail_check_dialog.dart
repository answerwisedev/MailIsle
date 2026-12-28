import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../api_client.dart';
import '../app_state.dart';
import '../models.dart';
import 'theme.dart';

Future<void> showMailCheck(BuildContext context, MailAccount account) =>
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => MailCheckDialog(account: account),
    );

/// An explicit self-addressed probe. Reopening queries the same request; it never resends it.
class MailCheckDialog extends StatefulWidget {
  const MailCheckDialog({super.key, required this.account});
  final MailAccount account;
  @override
  State<MailCheckDialog> createState() => _MailCheckDialogState();
}

class _MailCheckDialogState extends State<MailCheckDialog> {
  late AppState _state;
  late String _scope;
  String _id = const Uuid().v4(), _status = 'IDLE';
  String? _error;
  bool _busy = true, _polling = false;
  Timer? _timer;
  int _polls = 0;
  String get _key => 'mail-check:${widget.account.id}';
  String get _subject =>
      trLocale('[MailIsle 收发验证] $_id', '[MailIsle Mail Check] $_id');
  @override
  void initState() {
    super.initState();
    _state = context.read<AppState>();
    _scope = _state.scope;
    unawaited(_restore());
  }

  Future<void> _restore() async {
    try {
      final saved = await _state.storage.cached(_scope, _key) as Json?;
      if (!mounted) return;
      if (saved != null) {
        _id = saved['id'];
        _status = saved['status'];
      }
    } catch (e) {
      _error = '$e';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _save() => _state.storage.cache(_scope, _key, {
    'id': _id,
    'status': _status,
    'accountId': widget.account.id,
  });
  Future<void> _send() async {
    if (_status != 'IDLE') return;
    setState(() {
      _busy = true;
      _error = null;
      _status = 'SENDING';
    });
    var submitted = false;
    try {
      await _save();
      await _state.api.request('POST', '/accounts/${widget.account.id}/check');
      submitted = true;
      final result = await _state.api.request(
        'POST',
        '/send',
        body: {
          'requestId': _id,
          'accountId': widget.account.id,
          'from': widget.account.email,
          'to': [widget.account.email],
          'subject': _subject,
          'bodyText': trLocale(
            '这是信屿发给你自己的收发验证邮件。\n验证标识：$_id\n可以保留或在原邮箱删除这封邮件。',
            'This is a self-addressed verification email from MailIsle.\nVerification ID: $_id\nYou can keep or delete this message in your mailbox.',
          ),
        },
      ) as Json;
      _status = result['status'];
      await _save();
      if (_status == 'SENT') _startPoll();
    } catch (e) {
      _status =
          !submitted ||
              (e is ApiFailure &&
                  [400, 401, 403, 404, 413, 422].contains(e.status))
          ? 'FAILED'
          : 'UNKNOWN';
      _error = '$e';
      await _save();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _startPoll() {
    _polls = 0;
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => _inbox());
    unawaited(_inbox());
  }

  Future<void> _inbox() async {
    if (_polling || !mounted) return;
    _polling = true;
    try {
      final data = await _state.api.request(
        'GET',
        '/messages',
        query: {'accountId': widget.account.id, 'limit': '100'},
      ) as Json;
      if ((data['failures'] as List).isNotEmpty) {
        throw ApiFailure(data['failures'][0]['message']);
      }
      final found = (data['messages'] as List)
          .where((m) => m['subject'] == _subject)
          .firstOrNull;
      if (found != null) {
        final mail = MailDetail.fromJson(
          await _state.api.request(
            'GET',
            '/messages/${Uri.encodeComponent(found['id'])}',
          ),
        );
        if (mail.bodyText.contains(_id)) {
          _status = 'RECEIVED';
          _error = null;
          _timer?.cancel();
          await _save();
          unawaited(_state.loadConversations(sync: true));
        }
      }
      if (++_polls >= 20 && _status != 'RECEIVED') {
        _timer?.cancel();
        _error = trLocale(
          '已提交，但最近收件箱中暂未找到验证邮件。可稍后继续检查，也可到原邮箱检查垃圾邮件。',
          'Submitted, but the verification email was not found in recent inbox messages yet. Check again later or inspect your spam folder.',
        );
      }
    } catch (e) {
      _error = '$e';
      _timer?.cancel();
    } finally {
      _polling = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _query() async {
    setState(() => _busy = true);
    try {
      final result = await _state.api.request('GET', '/send/$_id') as Json;
      _status = result['status'];
      _error = null;
      await _save();
      if (_status == 'SENT') _startPoll();
    } catch (e) {
      _error = '$e';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(trLocale('验证真实邮箱收发', 'Verify Mailbox Send & Receive')),
    content: SizedBox(
      width: 440,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectableText(
            widget.account.email,
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 16),
          Text(
            trLocale(
              '向这个邮箱自己发送一封带唯一标识的邮件，再从收件箱读取正文，验证完整的收发流程。不会给其他联系人发送。',
              'Sends a uniquely tagged email to this address itself and reads it back from the inbox to verify end-to-end delivery. No other contacts are emailed.',
            ),
            style: const TextStyle(color: muted),
          ),
          const SizedBox(height: 18),
          Text(switch (_status) {
            'IDLE' => trLocale('尚未开始', 'Not started'),
            'FAILED' => trLocale(
              '连接失败，邮件尚未提交。',
              'Connection failed. Email was not submitted.',
            ),
            'SENT' => trLocale(
              'SMTP 已接受，正在等待收件箱出现验证邮件…',
              'Accepted by SMTP. Waiting for the verification email in inbox…',
            ),
            'RECEIVED' => trLocale(
              '验证成功：SMTP 提交、IMAP 收信、正文读取均已通过。',
              'Verification passed: SMTP send, IMAP receive, and body read all succeeded.',
            ),
            _ => trLocale(
              '结果待确认，请查询原请求，勿重新发送。',
              'Result pending. Check the original request instead of resending.',
            ),
          }),
          if (_busy)
            const Padding(
              padding: EdgeInsets.only(top: 16),
              child: LinearProgressIndicator(),
            ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 14),
              child: Text(
                _error!,
                style: const TextStyle(color: Color(0xFF805C25)),
              ),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: _busy ? null : () => Navigator.pop(context),
        child: Text(trLocale('关闭', 'Close')),
      ),
      if (_status == 'IDLE')
        FilledButton(
          onPressed: _busy ? null : _send,
          child: Text(trLocale('发送给自己并验证', 'Send to Self & Verify')),
        ),
      if (['SENDING', 'UNKNOWN', 'SENT'].contains(_status))
        FilledButton(
          onPressed: _busy ? null : _query,
          child: Text(trLocale('继续检查原请求', 'Check Original Request')),
        ),
      if (_status == 'FAILED')
        TextButton(
          onPressed: () async {
            setState(() {
              _id = const Uuid().v4();
              _status = 'IDLE';
              _error = null;
            });
            await _save();
          },
          child: Text(trLocale('重新准备验证', 'Prepare New Check')),
        ),
    ],
  );
}
