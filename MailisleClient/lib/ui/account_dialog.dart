import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../models.dart';
import 'theme.dart';
import 'oauth_dialog.dart';

typedef _ProviderHelp = ({String tip, String? url, String? linkLabel});

_ProviderHelp? _providerAppPasswordHelp(String providerId, String email) {
  final id = providerId.toLowerCase();
  final domain = email.contains('@')
      ? email.split('@').last.trim().toLowerCase()
      : '';
  if (id.contains('gmail') || domain == 'gmail.com' || domain == 'googlemail.com') {
    return (
      tip: trLocale(
        'Gmail 推荐使用「浏览器安全授权」；若使用密码连接，需先开启两步验证并生成 16 位应用专用密码。',
        'Gmail works best with Secure Browser OAuth. For password login, enable 2-Step Verification and generate a 16-character App Password.',
      ),
      url: 'https://myaccount.google.com/apppasswords',
      linkLabel: trLocale('获取 Google 应用专用密码', 'Open Google App Passwords'),
    );
  }
  if (id.contains('icloud') || domain == 'icloud.com' || domain == 'me.com' || domain == 'mac.com') {
    return (
      tip: trLocale(
        'iCloud 邮箱必须使用 Apple 账户里生成的「App 专用密码」，不能填 Apple ID 登录密码。',
        'iCloud Mail requires an App-Specific Password from your Apple Account (not your regular Apple ID password).',
      ),
      url: 'https://account.apple.com/account/manage',
      linkLabel: trLocale('前往 Apple 账户生成专用密码', 'Open Apple Account'),
    );
  }
  if (id == 'qq' || domain == 'qq.com' || domain == 'foxmail.com') {
    return (
      tip: trLocale(
        'QQ / Foxmail 需先在网页版「设置 → 账号」开启 IMAP/SMTP 服务，并填写生成的 16 位客户端授权码（非 QQ 密码）。',
        'Enable IMAP/SMTP in QQ Mail Settings → Account, then enter the 16-character authorization code (not your QQ password).',
      ),
      url: 'https://mail.qq.com',
      linkLabel: trLocale('打开 QQ 邮箱设置', 'Open QQ Mail'),
    );
  }
  if (id.contains('163') || id.contains('126') || domain == '163.com' || domain == '126.com' || domain == 'yeah.net') {
    return (
      tip: trLocale(
        '网易邮箱需在网页版「设置 → POP3/SMTP/IMAP」开启 IMAP/SMTP，并填写新增的客户端授权密码。',
        'Enable IMAP/SMTP in NetEase Webmail → Settings → POP3/SMTP/IMAP and use the generated client authorization password.',
      ),
      url: 'https://mail.163.com',
      linkLabel: trLocale('打开网易邮箱设置', 'Open NetEase Mail'),
    );
  }
  if (id.contains('outlook') || domain == 'outlook.com' || domain == 'hotmail.com' || domain == 'live.com') {
    return (
      tip: trLocale(
        'Outlook / Microsoft 365 多数已停用普通密码登录，请直接使用下方「浏览器安全授权」。',
        'Most Outlook / Microsoft 365 accounts block basic password login. Use Secure Browser OAuth below.',
      ),
      url: null,
      linkLabel: null,
    );
  }
  if (id.contains('fastmail') || domain == 'fastmail.com' || domain == 'fastmail.fm') {
    return (
      tip: trLocale(
        'Fastmail 请在「Settings → Privacy & Security → Integrations」创建 App Password 或 JMAP API Token。',
        'Create an App Password or JMAP API Token in Fastmail Settings → Privacy & Security → Integrations.',
      ),
      url: 'https://app.fastmail.com/settings/security/tokens',
      linkLabel: trLocale('前往 Fastmail 令牌设置', 'Open Fastmail Tokens'),
    );
  }
  if (id.contains('yahoo') || domain == 'yahoo.com') {
    return (
      tip: trLocale(
        'Yahoo 邮箱需在账户安全页生成 App Password 后填写。',
        'Yahoo Mail requires an App Password generated in Account Security.',
      ),
      url: 'https://login.yahoo.com/myaccount/security/app-password',
      linkLabel: trLocale('获取 Yahoo 应用密码', 'Open Yahoo App Passwords'),
    );
  }
  return null;
}

