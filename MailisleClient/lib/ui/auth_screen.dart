import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../api_client.dart';
import '../app_state.dart';
import 'theme.dart';

class AuthScreen extends StatefulWidget {
  const AuthScreen({super.key});
  @override
  State<AuthScreen> createState() => _AuthScreenState();
}

class _AuthScreenState extends State<AuthScreen> {
  final _form = GlobalKey<FormState>();
  final _server = TextEditingController(),
      _username = TextEditingController(),
      _password = TextEditingController(),
      _setup = TextEditingController();
  bool _bound = false, _busy = false, _obscure = true;
  String? _error;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_bound) {
      _server.text = context.read<AppState>().serverUrl;
      _bound = true;
    }
  }

  @override
  void dispose() {
    for (final c in [_server, _username, _password, _setup]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _connect() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await context.read<AppState>().connect(_server.text);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submit() async {
    if (!_form.currentState!.validate()) return;
    final state = context.read<AppState>();
    final address = _server.text;
    var reusedStatus = false;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      reusedStatus = state.canReuseLoginServer(address);
      if (!reusedStatus) await state.connect(address);
      if (!state.initialized && _setup.text.trim().isEmpty) {
        setState(() => _error = '首次使用请填写初始化口令');
        return;
      }
      await state.authenticate(
        _username.text,
        _password.text,
        setupToken: _setup.text.trim(),
      );
    } catch (e) {
      var message = e.toString();
      if (mounted && reusedStatus && e is ApiFailure && e.status == 401) {
        try {
          await state.connect(address);
          if (!state.initialized) message = '首次使用请填写初始化口令';
        } catch (_) {
          // Keep the login error if checking the server again fails.
        }
      }
      if (mounted) setState(() => _error = message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth >= 1000;
            final form = Center(
              child: SingleChildScrollView(
                padding: EdgeInsets.all(wide ? 56 : 28),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Form(
                    key: _form,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Row(
                          children: [
                            BrandMark(),
                            SizedBox(width: 12),
                            Text(
                              '信屿',
                              style: TextStyle(
                                fontSize: 24,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            SizedBox(width: 10),
                            Text(
                              'MAILISLE',
                              style: TextStyle(
                                fontSize: 11,
                                letterSpacing: 2,
                                color: muted,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 52),
                        Text(
                          state.initialized ? '欢迎回到信屿' : '建立你的信屿',
                          style: const TextStyle(
                            fontSize: 30,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          state.initialized
                              ? '登录你的 MailIsle 服务，开始管理邮箱。'
                              : '为你的 MailIsle 服务创建一个管理账户。',
                          style: const TextStyle(color: muted),
                        ),
                        const SizedBox(height: 30),
                        if (_server.text != defaultServerUrl()) ...[
                          OutlinedButton.icon(
                            onPressed: _busy
                                ? null
                                : () async {
                                    _server.text = defaultServerUrl();
                                    await _connect();
                                  },
                            icon: const Icon(Icons.cloud_outlined),
                            label: const Text('恢复默认服务地址'),
                          ),
                          const SizedBox(height: 12),
                        ],
                        ExpansionTile(
                          tilePadding: EdgeInsets.zero,
                          title: const Text(
                            '服务地址',
                            style: TextStyle(fontSize: 13),
                          ),
                          subtitle: Text(
                            _server.text,
                            style: const TextStyle(fontSize: 12),
                          ),
                          children: [
                            TextFormField(
                              controller: _server,
                              enabled: !_busy,
                              decoration: InputDecoration(
                                labelText: '后端地址',
                                prefixIcon: const Icon(Icons.dns_outlined),
                                suffixIcon: IconButton(
                                  tooltip: '检查连接',
                                  onPressed: _busy ? null : _connect,
                                  icon: const Icon(Icons.link_rounded),
                                ),
                              ),
                              validator: (v) =>
                                  v == null || v.isEmpty ? '请输入后端地址' : null,
                            ),
                            const SizedBox(height: 12),
                          ],
                        ),
                        const SizedBox(height: 16),
                        TextFormField(
                          controller: _username,
                          enabled: !_busy,
                          textInputAction: TextInputAction.next,
                          autofillHints: const [AutofillHints.username],
                          decoration: const InputDecoration(
                            labelText: '用户名',
                            prefixIcon: Icon(Icons.person_outline_rounded),
                          ),
                          validator: (v) => v == null || v.trim().length < 3
                              ? '用户名至少 3 个字符'
                              : null,
                        ),
                        const SizedBox(height: 16),
                        TextFormField(
                          controller: _password,
                          enabled: !_busy,
                          obscureText: _obscure,
                          autofillHints: const [AutofillHints.password],
                          onFieldSubmitted: (_) => _submit(),
                          decoration: InputDecoration(
                            labelText: state.initialized
                                ? '密码'
                                : '密码（至少 6 个字符）',
                            prefixIcon: const Icon(Icons.lock_outline_rounded),
                            suffixIcon: IconButton(
                              onPressed: () =>
                                  setState(() => _obscure = !_obscure),
                              tooltip: '显示或隐藏密码',
                              icon: Icon(
                                _obscure
                                    ? Icons.visibility_off_outlined
                                    : Icons.visibility_outlined,
                              ),
                            ),
                          ),
                          validator: (v) => v == null || v.isEmpty
                              ? '请输入密码'
                              : !state.initialized && v.length < 6
                              ? '密码至少 6 个字符'
                              : null,
                        ),
                        if (!state.initialized) ...[
                          const SizedBox(height: 16),
                          TextFormField(
                            controller: _setup,
                            enabled: !_busy,
                            obscureText: true,
                            decoration: const InputDecoration(
                              labelText: '初始化口令',
                              prefixIcon: Icon(Icons.key_outlined),
                            ),
                            validator: (v) => v == null || v.trim().isEmpty
                                ? '请输入初始化口令'
                                : null,
                          ),
                          const Padding(
                            padding: EdgeInsets.only(top: 10),
                            child: SelectableText(
                              '口令保存在服务端数据目录的 setup-token 文件中，请向该服务的管理员获取。',
                              style: TextStyle(fontSize: 12, color: muted),
                            ),
                          ),
                        ],
                        if (_error != null || state.error != null) ...[
                          const SizedBox(height: 18),
                          Container(
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFFF2ED),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              _error ?? state.error!,
                              style: const TextStyle(color: Color(0xFF974E37)),
                            ),
                          ),
                        ],
                        const SizedBox(height: 26),
                        FilledButton(
                          onPressed: _busy ? null : _submit,
                          child: _busy
                              ? const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : Text(state.initialized ? '登录' : '创建并登录'),
                        ),
                        const SizedBox(height: 22),
                        const Text(
                          '各设备登录同一服务和账号，已连接的邮箱会自动出现，无需重复填写授权码。',
                          style: TextStyle(color: muted, fontSize: 12),
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
            if (!wide) return form;
            return Row(
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Container(
                      decoration: BoxDecoration(
                        color: const Color(0xFFDFEADF),
                        borderRadius: BorderRadius.circular(32),
                      ),
                      padding: const EdgeInsets.all(56),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'A QUIET PLACE FOR YOUR MAIL',
                            style: TextStyle(
                              fontSize: 11,
                              letterSpacing: 2.4,
                              color: accent,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const Spacer(),
                          const Icon(
                            Icons.all_inbox_outlined,
                            size: 74,
                            color: accent,
                          ),
                          const SizedBox(height: 34),
                          const Text(
                            '分散的来信，\n在这里靠岸。',
                            style: TextStyle(
                              fontSize: 46,
                              fontWeight: FontWeight.w700,
                              height: 1.3,
                              color: ink,
                            ),
                          ),
                          const SizedBox(height: 24),
                          const Text(
                            '把不同账号、不同域名的邮件，\n放进同一个清晰、有序的工作空间。',
                            style: TextStyle(
                              fontSize: 17,
                              height: 1.8,
                              color: Color(0xFF526C63),
                            ),
                          ),
                          const Spacer(),
                          const Row(
                            children: [
                              Icon(
                                Icons.devices_outlined,
                                size: 18,
                                color: accent,
                              ),
                              SizedBox(width: 10),
                              Text(
                                '一个客户端 · 多个邮箱',
                                style: TextStyle(color: accent),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                Expanded(child: form),
              ],
            );
          },
        ),
      ),
    );
  }
}
