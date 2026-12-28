import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../api_client.dart';
import '../app_state.dart';
import 'theme.dart';

/// Changes the password and creates recovery codes, or with [deleting] set,
/// permanently deletes the account. Completes with true once it is deleted.
Future<bool> showAccountSecurity(
  BuildContext context, {
  bool deleting = false,
}) async =>
    await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AccountSecurityDialog(deleting: deleting),
    ) ??
    false;

class AccountSecurityDialog extends StatefulWidget {
  const AccountSecurityDialog({super.key, this.deleting = false});
  final bool deleting;
  @override
  State<AccountSecurityDialog> createState() => _AccountSecurityDialogState();
}

class _AccountSecurityDialogState extends State<AccountSecurityDialog> {
  final _current = TextEditingController(),
      _next = TextEditingController(),
      _confirm = TextEditingController();
  AccountSecurity? _security;
  bool _busy = false, _verified = false;
  String? _waitingProvider, _error, _notice, _recoveryCode;
  // Replaced on cancel or a new attempt, so an old poll loop stops itself.
  Object? _verification;

  String _t(String zh, String en) =>
      trCode(context.read<AppState>().localeCode, zh, en);

  @override
  void initState() {
    super.initState();
    _run(() async {});
  }

  @override
  void dispose() {
    _verification = null;
    for (final controller in [_current, _next, _confirm]) {
      controller.dispose();
    }
    super.dispose();
  }

  /// Runs one action, then reloads what the server knows about this account.
  Future<void> _run(Future<void> Function() action) async {
    final state = context.read<AppState>();
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await action();
      if (!mounted || !state.authenticated) return;
      final security = await state.accountSecurity();
      if (mounted) setState(() => _security = security);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _verify(String provider) async {
    final state = context.read<AppState>();
    final attempt = _verification = Object();
    bool active() => mounted && identical(_verification, attempt);
    setState(() {
      _waitingProvider = provider;
      _error = null;
      _notice = null;
    });
    try {
      final started = await state.startReauthentication(provider);
      if (!active()) return;
      final launched = await launchUrl(
        Uri.parse(started.authorizeUrl),
        mode: LaunchMode.externalApplication,
      );
      if (!active()) return;
      if (!launched) {
        throw ApiFailure(
          _t('无法打开浏览器完成验证', 'Unable to open the browser to verify'),
        );
      }
      final deadline = DateTime.now().add(const Duration(minutes: 5));
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        if (!active()) return;
        final poll = await state.pollSocialAuth(started.flowId);
        if (!active()) return;
        final status = poll['status'];
        if (status == 'COMPLETED') {
          setState(() => _verified = true);
          return;
        }
        if (status == 'FAILED' || status == 'EXPIRED') {
          throw ApiFailure(
            (poll['error'] as String?) ??
                _t('身份验证未完成', 'Verification did not complete'),
          );
        }
      }
      throw ApiFailure(
        _t('验证已超时，请重试', 'Verification timed out. Please try again.'),
      );
    } catch (e) {
      if (active()) setState(() => _error = e.toString());
    } finally {
      if (active()) setState(() => _waitingProvider = null);
    }
  }

  void _cancelVerification() => setState(() {
    _verification = null;
    _waitingProvider = null;
  });

  void _changePassword() {
    if (_next.text.length < 8) {
      setState(
        () => _error = _t(
          '新密码至少 8 个字符',
          'New password must be at least 8 characters',
        ),
      );
      return;
    }
    if (_next.text != _confirm.text) {
      setState(() => _error = _t('两次输入的密码不一致', 'Passwords do not match'));
      return;
    }
    final state = context.read<AppState>();
    _run(() async {
      await state.changePassword(_current.text, _next.text);
      if (!mounted) return;
      for (final controller in [_current, _next, _confirm]) {
        controller.clear();
      }
      // The server accepts one password change per provider verification.
      _verified = false;
      _notice = _t(
        '密码已更新，其他设备需要重新登录。',
        'Password updated. Other devices must sign in again.',
      );
    });
  }

