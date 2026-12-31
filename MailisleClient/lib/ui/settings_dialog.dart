import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../models.dart';
import '../platform/desktop_update_checker.dart';
import 'account_dialog.dart';
import 'account_security_dialog.dart';
import 'mail_check_dialog.dart';
import 'mail_storage_dialog.dart';
import 'mcp_tokens_dialog.dart';
import 'productivity_dialog.dart';
import 'push_settings_dialog.dart';
import 'theme.dart';

Future<void> showSettings(BuildContext context) =>
    showDialog<void>(context: context, builder: (_) => const SettingsDialog());

class SettingsDialog extends StatefulWidget {
  const SettingsDialog({super.key});
  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

const _currentAppVersion = DesktopUpdateChecker.currentAppVersion;

class _SettingsDialogState extends State<SettingsDialog> {
  final _capabilitiesAbort = Completer<void>();
  late final Future<dynamic> _capabilities;
  bool _checkingUpdate = false;
  String? _updateStatus;
  String? _updateDownloadUrl;

  bool get _isDesktop => DesktopUpdateChecker.supported;

  Future<void> _checkForUpdates() async {
    if (_checkingUpdate) return;
    final lc = context.read<AppState>().localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    setState(() {
      _checkingUpdate = true;
      _updateStatus = null;
      _updateDownloadUrl = null;
    });
    try {
      final latest = await DesktopUpdateChecker.fetchLatestRelease();
      if (!mounted) return;
      if (latest == null) {
        setState(
          () => _updateStatus = t(
            '暂时无法连接更新服务器，请稍后重试',
            'Unable to reach update server, please try again later',
          ),
        );
        return;
      }
      if (DesktopUpdateChecker.isNewerVersion(
        latest.version,
        _currentAppVersion,
      )) {
        setState(() {
          _updateStatus = t(
            '发现新版本 ${latest.version}（当前 v$_currentAppVersion）',
            'New version ${latest.version} available (current v$_currentAppVersion)',
          );
          _updateDownloadUrl = latest.downloadUrl;
        });
      } else {
        setState(
          () => _updateStatus = t(
            '当前已是最新版本（v$_currentAppVersion）',
            'Up to date (v$_currentAppVersion)',
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  @override
  void initState() {
    super.initState();
    _capabilities = context.read<AppState>().api.request(
      'GET',
      '/system/capabilities',
      abortTrigger: _capabilitiesAbort.future,
    )..ignore();
  }

  @override
  void dispose() {
    _capabilitiesAbort.complete();
    super.dispose();
  }

  Future<void> _connect({MailAccount? account}) =>
      showAccountDialog(context, account: account);

  Future<void> _openUrl(String url) async {
    await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  }

  Future<void> _remove(MailAccount account) async {
    final lc = context.read<AppState>().localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    final remove = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(t('移除邮箱连接？', 'Remove mailbox connection?')),
        content: Text(
          t(
            '从信屿移除 ${account.email} 的连接、列表缓存和关联草稿。原邮箱中的邮件不会删除。',
            'Remove ${account.email}, its cached messages, and synced drafts from MailIsle. Messages on your email provider will not be deleted.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(t('取消', 'Cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(t('移除', 'Remove')),
          ),
        ],
      ),
    );
    if (remove != true || !mounted) return;
    try {
      await context.read<AppState>().removeAccount(account.id);
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  Future<void> _deleteOwnerAccount() async {
    final deleted = await showAccountSecurity(context, deleting: true);
    if (deleted && mounted) Navigator.pop(context);
  }

  Future<void> _showScheduledSends() async {
    final state = context.read<AppState>();
    final lc = state.localeCode;
    String t(String zh, String en) => trCode(lc, zh, en);
    List<ScheduledSendView> items;
    try {
      items = await state.listScheduledSends();
    } catch (e) {
      if (mounted) showError(context, e);
      return;
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setLocalState) => AlertDialog(
          title: Text(t('定时发送队列', 'Scheduled Sends')),
          content: SizedBox(
            width: 440,
            child: items.isEmpty
                ? Text(
                    t('暂无待发送的定时邮件。', 'No scheduled messages.'),
                    style: const TextStyle(color: muted),
                  )
                : ListView.separated(
                    shrinkWrap: true,
                    itemCount: items.length,
                    separatorBuilder: (_, _) => const Divider(),
                    itemBuilder: (_, index) {
                      final item = items[index];
                      final when = DateTime.fromMillisecondsSinceEpoch(
                        item.sendAt,
                      ).toLocal().toString().substring(0, 16);
                      return ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          item.subject.isEmpty
                              ? t('(无主题)', '(No subject)')
                              : item.subject,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          t(
                            '收件人：${item.to.join(', ')}\n预定时间：$when · ${item.status}',
                            'To: ${item.to.join(', ')}\nScheduled: $when · ${item.status}',
                          ),
                          style: const TextStyle(fontSize: 12),
                        ),
                        trailing: item.status == 'SCHEDULED'
                            ? TextButton(
                                onPressed: () async {
                                  try {
                                    await state.cancelScheduledSend(item.id);
                                    setLocalState(
                                      () => items = items
                                          .where((s) => s.id != item.id)
                                          .toList(),
                                    );
                                  } catch (e) {
                                    if (dialogContext.mounted) {
                                      showError(dialogContext, e);
                                    }
                                  }
                                },
                                child: Text(t('取消', 'Cancel')),
                              )
                            : null,
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(t('关闭', 'Close')),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final (
      :accounts,
      :serverUrl,
      :username,
      :themeMode,
      :localeCode,
      :homeMode,
      :singleKeyShortcuts,
    ) = context.select(
      (AppState state) => (
        accounts: state.accounts,
        serverUrl: state.serverUrl,
        username: state.username,
        themeMode: state.themeMode,
        localeCode: state.localeCode,
        homeMode: state.homeMode,
        singleKeyShortcuts: state.singleKeyShortcuts,
      ),
    );
    String t(String zh, String en) => trCode(localeCode, zh, en);
    final state = context.read<AppState>();
    final compact = MediaQuery.sizeOf(context).width < 600;
    return Dialog(
      insetPadding: compact
          ? const EdgeInsets.symmetric(horizontal: 12, vertical: 20)
          : const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680),
        child: SingleChildScrollView(
          padding: EdgeInsets.all(compact ? 18 : 28),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      t('你的信屿', 'Settings'),
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                    tooltip: t('关闭', 'Close'),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              Text(
                t('已连接的邮箱', 'Connected Mailboxes'),
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 12),
              if (accounts.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Text(
                    t('还没有连接邮箱。', 'No mailboxes connected yet.'),
                    style: const TextStyle(color: muted),
                  ),
                ),
              ...accounts.map(
                (account) => Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Container(
                    decoration: BoxDecoration(
                      border: Border.all(color: borderLine(context)),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: ListTile(
                      contentPadding: EdgeInsets.only(
                        left: compact ? 12 : 16,
                        right: compact ? 4 : 12,
                      ),
                      leading: Icon(
                        Icons.alternate_email_rounded,
                        color: accentColor(context),
                        size: compact ? 20 : 24,
                      ),
                      title: Text(
                        account.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            account.email,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: mutedColor(context),
                            ),
                          ),
                          Text(
                            t(
                              '${account.identities.length} 个发信身份',
                              '${account.identities.length} sender identity(ies)',
                            ),
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: 11,
                              color: mutedColor(context),
                            ),
                          ),
                        ],
                      ),
                      trailing: PopupMenuButton<String>(
                        tooltip: t('管理邮箱', 'Manage mailbox'),
                        onSelected: (value) async {
                          if (value == 'edit') {
                            await _connect(account: account);
                          } else if (value == 'remove') {
                            await _remove(account);
                          } else if (value == 'verify') {
                            await showMailCheck(context, account);
                          } else {
                            try {
                              await state.api.request(
                                'POST',
                                '/accounts/${account.id}/check',
                              );
                              if (context.mounted) {
                                showError(
                                  context,
                                  t(
                                    '收信与发信连接正常',
                                    'Incoming & outgoing connection OK',
                                  ),
                                );
                              }
                            } catch (e) {
                              if (context.mounted) showError(context, e);
                            }
                          }
                        },
                        itemBuilder: (_) => [
                          PopupMenuItem(
                            value: 'edit',
                            child: Text(t('编辑连接与别名', 'Edit connection & aliases')),
                          ),
                          PopupMenuItem(
                            value: 'check',
                            child: Text(t('检查连接', 'Test connection')),
                          ),
                          PopupMenuItem(
                            value: 'verify',
                            child: Text(
                              t('验证真实收发（发给自己）', 'Verify send & receive (self-test)'),
                            ),
                          ),
                          PopupMenuItem(
                            value: 'remove',
                            child: Text(t('移除连接', 'Remove mailbox')),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              OutlinedButton.icon(
                onPressed: _connect,
                icon: const Icon(Icons.add),
                label: Text(t('连接另一个邮箱', 'Add Mailbox')),
              ),
              const SizedBox(height: 24),
              Text(
                t('外观与语言', 'Appearance & Language'),
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SegmentedButton<ThemeMode>(
                    style: SegmentedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    segments: [
                      ButtonSegment(
                        value: ThemeMode.system,
                        label: Text(t('自动', 'Auto')),
                      ),
                      ButtonSegment(
                        value: ThemeMode.light,
                        label: Text(t('浅色', 'Light')),
                      ),
                      ButtonSegment(
                        value: ThemeMode.dark,
                        label: Text(t('深色', 'Dark')),
                      ),
                    ],
                    selected: {themeMode},
                    onSelectionChanged: (values) =>
                        state.setThemeMode(values.first),
                  ),
                  SegmentedButton<String>(
                    style: SegmentedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    segments: const [
                      ButtonSegment(value: 'zh', label: Text('中文')),
                      ButtonSegment(value: 'en', label: Text('EN')),
                    ],
                    selected: {localeCode},
                    onSelectionChanged: (values) =>
                        state.setLocaleCode(values.first),
                  ),
                  SegmentedButton<String>(
                    style: SegmentedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    segments: [
                      ButtonSegment(
                        value: 'mail',
                        label: Text(t('收件箱', 'Inbox')),
                      ),
                      ButtonSegment(
                        value: 'chat',
                        label: Text(t('旧对话', 'Chat')),
                      ),
                    ],
                    selected: {homeMode},
                    onSelectionChanged: (values) =>
                        state.setHomeMode(values.first),
                  ),
                  OutlinedButton.icon(
                    onPressed: _showScheduledSends,
                    icon: const Icon(Icons.schedule_send_outlined, size: 17),
                    label: Text(t('定时发送队列', 'Scheduled Sends')),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => showProductivityTools(context),
                    icon: const Icon(Icons.auto_awesome_outlined, size: 17),
                    label: Text(
                      t('标签 / 规则 / 模板', 'Labels / Rules / Templates'),
                    ),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (_) => const MailStorageDialog(),
                    ),
                    icon: const Icon(Icons.storage_outlined, size: 17),
                    label: Text(t('服务器缓存', 'Server cache')),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => showPushSettings(context),
                    icon: const Icon(
                      Icons.notifications_active_outlined,
                      size: 17,
                    ),
                    label: Text(t('后台推送与通知', 'Push & Notifications')),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Material(
                color: Colors.transparent,
                shape: RoundedRectangleBorder(
                  side: BorderSide(color: borderLine(context)),
                  borderRadius: BorderRadius.circular(14),
                ),
                clipBehavior: Clip.antiAlias,
                child: SwitchListTile(
                  dense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 2,
                  ),
                  title: Text(
                    t(
                      '单键快捷键（C / R / E / J / K 等）',
                      'Single-key shortcuts (C / R / E / J / K)',
                    ),
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  subtitle: Text(
                    t(
                      '默认关闭以避免与划词取词工具或输入法冲突；Ctrl/⌘ 组合键、方向键和 Delete 始终可用。',
                      'Off by default to avoid conflicts with text-capture tools or IMEs; Ctrl/⌘, arrow keys, and Delete always work.',
                    ),
                    style: TextStyle(
                      fontSize: 12,
                      color: mutedColor(context),
                    ),
                  ),
                  value: singleKeyShortcuts,
                  onChanged: (value) =>
                      unawaited(state.setSingleKeyShortcuts(value)),
                ),
              ),
              const SizedBox(height: 24),
              const Divider(),
              const SizedBox(height: 24),
              Text(
                t('服务与接入', 'Server & Protocols'),
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 12),
              Text(
                t(
                  '邮箱连接保存在此服务中。其他设备登录同一账号后会自动同步，草稿也会跨设备同步。',
                  'Connected mailboxes and drafts sync across all devices signed in to this server.',
                ),
                style: const TextStyle(fontSize: 12, color: muted),
              ),
              const SizedBox(height: 12),
              SelectableText(
                serverUrl,
                style: const TextStyle(color: muted, fontSize: 13),
              ),
              const SizedBox(height: 12),
              FutureBuilder<dynamic>(
                future: _capabilities,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return Text(
                      snapshot.error.toString(),
                      style: const TextStyle(color: muted),
                    );
                  }
                  if (!snapshot.hasData) return const LinearProgressIndicator();
                  final data = snapshot.data as Json;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t(
                          '支持现有邮箱和自建邮箱。使用其他设备时，登录相同的服务和账号即可。',
                          'Supports existing email providers and self-hosted IMAP/SMTP/JMAP servers.',
                        ),
                        style: const TextStyle(fontSize: 13),
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          Chip(
                            label: Text(
                              t('IMAP / SMTP 已支持', 'IMAP / SMTP Ready'),
                              style: const TextStyle(fontSize: 11),
                            ),
                          ),
                          Chip(
                            label: Text(
                              data['jmap'] == true
                                  ? t('JMAP 已启用', 'JMAP Enabled')
                                  : t('JMAP 尚未启用', 'JMAP Disabled'),
                              style: const TextStyle(fontSize: 11),
                            ),
                          ),
                          Chip(
                            label: Text(
                              data['interactiveOAuth'] == true
                                  ? t('OAuth 登录已启用', 'OAuth Enabled')
                                  : t('OAuth 应用尚未配置', 'OAuth Not Configured'),
                              style: const TextStyle(fontSize: 11),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Text(
                        t(
                          '邮箱主机需要加入后端允许列表。信屿后端负责应用接入，邮箱托管服务负责实际收投邮件。',
                          'MailIsle acts as an authenticated sync gateway; your email provider handles mailbox hosting.',
                        ),
                        style: const TextStyle(fontSize: 12, color: muted),
                      ),
                    ],
                  );
                },
              ),
              const SizedBox(height: 18),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  TextButton(
                    onPressed: () => _openUrl(
                      'mailto:support@mailisle.com?subject=MailIsle%20Feedback%20(v$_currentAppVersion)',
                    ),
                    child: Text(t('发送反馈', 'Send Feedback')),
                  ),
                  TextButton(
                    onPressed: () => _openUrl(
                      'https://github.com/answerwisedev/MailIsle/issues/new',
                    ),
                    child: const Text('GitHub Issues'),
                  ),
                  TextButton(
                    onPressed: () => _openUrl('https://mailisle.com/support'),
                    child: Text(t('技术支持', 'Support')),
                  ),
                  TextButton(
                    onPressed: () => _openUrl('https://mailisle.com/privacy'),
                    child: Text(t('隐私政策', 'Privacy Policy')),
                  ),
                  TextButton(
                    onPressed: () => _openUrl('https://mailisle.com/terms'),
                    child: Text(t('服务条款', 'Terms of Service')),
                  ),
                  if (_isDesktop)
                    TextButton(
                      onPressed: _checkingUpdate ? null : _checkForUpdates,
                      child: Text(
                        _checkingUpdate
                            ? t('检查更新中…', 'Checking…')
                            : t('检查更新', 'Check for Updates'),
                      ),
                    ),
                ],
              ),
              if (_updateStatus != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Wrap(
                    spacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        _updateStatus!,
                        style: const TextStyle(fontSize: 12, color: muted),
                      ),
                      if (_updateDownloadUrl != null)
                        TextButton(
                          onPressed: () => _openUrl(_updateDownloadUrl!),
                          child: Text(t('前往下载', 'Download')),
                        ),
                    ],
                  ),
                ),
              const SizedBox(height: 12),
              const Divider(),
              const SizedBox(height: 16),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 8,
                children: [
                  Text(
                    t('登录账户：$username', 'Signed in as $username'),
                    style: const TextStyle(color: muted),
                  ),
                  Wrap(
                    spacing: 4,
                    children: [
                      TextButton(
                        onPressed: () => showMcpTokensDialog(context),
                        child: Text(t('AI / MCP 接入', 'AI / MCP Access')),
                      ),
                      TextButton(
                        onPressed: () => showAccountSecurity(context),
                        child: Text(t('账户安全', 'Account Security')),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(
                          foregroundColor: const Color(0xFFB33A2B),
                        ),
                        onPressed: _deleteOwnerAccount,
                        child: Text(t('注销账户', 'Delete Account')),
                      ),
                      TextButton(
                        onPressed: () async {
                          Navigator.pop(context);
                          await state.logout();
                        },
                        child: Text(t('退出登录', 'Sign Out')),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