bool _looksLikeAuthError(String error) {
  final lower = error.toLowerCase();
  return lower.contains('授权') ||
      lower.contains('密码') ||
      lower.contains('auth') ||
      lower.contains('password') ||
      lower.contains('credential') ||
      lower.contains('535') ||
      lower.contains('login');
}

Future<void> showAccountDialog(BuildContext context, {MailAccount? account}) =>
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AccountDialog(account: account),
    );

class AccountDialog extends StatefulWidget {
  const AccountDialog({super.key, this.account});
  final MailAccount? account;
  @override
  State<AccountDialog> createState() => _AccountDialogState();
}

class _AccountDialogState extends State<AccountDialog> {
  final _form = GlobalKey<FormState>();
  final _name = TextEditingController(),
      _email = TextEditingController(),
      _username = TextEditingController(),
      _secret = TextEditingController(),
      _aliases = TextEditingController(),
      _signature = TextEditingController();
  final _imap = TextEditingController(),
      _jmap = TextEditingController(),
      _smtp = TextEditingController(),
      _imapPort = TextEditingController(text: '993'),
      _smtpPort = TextEditingController(text: '465');
  String _provider = 'custom',
      _protocol = 'IMAP_SMTP',
      _imapSecurity = 'TLS',
      _smtpSecurity = 'TLS',
      _auth = 'PASSWORD';
  bool _busy = false, _verify = true, _saveSent = false, _bound = false;
  String? _error;
  String _previousEmail = '';
  Timer? _identifyTimer;
  ({String domain, Completer<void> abort, Future<void> future})? _identification;
  bool _expandedByDiscovery = false,
      _advanced = false,
      _manual = false,
      _discovering = false,
      _showSecret = false;
  String? _resolvedDomain, _discoveryNote;
  ProviderPreset? _appliedPreset;
  final _recognizedProviders = <String, ProviderPreset>{};
  bool _validEmail(String value) =>
      value.length <= 254 &&
      RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(value);

  String? _emailDomain(String email) => _validEmail(email)
      ? email.substring(email.lastIndexOf('@') + 1).toLowerCase()
      : null;

  void _cancelIdentification() {
    _identifyTimer?.cancel();
    _identifyTimer = null;
    final request = _identification;
    _identification = null;
    request?.abort.complete();
  }

  void _manualConfiguration() {
    _cancelIdentification();
    setState(() {
      _manual = true;
      _expandedByDiscovery = false;
      _discovering = false;
      _discoveryNote = trLocale('使用手动连接配置', 'Using manual connection settings');
    });
  }

  void _emailChanged(String value) {
    final email = value.trim();
    final domain = _emailDomain(email);
    final previousEmail = _previousEmail;
    if (_username.text.isEmpty || _username.text == _previousEmail) {
      _username.text = email;
    }
    _previousEmail = email;
    if (!_manual &&
        domain != null &&
        domain == _emailDomain(previousEmail) &&
        (_resolvedDomain == domain ||
            _identification?.domain == domain ||
            _identifyTimer?.isActive == true)) {
      if (_error != null) setState(() => _error = null);
      return;
    }
    _cancelIdentification();
    final recognized = _recognizedProviders[domain];
    setState(() {
      _error = null;
      _discovering = false;
      if (!_manual) {
        _resolvedDomain = recognized == null ? null : domain;
        if (recognized == null) {
          _apply(
            ProviderPreset(
              'custom',
              trLocale('其他邮箱', 'Other Mailbox'),
              null,
              null,
              '',
            ),
          );
          _discoveryNote = null;
        } else {
          _applyRecognizedPreset(recognized);
        }
      }
    });
    if (!_manual && domain != null && recognized == null) {
      _identifyTimer = Timer(
        const Duration(milliseconds: 500),
        () => unawaited(_identify(_email.text.trim())),
      );
    }
  }

  Future<void> _identify(String email) {
    final domain = _emailDomain(email);
    if (_manual || domain == null) return Future.value();
    final pending = _identification;
    if (pending != null && pending.domain == domain) return pending.future;
    _cancelIdentification();
    final abort = Completer<void>(), result = Completer<void>();
    _identification = (domain: domain, abort: abort, future: result.future);
    result.complete(_runIdentification(email, domain, abort));
    return result.future;
  }