  void _createRecoveryCode() {
    final state = context.read<AppState>();
    _run(() async {
      final code = await state.createRecoveryCode(_current.text);
      if (mounted) setState(() => _recoveryCode = code);
    });
  }

  void _delete() {
    final state = context.read<AppState>();
    _run(() async {
      await state.deleteAccount(_current.text);
      if (mounted) Navigator.pop(context, true);
    });
  }

  Widget _heading(String text) => Padding(
    padding: const EdgeInsets.only(top: 22, bottom: 8),
    child: Text(text, style: const TextStyle(fontWeight: FontWeight.w700)),
  );

  Widget _password(TextEditingController controller, String label) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: TextField(
      controller: controller,
      enabled: !_busy,
      obscureText: true,
      decoration: InputDecoration(labelText: label),
      onChanged: (_) => setState(() {}),
    ),
  );

  List<Widget> _identity(AccountSecurity security) => [
    _heading(_t('确认是你本人', 'Confirm it is you')),
    if (_verified)
      Text(
        _t('身份已验证，10 分钟内有效。', 'Identity verified. Valid for 10 minutes.'),
        style: TextStyle(color: accentColor(context)),
      )
    else ...[
      if (security.hasPassword)
        _password(_current, _t('当前信屿密码', 'Current MailIsle password'))
      else
        Text(
          _t(
            '此账户没有设置密码，请用登录时使用的账号验证身份。',
            'This account has no password. Verify with the account you sign in with.',
          ),
          style: const TextStyle(fontSize: 13),
        ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final provider in security.identityProviders)
            OutlinedButton(
              onPressed: _busy || _waitingProvider != null
                  ? null
                  : () => _verify(provider),
              child: Text(
                _waitingProvider == provider
                    ? _t('等待浏览器验证…', 'Waiting for the browser…')
                    : provider == 'apple'
                    ? _t('通过 Apple 验证', 'Verify with Apple')
                    : _t('通过 Google 验证', 'Verify with Google'),
              ),
            ),
          if (_waitingProvider != null)
            TextButton(
              onPressed: _cancelVerification,
              child: Text(_t('取消验证', 'Cancel verification')),
            ),
        ],
      ),
    ],
  ];

  @override
  Widget build(BuildContext context) {
    final security = _security;
    final ready =
        !_busy &&
        _waitingProvider == null &&
        security != null &&
        (_verified || (security.hasPassword && _current.text.isNotEmpty));
    return AlertDialog(
      title: Text(
        widget.deleting
            ? _t('永久注销账户？', 'Permanently delete account?')
            : _t('账户安全', 'Account Security'),
      ),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.deleting)
                Text(
                  _t(
                    '此操作不可撤销。将立即永久删除你在当前服务器的信屿账号、所有邮箱连接凭据、云端缓存、草稿、标签、规则与推送令牌，并清空本机缓存。原邮箱服务商中的邮件不会受到影响。',
                    'This action cannot be undone. Your MailIsle account, encrypted mailbox credentials, cached mail, drafts, labels, rules, and push tokens will be permanently deleted. Messages on your external email providers remain untouched.',
                  ),
                  style: const TextStyle(fontSize: 13),
                ),
              if (security == null && _busy) const LinearProgressIndicator(),
              if (security != null && !security.supported && !widget.deleting)
                Text(
                  _t(
                    '当前服务器版本较旧，升级后才能修改密码或使用恢复码。',
                    'Update this server to change passwords or use recovery codes.',
                  ),
                )
              else if (security != null) ...[
                ..._identity(security),
                if (!widget.deleting) ...[
                  _heading(
                    security.hasPassword
                        ? _t('修改密码', 'Change password')
                        : _t('设置密码', 'Set a password'),
                  ),
                  _password(
                    _next,
                    _t('新密码（至少 8 个字符）', 'New password (8+ characters)'),
                  ),
                  _password(_confirm, _t('确认新密码', 'Confirm new password')),
                  FilledButton(
                    onPressed: ready ? _changePassword : null,
                    child: Text(_t('保存新密码', 'Save password')),
                  ),
                  _heading(_t('恢复码', 'Recovery code')),
                  Text(
                    _t(
                      '忘记密码时，可用恢复码重设一次。生成新的恢复码后，旧的立即失效。',
                      'A recovery code resets a forgotten password once. Creating a new one invalidates the old one.',
                    ),
                    style: const TextStyle(fontSize: 13),
                  ),
                  const SizedBox(height: 10),
                  if (_recoveryCode case final code?) ...[
                    SelectableText(
                      code,
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      _t(
                        '只显示这一次，请保存在安全的地方。',
                        'Shown only once. Keep it somewhere safe.',
                      ),
                      style: const TextStyle(fontSize: 12, color: muted),
                    ),
                    TextButton(
                      onPressed: () =>
                          Clipboard.setData(ClipboardData(text: code)),
                      child: Text(_t('复制恢复码', 'Copy code')),
                    ),
                  ] else
                    OutlinedButton(
                      onPressed: ready ? _createRecoveryCode : null,
                      child: Text(
                        security.hasRecoveryCode
                            ? _t('重新生成恢复码', 'Replace recovery code')
                            : _t('生成恢复码', 'Create recovery code'),
                      ),
                    ),
                ],
              ],
              if (_notice case final notice?)
                Padding(
                  padding: const EdgeInsets.only(top: 14),
                  child: Text(
                    notice,
                    style: TextStyle(color: accentColor(context)),
                  ),
                ),
              if (_error case final error?)
                Padding(
                  padding: const EdgeInsets.only(top: 14),
                  child: Text(
                    error,
                    style: const TextStyle(color: Color(0xFFB33A2B)),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context, false),
          child: Text(
            widget.deleting ? _t('取消', 'Cancel') : _t('关闭', 'Close'),
          ),
        ),
        if (widget.deleting)
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFB33A2B),
            ),
            onPressed: ready ? _delete : null,
            child: Text(_t('确认永久注销', 'Delete Permanently')),
          ),
      ],
    );
  }
}

