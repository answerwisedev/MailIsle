import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../api_client.dart';
import '../app_state.dart';
import 'account_security_dialog.dart';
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
      _confirmPassword = TextEditingController(),
      _setup = TextEditingController();
  bool _bound = false, _busy = false, _obscure = true, _registerMode = false;
  String? _error;
  String? _socialProvider;
  bool _socialCancelled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_bound) {
      final state = context.read<AppState>();
      _server.text = state.serverUrl;
      _bound = true;
      if (!state.starting && !state.canReuseLoginServer(state.serverUrl)) {
        unawaited(state.ensureServerStatus());
      }
    }
  }

  @override
  void dispose() {
    _socialCancelled = true;
    for (final c in [_server, _username, _password, _confirmPassword, _setup]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _signInWithSocial(String provider) async {
    final state = context.read<AppState>();
    final locale = state.localeCode;
    final address = _server.text;
    setState(() {
      _busy = true;
      _socialProvider = provider;
      _socialCancelled = false;
      _error = null;
    });
    try {
      if (!state.canReuseLoginServer(address)) await state.connect(address);
      final started = await state.startSocialAuth(provider);
      final launched = await launchUrl(
        Uri.parse(started.authorizeUrl),
        mode: LaunchMode.externalApplication,
      );
      if (!launched) {
        throw ApiFailure(
          trCode(locale, '无法打开浏览器完成登录', 'Unable to open browser for sign-in'),
        );
      }
      final deadline = DateTime.now().add(const Duration(minutes: 5));
      while (mounted && !_socialCancelled && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        if (!mounted || _socialCancelled) return;
        final poll = await state.pollSocialAuth(started.flowId);
        final status = poll['status'] as String? ?? '';
        if (status == 'COMPLETED') {
          final authData = poll['auth'] as Map<String, dynamic>?;
          if (authData == null) {
            throw ApiFailure(
              trCode(locale, '未收到登录凭证，请重试', 'Missing auth payload, please retry'),
            );
          }
          await state.completeSocialAuth(authData);
          return;
        }
        if (status == 'FAILED' || status == 'EXPIRED') {
          throw ApiFailure(
            (poll['error'] as String?) ??
                trCode(locale, '第三方登录未完成', 'Sign-in did not complete'),
          );
        }
      }
      if (mounted && !_socialCancelled) {
        setState(
          () => _error = trCode(
            locale,
            '浏览器登录已超时，请重试',
            'Browser sign-in timed out. Please try again.',
          ),
        );
      }
    } catch (e) {
      if (mounted && !_socialCancelled) setState(() => _error = e.toString());
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _socialProvider = null;
        });
      }
    }
  }

  Future<void> _openExternal(String url) async {
    final uri = Uri.parse(url);
    await launchUrl(uri, mode: LaunchMode.externalApplication);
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
    final locale = state.localeCode;
    final address = _server.text;
    var reusedStatus = false;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      reusedStatus = state.canReuseLoginServer(address);
      if (!reusedStatus) await state.connect(address);
      final isRegister =
          state.allowRegistration && (_registerMode || !state.initialized);
      final isSetup = !state.initialized && !state.allowRegistration;
      if (isRegister) {
        if (_password.text != _confirmPassword.text) {
          setState(
            () => _error = trCode(
              locale,
              '两次输入的密码不一致',
              'Passwords do not match',
            ),
          );
          return;
        }
        await state.register(_username.text, _password.text);
      } else {
        if (isSetup && _setup.text.trim().isEmpty) {
          setState(
            () => _error = trCode(
              locale,
              '首次使用请填写初始化口令',
              'Please enter the server setup token for first-time initialization',
            ),
          );
          return;
        }
        await state.authenticate(
          _username.text,
          _password.text,
          setupToken: _setup.text.trim(),
        );
      }
    } catch (e) {
      var message = e.toString();
      if (mounted && reusedStatus && e is ApiFailure && e.status == 401) {
        try {
          await state.connect(address);
          if (!state.initialized && !state.allowRegistration) {
            message = trCode(
              locale,
              '首次使用请填写初始化口令',
              'Please enter the setup token for first-time initialization',
            );
          }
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
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final canRegister = state.allowRegistration;
    final isRegister = canRegister && (_registerMode || !state.initialized);
    final isSetup = !state.initialized && !canRegister;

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
                        Row(
                          children: [
                            const BrandMark(),
                            const SizedBox(width: 12),
                            Text(
                              t('信屿', 'MailIsle'),
                              style: const TextStyle(
                                fontSize: 24,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            if (lc != 'en') ...[
                              const SizedBox(width: 10),
                              const Text(
                                'MAILISLE',
                                style: TextStyle(
                                  fontSize: 11,
                                  letterSpacing: 2,
                                  color: muted,
                                ),
                              ),
                            ],
                            const Spacer(),
                            TextButton(
                              onPressed: _busy
                                  ? null
                                  : () => state.setLocaleCode(
                                      lc == 'en' ? 'zh' : 'en',
                                    ),
                              child: Text(lc == 'en' ? '中文' : 'EN'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 36),
                        Text(
                          isRegister
                              ? t('创建你的信屿账户', 'Create your MailIsle account')
                              : isSetup
                              ? t('建立你的信屿', 'Set up your MailIsle server')
                              : t('欢迎回到信屿', 'Welcome to MailIsle'),
                          style: const TextStyle(
                            fontSize: 28,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          isRegister
                              ? t(
                                  '注册官方云服务账户，或展开下方切换为你的自托管服务器。',
                                  'Sign up on the official cloud, or switch to your self-hosted server below.',
                                )
                              : isSetup
                              ? t(
                                  '为你的 MailIsle 服务创建一个管理账户。',
                                  'Create the initial owner account for this self-hosted instance.',
                                )
                              : t(
                                  '登录你的 MailIsle 服务，开始管理多个邮箱。',
                                  'Sign in to manage all your mailboxes in one calm workspace.',
                                ),
                          style: const TextStyle(color: muted),
                        ),
                        const SizedBox(height: 22),
                        if (canRegister) ...[
                          SegmentedButton<bool>(
                            segments: [
                              ButtonSegment<bool>(
                                value: false,
                                label: Text(t('登录', 'Sign In')),
                              ),
                              ButtonSegment<bool>(
                                value: true,
                                label: Text(t('注册账号', 'Create Account')),
                              ),
                            ],
                            selected: {isRegister},
                            onSelectionChanged: _busy
                                ? null
                                : (values) => setState(() {
                                    _registerMode = values.first;
                                    _error = null;
                                  }),
                          ),
                          const SizedBox(height: 18),
                        ],
                        if (_server.text != defaultServerUrl()) ...[
                          OutlinedButton.icon(
                            onPressed: _busy
                                ? null
                                : () async {
                                    _server.text = defaultServerUrl();
                                    await _connect();
                                  },
                            icon: const Icon(Icons.cloud_outlined),
                            label: Text(
                              t('恢复官方默认服务地址', 'Use Official Cloud Server'),
                            ),
                          ),
                          const SizedBox(height: 12),
                        ],
                        ExpansionTile(
                          tilePadding: EdgeInsets.zero,
                          title: Text(
                            t('服务地址（支持自托管）', 'Server Address (Self-Hosted)'),
                            style: const TextStyle(fontSize: 13),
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
                                labelText: t('后端地址', 'Server URL'),
                                prefixIcon: const Icon(Icons.dns_outlined),
                                suffixIcon: IconButton(
                                  tooltip: t('检查连接', 'Test connection'),
                                  onPressed: _busy ? null : _connect,
                                  icon: const Icon(Icons.link_rounded),
                                ),
                              ),
                              validator: (v) => v == null || v.isEmpty
                                  ? t('请输入后端地址', 'Enter a server URL')
                                  : null,
                            ),
                            const SizedBox(height: 12),
                          ],
                        ),
                        const SizedBox(height: 14),
                        TextFormField(
                          controller: _username,
                          enabled: !_busy,
                          textInputAction: TextInputAction.next,
                          autofillHints: const [AutofillHints.username],
                          decoration: InputDecoration(
                            labelText: t('用户名', 'Username'),
                            hintText: isRegister
                                ? t(
                                    '3–100 位字母、数字或 . _ @ -',
                                    '3–100 chars: letters, digits, . _ @ -',
                                  )
                                : null,
                            prefixIcon: const Icon(
                              Icons.person_outline_rounded,
                            ),
                          ),
                          validator: (v) => v == null || v.trim().length < 3
                              ? t('用户名至少 3 个字符', 'At least 3 characters')
                              : null,
                        ),
                        const SizedBox(height: 16),
                        TextFormField(
                          controller: _password,
                          enabled: !_busy,
                          obscureText: _obscure,
                          autofillHints: isRegister || isSetup
                              ? const [AutofillHints.newPassword]
                              : const [AutofillHints.password],
                          textInputAction: isRegister
                              ? TextInputAction.next
                              : TextInputAction.done,
                          onFieldSubmitted: isRegister
                              ? null
                              : (_) => _submit(),
                          decoration: InputDecoration(
                            labelText: isRegister
                                ? t('密码（至少 8 个字符）', 'Password (8+ characters)')
                                : isSetup
                                ? t('密码（至少 6 个字符）', 'Password (6+ characters)')
                                : t('密码', 'Password'),
                            prefixIcon: const Icon(Icons.lock_outline_rounded),
                            suffixIcon: IconButton(
                              onPressed: () =>
                                  setState(() => _obscure = !_obscure),
                              tooltip: t('显示或隐藏密码', 'Show or hide password'),
                              icon: Icon(
                                _obscure
                                    ? Icons.visibility_off_outlined
                                    : Icons.visibility_outlined,
                              ),
                            ),
                          ),
                          validator: (v) {
                            if (v == null || v.isEmpty) {
                              return t('请输入密码', 'Enter your password');
                            }
                            if (isRegister && v.length < 8) {
                              return t(
                                '密码至少 8 个字符',
                                'Password must be at least 8 characters',
                              );
                            }
                            if (isSetup && v.length < 6) {
                              return t(
                                '密码至少 6 个字符',
                                'Password must be at least 6 characters',
                              );
                            }
                            return null;
                          },
                        ),
                        if (isRegister) ...[
                          const SizedBox(height: 16),
                          TextFormField(
                            controller: _confirmPassword,
                            enabled: !_busy,
                            obscureText: _obscure,
                            autofillHints: const [AutofillHints.newPassword],
                            onFieldSubmitted: (_) => _submit(),
                            decoration: InputDecoration(
                              labelText: t('确认密码', 'Confirm Password'),
                              prefixIcon: const Icon(Icons.lock_reset_outlined),
                            ),
                            validator: (v) => v != _password.text
                                ? t('两次输入的密码不一致', 'Passwords do not match')
                                : null,
                          ),
                        ],
                        if (isSetup) ...[
                          const SizedBox(height: 16),
                          TextFormField(
                            controller: _setup,
                            enabled: !_busy,
                            obscureText: true,
                            decoration: InputDecoration(
                              labelText: t('初始化口令', 'Setup Token'),
                              prefixIcon: const Icon(Icons.key_outlined),
                            ),
                            validator: (v) => v == null || v.trim().isEmpty
                                ? t('请输入初始化口令', 'Enter the setup token')
                                : null,
                          ),
                          Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: SelectableText(
                              t(
                                '口令保存在服务端数据目录的 setup-token 文件中，请向该服务的管理员获取。',
                                'Find the setup token in the server data directory (setup-token) or ask your server admin.',
                              ),
                              style: const TextStyle(
                                fontSize: 12,
                                color: muted,
                              ),
                            ),
                          ),
                        ],
                        if (_error != null || state.error != null) ...[
                          const SizedBox(height: 18),
                          Container(
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: dangerBg(context),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              _error ?? state.error!,
                              style: const TextStyle(color: Color(0xFF974E37)),
                            ),
                          ),
                        ],
                        const SizedBox(height: 24),
                        FilledButton(
                          onPressed: _busy ? null : _submit,
                          child: _busy && _socialProvider == null
                              ? const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : Text(
                                  isRegister
                                      ? t('创建账户并登录', 'Create Account')
                                      : isSetup
                                      ? t('创建并登录', 'Initialize & Sign In')
                                      : t('登录', 'Sign In'),
                                ),
                        ),
                        if (!isSetup && !isRegister && state.passwordRecovery)
                          TextButton(
                            onPressed: _busy
                                ? null
                                : () => showDialog<void>(
                                    context: context,
                                    builder: (_) => RecoverAccountDialog(
                                      username: _username.text,
                                    ),
                                  ),
                            child: Text(t('忘记密码？', 'Forgot password?')),
                          ),
                        if (!isSetup && state.socialProviders.isNotEmpty) ...[
                          const SizedBox(height: 18),
                          Row(
                            children: [
                              const Expanded(child: Divider()),
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                child: Text(
                                  t('或使用以下方式继续', 'or continue with'),
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: muted,
                                  ),
                                ),
                              ),
                              const Expanded(child: Divider()),
                            ],
                          ),
                          const SizedBox(height: 14),
                          if (state.socialProviders.contains('apple'))
                            Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: OutlinedButton.icon(
                                onPressed: _busy
                                    ? null
                                    : () => _signInWithSocial('apple'),
                                icon: const Icon(Icons.apple, size: 20),
                                label: Text(
                                  _socialProvider == 'apple'
                                      ? t(
                                          '正在等待 Apple 登录…',
                                          'Waiting for Apple sign-in…',
                                        )
                                      : t(
                                          '通过 Apple 登录',
                                          'Continue with Apple',
                                        ),
                                ),
                              ),
                            ),
                          if (state.socialProviders.contains('google'))
                            OutlinedButton.icon(
                              onPressed: _busy
                                  ? null
                                  : () => _signInWithSocial('google'),
                              icon: const Icon(
                                Icons.g_mobiledata_rounded,
                                size: 24,
                              ),
                              label: Text(
                                _socialProvider == 'google'
                                    ? t(
                                        '正在等待 Google 登录…',
                                        'Waiting for Google sign-in…',
                                      )
                                    : t(
                                        '通过 Google 登录',
                                        'Continue with Google',
                                      ),
                              ),
                            ),
                          if (_socialProvider != null)
                            Align(
                              alignment: Alignment.center,
                              child: TextButton(
                                onPressed: () => setState(() {
                                  _socialCancelled = true;
                                  _busy = false;
                                  _socialProvider = null;
                                }),
                                child: Text(t('取消浏览器登录', 'Cancel')),
                              ),
                            ),
                        ],
                        const SizedBox(height: 18),
                        Text(
                          t(
                            '各设备登录同一服务和账号，已连接的邮箱会自动出现，无需重复填写授权码。',
                            'Sign in on any device to sync connected mailboxes, drafts, and instant alerts.',
                          ),
                          style: const TextStyle(color: muted, fontSize: 12),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 14),
                        Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 12,
                          children: [
                            TextButton(
                              onPressed: () =>
                                  _openExternal('https://mailisle.com/privacy'),
                              child: Text(
                                t('隐私政策', 'Privacy'),
                                style: const TextStyle(fontSize: 12),
                              ),
                            ),
                            TextButton(
                              onPressed: () =>
                                  _openExternal('https://mailisle.com/terms'),
                              child: Text(
                                t('服务条款', 'Terms'),
                                style: const TextStyle(fontSize: 12),
                              ),
                            ),
                            TextButton(
                              onPressed: () =>
                                  _openExternal('https://mailisle.com/support'),
                              child: Text(
                                t('技术支持', 'Support'),
                                style: const TextStyle(fontSize: 12),
                              ),
                            ),
                          ],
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
                        color: softAccentBg(context),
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
                          Text(
                            t('分散的来信，\n在这里靠岸。', 'All your mail,\nin one calm harbor.'),
                            style: TextStyle(
                              fontSize: 44,
                              fontWeight: FontWeight.w700,
                              height: 1.25,
                              color: inkColor(context),
                            ),
                          ),
                          const SizedBox(height: 24),
                          Text(
                            t(
                              '把不同账号、不同域名的邮件，\n放进同一个清晰、有序的工作空间。',
                              'Bring every mailbox and domain together\nwith cross-device sync and optional self-hosting.',
                            ),
                            style: TextStyle(
                              fontSize: 17,
                              height: 1.75,
                              color: mutedColor(context),
                            ),
                          ),
                          const Spacer(),
                          Row(
                            children: [
                              const Icon(
                                Icons.devices_outlined,
                                size: 18,
                                color: accent,
                              ),
                              const SizedBox(width: 10),
                              Text(
                                t(
                                  '一个客户端 · 多个邮箱',
                                  'One client · Every mailbox',
                                ),
                                style: const TextStyle(color: accent),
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