  Future<void> _runIdentification(
    String email,
    String domain,
    Completer<void> abort,
  ) async {
    bool current() => mounted && !abort.isCompleted && !_manual;
    setState(() {
      _discovering = true;
      _discoveryNote = null;
    });
    try {
      final result = await context.read<AppState>().api.request(
        'POST',
        '/providers/discover',
        body: {'email': email},
        timeout: const Duration(seconds: 8),
        abortTrigger: abort.future,
      ) as Json;
      if (!current()) return;
      setState(() {
        _resolvedDomain = domain;
        if (result['provider'] != null) {
          final preset = ProviderPreset.fromJson(result['provider']);
          _recognizedProviders[domain] = preset;
          _applyRecognizedPreset(preset);
        } else {
          _recognizedProviders.remove(domain);
          _advanced = true;
          _expandedByDiscovery = true;
          _discoveryNote = trLocale(
            '暂未识别邮箱服务，请选择服务商或填写服务器。',
            'Provider not recognized. Choose a provider or enter server details.',
          );
        }
      });
    } catch (_) {
      if (!current()) return;
      setState(() {
        _advanced = true;
        _expandedByDiscovery = true;
        _discoveryNote = trLocale(
          '暂时无法自动识别，可以重试或手动配置。',
          'Auto-detection unavailable. Retry or configure manually.',
        );
      });
    } finally {
      if (current()) {
        _identification = null;
        setState(() => _discovering = false);
      }
    }
  }

  void _applyRecognizedPreset(ProviderPreset preset) {
    _apply(preset);
    if (_expandedByDiscovery) _advanced = false;
    _expandedByDiscovery = false;
    _discoveryNote = trLocale(
      '已识别 ${preset.name}',
      'Detected ${preset.name}',
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_bound) return;
    _bound = true;
    unawaited(context.read<AppState>().loadProviderPresets());
    final a = widget.account;
    if (a != null) {
      _manual = true;
      _discoveryNote = trLocale(
        '使用已保存的连接配置',
        'Using saved connection settings',
      );
      _name.text = a.name;
      _email.text = a.email;
      _previousEmail = a.email;
      _username.text = a.username;
      _imap.text = a.imap.host;
      _imapPort.text = '${a.imap.port}';
      _smtp.text = a.smtp.host;
      _smtpPort.text = '${a.smtp.port}';
      _provider = a.providerId;
      _protocol = a.protocol;
      _jmap.text = a.jmapUrl ?? '';
      _imapSecurity = a.imap.security;
      _smtpSecurity = a.smtp.security;
      _auth = a.authType;
      _saveSent = a.saveSentCopy;
      _aliases.text = a.identities
          .where((i) => i.email != a.email)
          .map((i) => i.email)
          .join('\n');
      _signature.text = a.signature;
    }
  }

  void _apply(ProviderPreset p) {
    _appliedPreset = p;
    _provider = p.id;
    _protocol = p.protocol;
    _jmap.text = p.jmapUrl ?? '';
    if (p.id == 'fastmail_jmap') _auth = 'OAUTH2';
    if (p.imap != null) {
      _imap.text = p.imap!.host;
      _imapPort.text = '${p.imap!.port}';
      _imapSecurity = p.imap!.security;
    } else {
      _imap.clear();
      _imapPort.text = '993';
      _imapSecurity = 'TLS';
    }
    if (p.smtp != null) {
      _smtp.text = p.smtp!.host;
      _smtpPort.text = '${p.smtp!.port}';
      _smtpSecurity = p.smtp!.security;
    } else {
      _smtp.clear();
      _smtpPort.text = '465';
      _smtpSecurity = 'TLS';
    }
  }

