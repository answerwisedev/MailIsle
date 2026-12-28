import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../models.dart';
import 'theme.dart';

Future<bool?> showOAuthConnect(
  BuildContext context, {
  MailAccount? account,
  String? email,
  String? providerId,
}) => showDialog<bool>(
  context: context,
  barrierDismissible: false,
  builder: (_) => OAuthConnectDialog(
    account: account,
    email: email,
    providerId: providerId,
  ),
);

class OAuthConnectDialog extends StatefulWidget {
  const OAuthConnectDialog({
    super.key,
    this.account,
    this.email,
    this.providerId,
  });
  final MailAccount? account;
  final String? email, providerId;
  @override
  State<OAuthConnectDialog> createState() => _OAuthConnectDialogState();
}

class _OAuthConnectDialogState extends State<OAuthConnectDialog> {
  final _email = TextEditingController();
  late Future<List<Json>> _providers;
  String _provider = 'google', _status = '', _flow = '';
  String? _error, _url;
  bool _busy = false, _checking = false;
  Timer? _timer;
  late final AppLifecycleListener _lifecycle;
  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () {
        if (_timer?.isActive != true || _checking) return;
        _schedulePoll();
        unawaited(_poll());
      },
    );
    _email.text = widget.account?.email ?? widget.email ?? '';
    _provider =
        ((widget.account?.providerId ?? widget.providerId) == 'outlook' ||
            const [
              'outlook.com',
              'hotmail.com',
              'live.com',
              'msn.com',
            ].contains(_email.text.toLowerCase().split('@').last))
        ? 'microsoft'
        : 'google';
    _providers = context
        .read<AppState>()
        .api
        .request('GET', '/oauth/providers')
        .then((v) => (v as List).cast<Json>());
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _timer?.cancel();
    _email.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    if (_email.text.trim().isEmpty) {
      setState(
        () => _error = trLocale(
          '请填写需要授权的邮箱地址',
          'Enter the email address to authorize',
        ),
      );
      return;
    }
    final state = context.read<AppState>();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final data = await state.api.request(
        'POST',
        '/oauth/flows',
        body: {
          'provider': _provider,
          'email': _email.text.trim(),
          'name': widget.account?.name ?? _email.text.trim(),
          if (widget.account != null) 'accountId': widget.account!.id,
        },
      ) as Json;
      if (!mounted) return;
      _flow = data['id'];
      _url = data['authorizationUrl'];
      _status = 'PENDING';
      _schedulePoll();
      setState(() {});
      await _openBrowser();
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openBrowser() async {
    try {
      if (!await launchUrl(
        Uri.parse(_url!),
        mode: LaunchMode.externalApplication,
      )) {
        if (mounted) {
          setState(
            () => _error = trLocale(
              '浏览器未能打开，请点击下方按钮重试',
              'Could not open browser. Tap the button below to retry.',
            ),
          );
        }
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = trLocale(
            '请点击下方按钮打开授权页面',
            'Tap the button below to open the authorization page',
          ),
        );
      }
    }
  }

  void _schedulePoll() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => _poll());
  }

  Future<void> _poll() async {
    if (_checking || _flow.isEmpty || !mounted) return;
    _checking = true;
    final state = context.read<AppState>();
    try {
      final data =
          await state.api.request('GET', '/oauth/flows/$_flow') as Json;
      if (!mounted) return;
      setState(() {
        _status = data['status'];
        _error = data['message'];
      });
      if (_status == 'SUCCEEDED') {
        _timer?.cancel();
        Navigator.pop(context, true);
        unawaited(state.refresh(force: true));
      } else if (!['PENDING', 'PROCESSING'].contains(_status)) {
        _timer?.cancel();
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      _checking = false;
    }
  }

  Future<void> _close() async {
    if (_status == 'PROCESSING' || _busy) return;
    if (_flow.isNotEmpty && _status == 'PENDING') {
      try {
        await context.read<AppState>().api.request(
          'DELETE',
          '/oauth/flows/$_flow',
        );
      } catch (_) {}
    }
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: AlertDialog(
      title: Text(trLocale('安全连接邮箱', 'Connect Mailbox Securely')),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: FutureBuilder<List<Json>>(
            future: _providers,
            builder: (context, snapshot) {
              if (snapshot.hasError) return Text('${snapshot.error}');
              if (!snapshot.hasData) return const LinearProgressIndicator();
              final configured = snapshot.data!.any(
                (p) => p['id'] == _provider && p['configured'] == true,
              );
              final waiting = ['PENDING', 'PROCESSING'].contains(_status);
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    trLocale(
                      '在服务商官方页面登录并授权。信屿不会读取你的登录密码。',
                      'Sign in and authorize on your provider\'s official page. MailIsle never sees your password.',
                    ),
                    style: const TextStyle(color: muted),
                  ),
                  const SizedBox(height: 20),
                  DropdownButtonFormField<String>(
                    initialValue: _provider,
                    decoration: InputDecoration(
                      labelText: trLocale('邮箱服务', 'Mail Provider'),
                    ),
                    items: snapshot.data!
                        .map(
                          (p) => DropdownMenuItem<String>(
                            value: p['id'],
                            child: Text(p['name']),
                          ),
                        )
                        .toList(),
                    onChanged: waiting || _busy || widget.account != null
                        ? null
                        : (v) => setState(() => _provider = v!),
                  ),
                  const SizedBox(height: 14),
                  TextField(
                    controller: _email,
                    enabled: !waiting && !_busy && widget.account == null,
                    keyboardType: TextInputType.emailAddress,
                    decoration: InputDecoration(
                      labelText: trLocale('要连接的邮箱地址', 'Email address to connect'),
                    ),
                  ),
                  const SizedBox(height: 16),
                  if (!configured)
                    Text(
                      trLocale(
                        '此服务尚未配置 OAuth 应用。请先完成项目中的 OAuth 配置说明；QQ 和 163 可返回使用客户端授权码连接。',
                        'OAuth is not configured for this provider yet. Complete the OAuth setup guide first; QQ and 163 can use an app password instead.',
                      ),
                      style: const TextStyle(color: muted),
                    ),
                  if (waiting)
                    Text(
                      _status == 'PROCESSING'
                          ? trLocale(
                              '正在验证收信和发信权限…',
                              'Verifying incoming and outgoing mail permissions…',
                            )
                          : trLocale(
                              '请在浏览器中完成授权，结果会自动同步到这里。',
                              'Complete authorization in your browser; the result will sync here automatically.',
                            ),
                    ),
                  if (_status == 'EXPIRED')
                    Text(
                      trLocale(
                        '授权链接已过期，请重新开始。',
                        'Authorization link expired. Please start again.',
                      ),
                    ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                  if (_url != null && waiting)
                    OutlinedButton.icon(
                      onPressed: _openBrowser,
                      icon: const Icon(Icons.open_in_new),
                      label: Text(
                        trLocale('打开授权页面', 'Open Authorization Page'),
                      ),
                    ),
                  if (!waiting)
                    FilledButton(
                      onPressed: configured && !_busy ? _start : null,
                      child: Text(
                        _busy
                            ? trLocale('准备授权…', 'Preparing authorization…')
                            : trLocale('在浏览器中授权', 'Authorize in Browser'),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy || _status == 'PROCESSING' ? null : _close,
          child: Text(trLocale('关闭', 'Close')),
        ),
      ],
    ),
  );
}