/// Resets a forgotten password with a recovery code and signs in.
class RecoverAccountDialog extends StatefulWidget {
  const RecoverAccountDialog({super.key, this.username = ''});
  final String username;
  @override
  State<RecoverAccountDialog> createState() => _RecoverAccountDialogState();
}

class _RecoverAccountDialogState extends State<RecoverAccountDialog> {
  late final _username = TextEditingController(text: widget.username);
  final _code = TextEditingController(), _password = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    for (final controller in [_username, _code, _password]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    final state = context.read<AppState>();
    final navigator = Navigator.of(context);
    if (_username.text.trim().isEmpty ||
        _code.text.trim().isEmpty ||
        _password.text.length < 8) {
      setState(
        () => _error = trCode(
          state.localeCode,
          '请填写用户名和恢复码，新密码至少 8 个字符',
          'Enter your username, recovery code, and a password of 8+ characters',
        ),
      );
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await state.recoverAccount(_username.text, _code.text, _password.text);
      if (mounted) navigator.pop();
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e.toString();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final lc = context.read<AppState>().localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    Widget field(TextEditingController c, String label, {bool hide = false}) =>
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: TextField(
            controller: c,
            enabled: !_busy,
            obscureText: hide,
            decoration: InputDecoration(labelText: label),
          ),
        );
    return AlertDialog(
      title: Text(t('用恢复码重设密码', 'Reset with a recovery code')),
      content: SizedBox(
        width: 400,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                t(
                  '恢复码在「设置 → 账户安全」中生成。重设后，所有设备都需要重新登录。',
                  'Recovery codes come from Settings → Account Security. All devices are signed out after a reset.',
                ),
                style: const TextStyle(fontSize: 13),
              ),
              field(_username, t('用户名', 'Username')),
              field(_code, t('恢复码', 'Recovery code')),
              field(
                _password,
                t('新密码（至少 8 个字符）', 'New password (8+ characters)'),
                hide: true,
              ),
              if (_error case final error?)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    error,
                    style: const TextStyle(color: Color(0xFFB33A2B)),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: Text(t('取消', 'Cancel')),
        ),
        FilledButton(
          onPressed: _busy ? null : _submit,
          child: Text(t('重设并登录', 'Reset & Sign In')),
        ),
      ],
    );
  }
}
