import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import '../platform/desktop_notifications.dart';
import 'theme.dart';

Future<void> showPushSettings(BuildContext context) => showDialog<void>(
  context: context,
  builder: (_) => const _PushSettingsDialog(),
);

class _PushSettingsDialog extends StatefulWidget {
  const _PushSettingsDialog();

  @override
  State<_PushSettingsDialog> createState() => _PushSettingsDialogState();
}

class _PushSettingsDialogState extends State<_PushSettingsDialog> {
  bool _loading = true;
  bool _busy = false;
  bool _showPreview = true;
  List<String> _nativePlatforms = const [];
  List<String> _registeredDevices = const [];
  List<Json> _webhooks = const [];
  String? _loadError;
  String? _statusMessage;

  bool _adding = false;
  String _kind = 'BARK';
  final _name = TextEditingController();
  final _url = TextEditingController();
  final _token = TextEditingController();

  @override
  void initState() {
    super.initState();
    _reload();
  }

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    _token.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final data = await context.read<AppState>().loadPushSettings();
      if (!mounted) return;
      _applyData(data);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = e.toString();
      });
    }
  }

  void _applyData(Json data) {
    setState(() {
      _loading = false;
      _showPreview = data['showPreview'] != false;
      _nativePlatforms = ((data['nativePlatforms'] as List?) ?? const [])
          .map((e) => e.toString())
          .toList();
      _registeredDevices = ((data['registeredDevices'] as List?) ?? const [])
          .map((e) => e.toString())
          .toList();
      _webhooks = ((data['webhooks'] as List?) ?? const []).cast<Json>();
    });
  }

  Future<void> _togglePreview(bool value) async {
    setState(() {
      _showPreview = value;
      _busy = true;
    });
    try {
      final data = await context.read<AppState>().updatePushShowPreview(value);
      if (mounted) _applyData(data);
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _registerNative() async {
    setState(() {
      _busy = true;
      _statusMessage = null;
    });
    try {
      final msg = await context.read<AppState>().registerMobilePush(
        force: true,
      );
      if (!mounted) return;
      if (msg != null && msg.isNotEmpty) {
        setState(() => _statusMessage = msg);
      }
      await _reload();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveWebhook() async {
    final url = _url.text.trim();
    if (url.isEmpty) {
      showError(context, trLocale('请填写 HTTPS 推送地址', 'Enter an HTTPS push URL'));
      return;
    }
    setState(() => _busy = true);
    try {
      await context.read<AppState>().createPushWebhook(
        name: _name.text.trim().isEmpty ? _kind : _name.text.trim(),
        kind: _kind,
        url: url,
        token: _token.text.trim(),
      );
      _name.clear();
      _url.clear();
      _token.clear();
      if (mounted) setState(() => _adding = false);
      await _reload();
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _urlHint(String lc) => switch (_kind) {
    'BARK' => trCode(lc, 'https://api.day.app/你的BarkKey', 'https://api.day.app/YOUR_BARK_KEY'),
    'NTFY' => trCode(lc, 'https://ntfy.sh/你的专属主题名', 'https://ntfy.sh/your-private-topic'),
    _ => 'https://example.com/webhook',
  };

  @override
  Widget build(BuildContext context) {
    final lc = context.select((AppState s) => s.localeCode);
    String t(String zh, String en) => trCode(lc, zh, en);
    final phone = MediaQuery.sizeOf(context).width < 600;
    return Dialog(
      insetPadding: phone
          ? const EdgeInsets.symmetric(horizontal: 12, vertical: 20)
          : const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 720),
        child: Padding(
          padding: EdgeInsets.all(phone ? 18 : 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      t('后台推送与通知', 'Push & Notifications'),
                      style: const TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _loadError != null
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              _loadError!,
                              style: TextStyle(color: mutedColor(context)),
                            ),
                            const SizedBox(height: 12),
                            OutlinedButton(
                              onPressed: _reload,
                              child: Text(t('重试', 'Retry')),
                            ),
                          ],
                        ),
                      )
                    : ListView(
                        children: [
                          Container(
                            decoration: BoxDecoration(
                              border: Border.all(color: borderLine(context)),
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: SwitchListTile(
                              value: _showPreview,
                              onChanged: _busy ? null : _togglePreview,
                              title: Text(
                                t('通知栏显示发件人与主题', 'Show sender & subject in alerts'),
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 14,
                                ),
                              ),
                              subtitle: Text(
                                _showPreview
                                    ? t('新邮件到达时展示发件人和主题', 'Display sender and subject when new mail arrives')
                                    : t('隐私模式：仅提示“信屿 MailIsle：收到一封新邮件”', 'Privacy mode: only show "New email received"'),
                                style: TextStyle(
                                  fontSize: 12,
                                  color: mutedColor(context),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 16),
                          Text(
                            t('系统原生推送（APNs / FCM / 鸿蒙 Push Kit）', 'Native Push (APNs / FCM / Push Kit)'),
                            style: const TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 14,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Container(
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              border: Border.all(color: borderLine(context)),
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  _nativePlatforms.isEmpty
                                      ? t('服务端暂未配置原生推送密钥。配置环境变量后即自动开启。', 'Native push keys are not configured on this server yet.')
                                      : t('服务端已开启平台：${_nativePlatforms.join("、")}', 'Enabled on server: ${_nativePlatforms.join(", ")}'),
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: mutedColor(context),
                                  ),
                                ),
                                if (_registeredDevices.isNotEmpty) ...[
                                  const SizedBox(height: 6),
                                  Text(
                                    t('当前账号已注册设备：${_registeredDevices.join("、")}', 'Registered devices: ${_registeredDevices.join(", ")}'),
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: accent,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 10),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    if (DesktopNotifications.supported)
                                      OutlinedButton.icon(
                                        onPressed: _busy
                                            ? null
                                            : () async {
                                                setState(() {
                                                  _busy = true;
                                                  _statusMessage = null;
                                                });
                                                try {
                                                  final ok =
                                                      await DesktopNotifications.requestPermission();
                                                  if (!mounted) return;
                                                  if (!ok) {
                                                    setState(
                                                      () => _statusMessage = t(
                                                        '请在 macOS「系统设置 → 通知 → 信屿」中开启允许通知',
                                                        'Please enable notifications for MailIsle in macOS System Settings → Notifications',
                                                      ),
                                                    );
                                                    return;
                                                  }
                                                  await DesktopNotifications.show(
                                                    id: 'mailisle-test-${DateTime.now().millisecondsSinceEpoch}',
                                                    title: t('信屿 MailIsle', 'MailIsle'),
                                                    body: _showPreview
                                                        ? t('macOS 桌面横幅通知已开启，新邮件到达时将显示发件人与主题', 'Desktop notifications are enabled. New mail alerts will show sender & subject.')
                                                        : t('macOS 桌面横幅通知已开启（隐私模式）', 'Desktop notifications are enabled (privacy mode).'),
                                                  );
                                                  if (mounted) {
                                                    setState(
                                                      () => _statusMessage = t(
                                                        '桌面测试通知已发送成功',
                                                        'Test desktop notification sent successfully',
                                                      ),
                                                    );
                                                  }
                                                } finally {
                                                  if (mounted) {
                                                    setState(() => _busy = false);
                                                  }
                                                }
                                              },
                                        icon: const Icon(
                                          Icons.notifications_active_outlined,
                                          size: 17,
                                        ),
                                        label: Text(t('发送 macOS 测试横幅', 'Send Test Desktop Banner')),
                                      )
                                    else
                                      OutlinedButton.icon(
                                        onPressed: _busy ? null : _registerNative,
                                        icon: const Icon(
                                          Icons.notifications_active_outlined,
                                          size: 17,
                                        ),
                                        label: Text(t('注册 / 刷新本机推送', 'Register / Refresh Device Push')),
                                      ),
                                  ],
                                ),
                                if (_statusMessage != null) ...[
                                  const SizedBox(height: 8),
                                  Text(
                                    _statusMessage!,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: _statusMessage!.contains('成功') ||
                                              _statusMessage!.toLowerCase().contains('success')
                                          ? accent
                                          : mutedColor(context),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(height: 18),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  t('通用推送通道（Bark / ntfy / Webhook）', 'Universal Channels (Bark / ntfy / Webhook)'),
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w700,
                                    fontSize: 14,
                                  ),
                                ),
                              ),
                              TextButton.icon(
                                onPressed: _busy
                                    ? null
                                    : () => setState(() => _adding = !_adding),
                                icon: Icon(
                                  _adding ? Icons.close : Icons.add,
                                  size: 17,
                                ),
                                label: Text(_adding ? t('取消', 'Cancel') : t('添加', 'Add')),
                              ),
                            ],
                          ),
                          Text(
                            t(
                              '无需等待商店证书，配置 HTTPS 推送地址后立即生效，收到新邮件自动推送到手机或群机器人。',
                              'Configure any HTTPS Bark, ntfy, or custom Webhook endpoint for instant alerts.',
                            ),
                            style: TextStyle(
                              fontSize: 12,
                              color: mutedColor(context),
                            ),
                          ),
                          if (_adding) ...[
                            const SizedBox(height: 12),
                            Container(
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: subtleBg(context),
                                border: Border.all(color: borderLine(context)),
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  SegmentedButton<String>(
                                    style: SegmentedButton.styleFrom(
                                      visualDensity: VisualDensity.compact,
                                    ),
                                    segments: const [
                                      ButtonSegment(
                                        value: 'BARK',
                                        label: Text('Bark'),
                                      ),
                                      ButtonSegment(
                                        value: 'NTFY',
                                        label: Text('ntfy'),
                                      ),
                                      ButtonSegment(
                                        value: 'WEBHOOK',
                                        label: Text('Webhook'),
                                      ),
                                    ],
                                    selected: {_kind},
                                    onSelectionChanged: (v) =>
                                        setState(() => _kind = v.first),
                                  ),
                                  const SizedBox(height: 10),
                                  TextField(
                                    controller: _name,
                                    decoration: InputDecoration(
                                      labelText: t('通道名称（可选）', 'Channel Name (Optional)'),
                                      hintText: t('例如：我的 iPhone Bark', 'e.g. My iPhone Bark'),
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  TextField(
                                    controller: _url,
                                    keyboardType: TextInputType.url,
                                    decoration: InputDecoration(
                                      labelText: t('HTTPS 推送地址', 'HTTPS Push URL'),
                                      hintText: _urlHint(lc),
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  TextField(
                                    controller: _token,
                                    obscureText: true,
                                    decoration: InputDecoration(
                                      labelText: t('Bearer Token（可选）', 'Bearer Token (Optional)'),
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                  FilledButton(
                                    onPressed: _busy ? null : _saveWebhook,
                                    child: Text(t('保存推送通道', 'Save Channel')),
                                  ),
                                ],
                              ),
                            ),
                          ],
                          const SizedBox(height: 10),
                          if (_webhooks.isEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              child: Text(
                                t('尚未添加通用推送通道。', 'No webhook channels added yet.'),
                                style: TextStyle(
                                  fontSize: 12,
                                  color: mutedColor(context),
                                ),
                              ),
                            )
                          else
                            ..._webhooks.map((w) {
                              final id = w['id'] as String;
                              final name = w['name'] as String? ?? 'Webhook';
                              final kind = w['kind'] as String? ?? 'WEBHOOK';
                              final masked = w['urlMasked'] as String? ?? '';
                              final enabled = w['enabled'] == true;
                              return Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 8,
                                  ),
                                  decoration: BoxDecoration(
                                    border: Border.all(
                                      color: borderLine(context),
                                    ),
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              '$name · $kind',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                fontWeight: FontWeight.w600,
                                                fontSize: 13,
                                              ),
                                            ),
                                            Text(
                                              masked,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: mutedColor(context),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      TextButton(
                                        onPressed: _busy
                                            ? null
                                            : () async {
                                                setState(() => _busy = true);
                                                try {
                                                  final res = await context
                                                      .read<AppState>()
                                                      .testPushWebhook(id);
                                                  if (context.mounted) {
                                                    showError(
                                                      context,
                                                      res.message,
                                                    );
                                                  }
                                                } catch (e) {
                                                  if (context.mounted) {
                                                    showError(context, e);
                                                  }
                                                } finally {
                                                  if (mounted) {
                                                    setState(
                                                      () => _busy = false,
                                                    );
                                                  }
                                                }
                                              },
                                        child: Text(t('测试', 'Test')),
                                      ),
                                      Switch(
                                        value: enabled,
                                        onChanged: _busy
                                            ? null
                                            : (v) async {
                                                setState(() => _busy = true);
                                                try {
                                                  await context
                                                      .read<AppState>()
                                                      .togglePushWebhook(id, v);
                                                  await _reload();
                                                } catch (e) {
                                                  if (context.mounted) {
                                                    showError(context, e);
                                                  }
                                                } finally {
                                                  if (mounted) {
                                                    setState(
                                                      () => _busy = false,
                                                    );
                                                  }
                                                }
                                              },
                                      ),
                                      IconButton(
                                        tooltip: t('删除通道', 'Delete channel'),
                                        onPressed: _busy
                                            ? null
                                            : () async {
                                                setState(() => _busy = true);
                                                try {
                                                  await context
                                                      .read<AppState>()
                                                      .deletePushWebhook(id);
                                                  await _reload();
                                                } catch (e) {
                                                  if (context.mounted) {
                                                    showError(context, e);
                                                  }
                                                } finally {
                                                  if (mounted) {
                                                    setState(
                                                      () => _busy = false,
                                                    );
                                                  }
                                                }
                                              },
                                        icon: const Icon(
                                          Icons.delete_outline,
                                          size: 18,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            }),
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