  @override
  void dispose() {
    _cancelIdentification();
    for (final c in [
      _name,
      _email,
      _username,
      _secret,
      _aliases,
      _signature,
      _imap,
      _jmap,
      _smtp,
      _imapPort,
      _smtpPort,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  String? _required(String? v) => v == null || v.trim().isEmpty
      ? trLocale('请填写此项', 'Required')
      : null;
  Future<void> _save() async {
    if (_busy || !_form.currentState!.validate()) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final email = _email.text.trim();
      if (!_manual && _resolvedDomain != _emailDomain(email)) {
        await _identify(email);
      }
      if (!mounted) return;
      if (_protocol == 'IMAP_SMTP' &&
          (_imap.text.trim().isEmpty ||
              _smtp.text.trim().isEmpty ||
              int.tryParse(_imapPort.text) == null ||
              int.tryParse(_smtpPort.text) == null)) {
        setState(() {
          _advanced = true;
          _error = trLocale(
            '请先补全收信和发信服务器。',
            'Complete incoming and outgoing server settings first.',
          );
        });
        return;
      }
      if (_protocol == 'JMAP' && _jmap.text.trim().isEmpty) {
        setState(() {
          _advanced = true;
          _error = trLocale('请填写 JMAP 会话地址。', 'Enter the JMAP session URL.');
        });
        return;
      }
      if (!_form.currentState!.validate()) return;
      final name = _name.text.trim().isEmpty
          ? email.split('@').first
          : _name.text.trim();
      await context.read<AppState>().saveAccount({
        'name': name,
        'email': _email.text.trim(),
        'providerId': _provider,
        'protocol': _protocol,
        if (_protocol == 'JMAP') 'jmapUrl': _jmap.text.trim(),
        'username': _username.text.trim().isEmpty
            ? email
            : _username.text.trim(),
        'authType': _auth,
        'secret': _secret.text.isEmpty ? null : _secret.text,
        'imap': {
          'host': _imap.text.trim(),
          'port': int.parse(_imapPort.text),
          'security': _imapSecurity,
        },
        'smtp': {
          'host': _smtp.text.trim(),
          'port': int.parse(_smtpPort.text),
          'security': _smtpSecurity,
        },
        'identities': _aliases.text
            .split(RegExp(r'[\n,，;；]+'))
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .map((e) => {'email': e, 'name': name})
            .toList(),
        'signature': _signature.text.trim(),
        'verifyConnection': _verify,
        'saveSentCopy': _saveSent,
      }, id: widget.account?.id);
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _endpoint(
    String title,
    TextEditingController host,
    TextEditingController port,
    String security,
    ValueChanged<String> change,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
      const SizedBox(height: 10),
      TextFormField(
        enabled: !_busy,
        controller: host,
        decoration: InputDecoration(
          labelText: trLocale('服务器主机名', 'Server host'),
          hintText: trLocale('例如 imap.example.com', 'e.g. imap.example.com'),
        ),
        onChanged: (_) => _manualConfiguration(),
        validator: _required,
      ),
      const SizedBox(height: 12),
      Row(
        children: [
          Expanded(
            child: TextFormField(
              enabled: !_busy,
              controller: port,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(labelText: trLocale('端口', 'Port')),
              onChanged: (_) => _manualConfiguration(),
              validator: (v) {
                final p = int.tryParse(v ?? '');
                return p == null || p < 1 || p > 65535
                    ? trLocale('端口无效', 'Invalid port')
                    : null;
              },
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: DropdownButtonFormField<String>(
              key: ValueKey('$title:$security'),
              isExpanded: true,
              initialValue: security,
              decoration: InputDecoration(
                labelText: trLocale('连接安全', 'Security'),
              ),
              items: const [
                DropdownMenuItem(value: 'TLS', child: Text('TLS')),
                DropdownMenuItem(value: 'STARTTLS', child: Text('STARTTLS')),
              ],
              onChanged: _busy
                  ? null
                  : (v) {
                      if (v != null) {
                        _manualConfiguration();
                        change(v);
                      }
                    },
            ),
          ),
        ],
      ),
    ],
  );
  Future<void> _oauth() async {
    final linked = await showOAuthConnect(
      context,
      email: _email.text.trim(),
      providerId: _provider,
      account:
          widget.account != null &&
              ['gmail', 'outlook'].contains(widget.account!.providerId)
          ? widget.account
          : null,
    );
    if (linked == true && mounted) Navigator.pop(context);
  }

  Widget _advancedSettings(List<ProviderPreset> presets) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Divider(),
      const SizedBox(height: 16),
      if (presets.isNotEmpty) ...[
        DropdownButtonFormField<String>(
          key: ValueKey('provider:$_provider'),
          initialValue: presets.any((p) => p.id == _provider)
              ? _provider
              : null,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: trLocale('邮箱服务', 'Mail Provider'),
          ),
          items: presets
              .map(
                (p) => DropdownMenuItem(
                  value: p.id,
                  child: Text(p.name, overflow: TextOverflow.ellipsis),
                ),
              )
              .toList(),
          onChanged: _busy
              ? null
              : (v) {
                  if (v == null) return;
                  _manualConfiguration();
                  setState(() => _apply(presets.firstWhere((p) => p.id == v)));
                },
        ),
        const SizedBox(height: 14),
      ],
      TextFormField(
        enabled: !_busy,
        controller: _name,
        maxLength: 100,
        decoration: InputDecoration(
          labelText: trLocale('账户名称（可选）', 'Account name (optional)'),
          hintText: trLocale('留空使用邮箱名称', 'Leave blank to use mailbox name'),
          counterText: '',
        ),
      ),
      const SizedBox(height: 14),
      TextFormField(
        enabled: !_busy,
        controller: _username,
        decoration: InputDecoration(
          labelText: trLocale('服务器登录名', 'Server username'),
          helperText: trLocale(
            '通常与邮箱地址相同，已自动填写',
            'Usually the same as your email address, auto-filled',
          ),
        ),
        onChanged: (_) => _manualConfiguration(),
      ),
      const SizedBox(height: 14),
      DropdownButtonFormField<String>(
        key: ValueKey('auth:$_auth'),
        initialValue: _auth,
        isExpanded: true,
        decoration: InputDecoration(
          labelText: trLocale('授权方式', 'Authentication'),
        ),
        items: [
          DropdownMenuItem(
            value: 'PASSWORD',
            child: Text(
              trLocale('密码 / 客户端授权码', 'Password / App password'),
            ),
          ),
          DropdownMenuItem(
            value: 'OAUTH2',
            child: Text(
              trLocale('OAuth2 访问令牌（手动）', 'OAuth2 Access Token (Manual)'),
            ),
          ),
        ],
        onChanged: _busy
            ? null
            : (v) {
                _manualConfiguration();
                setState(() => _auth = v!);
              },
      ),
      const SizedBox(height: 20),
      if (_protocol == 'JMAP')
        TextFormField(
          controller: _jmap,
          enabled: !_busy,
          decoration: InputDecoration(
            labelText: trLocale('JMAP 会话地址', 'JMAP session URL'),
            hintText: 'https://mail.example.com/.well-known/jmap',
          ),
          validator: _required,
        ),
      if (_protocol == 'IMAP_SMTP') ...[
        _endpoint(
          trLocale('收信 · IMAP', 'Incoming · IMAP'),
          _imap,
          _imapPort,
          _imapSecurity,
          (v) => setState(() => _imapSecurity = v),
        ),
        const SizedBox(height: 20),
        _endpoint(
          trLocale('发信 · SMTP', 'Outgoing · SMTP'),
          _smtp,
          _smtpPort,
          _smtpSecurity,
          (v) => setState(() => _smtpSecurity = v),
        ),
      ],
      const SizedBox(height: 20),
      TextFormField(
        enabled: !_busy,
        controller: _aliases,
        minLines: 2,
        maxLines: 4,
        decoration: InputDecoration(
          labelText: trLocale('其他发信地址（可选）', 'Other sender addresses (optional)'),
          hintText: trLocale(
            '每行一个已由服务商授权的地址',
            'One provider-authorized address per line',
          ),
        ),
      ),
      const SizedBox(height: 14),
      TextFormField(
        enabled: !_busy,
        controller: _signature,
        minLines: 2,
        maxLines: 5,
        maxLength: 2000,
        decoration: InputDecoration(
          labelText: trLocale('发件签名（可选）', 'Email signature (optional)'),
          hintText: trLocale(
            '写信、回复或转发时将自动附在邮件末尾',
            'Automatically appended when composing, replying, or forwarding',
          ),
          counterText: '',
        ),
      ),
      const SizedBox(height: 8),
      CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        value: _verify,
        onChanged: _busy ? null : (v) => setState(() => _verify = v!),
        title: Text(
          trLocale(
            '保存前检查收信和发信连接',
            'Verify incoming & outgoing connections before saving',
          ),
          style: const TextStyle(fontSize: 13),
        ),
      ),
      if (_protocol == 'IMAP_SMTP')
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          value: _saveSent,
          onChanged: _busy ? null : (v) => setState(() => _saveSent = v!),
          title: Text(
            trLocale('额外保存一份到已发送文件夹', 'Save an extra copy to Sent folder'),
            style: const TextStyle(fontSize: 13),
          ),
          subtitle: Text(
            trLocale(
              '仅在服务商不自动保存时开启，避免重复归档。',
              'Enable only if your provider does not auto-save sent mail.',
            ),
            style: const TextStyle(fontSize: 12),
          ),
        ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final presets = context.select((AppState state) => state.providers);
    final provider =
        _appliedPreset ?? presets.where((p) => p.id == _provider).firstOrNull;
    final identified = provider?.imap != null && provider?.smtp != null;
    return PopScope(
      canPop: !_busy,
      child: Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 540),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Form(
              key: _form,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      const BrandMark(size: 32),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          widget.account == null
                              ? trLocale('连接一个邮箱', 'Connect a Mailbox')
                              : trLocale('邮箱连接设置', 'Mailbox Settings'),
                          style: Theme.of(context).textTheme.titleLarge
                              ?.copyWith(fontSize: 21),
                        ),
                      ),
                      IconButton(
                        onPressed: _busy ? null : () => Navigator.pop(context),
                        icon: const Icon(Icons.close, size: 20),
                        tooltip: trLocale('关闭', 'Close'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    trLocale(
                      '输入邮箱地址，信屿会自动配置连接。',
                      'Enter your email address and MailIsle will configure the connection.',
                    ),
                    style: const TextStyle(fontSize: 13, color: muted),
                  ),
                  const SizedBox(height: 22),
                  Flexible(
                    child: SingleChildScrollView(
                      child: AbsorbPointer(
                        absorbing: _busy,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            TextFormField(
                              controller: _email,
                              enabled: !_busy,
                              keyboardType: TextInputType.emailAddress,
                              textInputAction: TextInputAction.next,
                              autocorrect: false,
                              enableSuggestions: false,
                              decoration: InputDecoration(
                                labelText: trLocale('邮箱地址', 'Email Address'),
                                hintText: 'name@example.com',
                                prefixIcon: const Icon(
                                  Icons.alternate_email,
                                  size: 20,
                                ),
                              ),
                              validator: (v) => _validEmail((v ?? '').trim())
                                  ? null
                                  : trLocale(
                                      '请输入完整的邮箱地址',
                                      'Enter a valid email address',
                                    ),
                              onChanged: _emailChanged,
                            ),
                            if (_discovering || _discoveryNote != null) ...[
                              const SizedBox(height: 12),
                              Container(
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: subtleBg(context),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (_discovering)
                                      const Padding(
                                        padding: EdgeInsets.only(top: 2),
                                        child: SizedBox(
                                          width: 15,
                                          height: 15,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        ),
                                      )
                                    else
                                      Icon(
                                        identified
                                            ? Icons.check_circle_outline
                                            : Icons.info_outline,
                                        size: 18,
                                        color: accent,
                                      ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        _discovering
                                            ? trLocale(
                                                '正在识别邮箱…',
                                                'Detecting mail provider…',
                                              )
                                            : _discoveryNote!,
                                        style: const TextStyle(
                                          fontSize: 12,
                                          color: accent,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                            const SizedBox(height: 18),
                            TextFormField(
                              controller: _secret,
                              enabled: !_busy,
                              obscureText: !_showSecret,
                              enableSuggestions: false,
                              autocorrect: false,
                              decoration: InputDecoration(
                                labelText: _auth == 'OAUTH2'
                                    ? trLocale('访问令牌', 'Access Token')
                                    : trLocale(
                                        '密码 / 授权码',
                                        'Password / App Password',
                                      ),
                                helperText: widget.account == null
                                    ? trLocale(
                                        'QQ、网易等邮箱请使用客户端授权码',
                                        'Use an app password for QQ, NetEase, etc.',
                                      )
                                    : trLocale(
                                        '留空保留原凭据；修改连接后需重新填写',
                                        'Leave blank to keep existing credentials; re-enter if connection changes',
                                      ),
                                helperMaxLines: 2,
                                suffixIcon: IconButton(
                                  onPressed: () => setState(
                                    () => _showSecret = !_showSecret,
                                  ),
                                  tooltip: _showSecret
                                      ? trLocale('隐藏授权码', 'Hide secret')
                                      : trLocale('显示授权码', 'Show secret'),
                                  icon: Icon(
                                    _showSecret
                                        ? Icons.visibility_off_outlined
                                        : Icons.visibility_outlined,
                                    size: 20,
                                  ),
                                ),
                              ),
                              validator: (v) =>
                                  widget.account == null &&
                                      (v == null || v.isEmpty)
                                  ? trLocale('请输入授权凭据', 'Enter credentials')
                                  : null,
                            ),
                            if (provider != null &&
                                provider.hint.isNotEmpty &&
                                (identified || _advanced))
                              Padding(
                                padding: const EdgeInsets.only(top: 12),
                                child: Text(
                                  provider.hint,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: muted,
                                  ),
                                ),
                              ),
                            if (_providerAppPasswordHelp(
                                  _provider,
                                  _email.text.trim(),
                                )
                                case final help?)
                              Padding(
                                padding: const EdgeInsets.only(top: 10),
                                child: Container(
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .surfaceContainerHighest
                                        .withValues(alpha: 0.45),
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        help.tip,
                                        style: const TextStyle(
                                          fontSize: 12,
                                          height: 1.45,
                                        ),
                                      ),
                                      if (help.url != null &&
                                          help.linkLabel != null) ...[
                                        const SizedBox(height: 4),
                                        InkWell(
                                          onTap: () => launchUrl(
                                            Uri.parse(help.url!),
                                            mode:
                                                LaunchMode.externalApplication,
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              const Icon(
                                                Icons.open_in_new,
                                                size: 13,
                                                color: accent,
                                              ),
                                              const SizedBox(width: 4),
                                              Text(
                                                help.linkLabel!,
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.w600,
                                                  color: accent,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                            const SizedBox(height: 10),
                            TextButton.icon(
                              onPressed: _busy ? null : _oauth,
                              icon: const Icon(Icons.open_in_new, size: 16),
                              label: Text(
                                trLocale(
                                  'Gmail / Outlook：浏览器安全授权',
                                  'Gmail / Outlook: Secure Browser OAuth',
                                ),
                                style: const TextStyle(fontSize: 12),
                              ),
                            ),
                            Row(
                              children: [
                                Expanded(
                                  child: TextButton.icon(
                                    style: TextButton.styleFrom(
                                      alignment: Alignment.centerLeft,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 4,
                                      ),
                                    ),
                                    onPressed: () =>
                                        setState(() => _advanced = !_advanced),
                                    icon: Icon(
                                      _advanced
                                          ? Icons.expand_less
                                          : Icons.tune,
                                      size: 17,
                                    ),
                                    label: Text(
                                      _advanced
                                          ? trLocale(
                                              '收起更多选项',
                                              'Hide advanced options',
                                            )
                                          : trLocale(
                                              '手动配置与更多选项',
                                              'Manual setup & more options',
                                            ),
                                      style: const TextStyle(fontSize: 12),
                                    ),
                                  ),
                                ),
                                if (_manual ||
                                    (_discoveryNote != null && !identified))
                                  TextButton(
                                    onPressed: _validEmail(_email.text.trim())
                                        ? () {
                                            setState(() => _manual = false);
                                            unawaited(
                                              _identify(_email.text.trim()),
                                            );
                                          }
                                        : null,
                                    child: Text(
                                      trLocale('自动识别', 'Auto-detect'),
                                      style: const TextStyle(fontSize: 12),
                                    ),
                                  ),
                              ],
                            ),
                            if (_advanced) _advancedSettings(presets),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _error!,
                            style: TextStyle(
                              fontSize: 12,
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                          if (_looksLikeAuthError(_error!))
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: Text(
                                trLocale(
                                  '排障提示：请确认已在邮箱网页端开启 IMAP/SMTP 服务，并填写「应用专用密码 / 授权码」（不要填网页登录密码）。',
                                  'Tip: Make sure IMAP/SMTP is enabled in webmail and enter an App Password / authorization code (not your regular login password).',
                                ),
                                style: const TextStyle(
                                  fontSize: 11.5,
                                  color: muted,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: _busy ? null : _save,
                    icon: _busy
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.link, size: 18),
                    label: Text(
                      _busy
                          ? (_verify
                                ? trLocale('正在检查连接…', 'Checking connection…')
                                : trLocale('正在保存…', 'Saving…'))
                          : widget.account == null
                          ? trLocale('连接邮箱', 'Connect Mailbox')
                          : trLocale('保存邮箱', 'Save Mailbox'),
                    ),
                  ),
                  if (!_advanced)
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Text(
                        _verify
                            ? trLocale(
                                '连接时自动检查收信与发信',
                                'Automatically checks incoming & outgoing mail on connect',
                              )
                            : trLocale(
                                '已关闭连接检查，可在更多选项中开启',
                                'Connection check is off; enable it in advanced options',
                              ),
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 11, color: muted),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
