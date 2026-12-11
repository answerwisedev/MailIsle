import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import 'account_dialog.dart';
import 'productivity_dialog.dart';
import 'push_settings_dialog.dart';
import 'theme.dart';
import 'mail_check_dialog.dart';

Future<void> showSettings(BuildContext context) =>
    showDialog<void>(context: context, builder: (_) => const SettingsDialog());

class SettingsDialog extends StatefulWidget {
  const SettingsDialog({super.key});
  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog> {
  final _capabilitiesAbort = Completer<void>();
  late final Future<dynamic> _capabilities;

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

  Future<void> _remove(MailAccount account) async {
    final remove = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('移除邮箱连接？'),
        content: Text('从信屿移除 ${account.email} 的连接、列表缓存和关联草稿。原邮箱中的邮件不会删除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('移除'),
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

  Future<void> _showScheduledSends() async {
    final state = context.read<AppState>();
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
          title: const Text('定时发送队列'),
          content: SizedBox(
            width: 440,
            child: items.isEmpty
                ? const Text('暂无待发送的定时邮件。', style: TextStyle(color: muted))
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
                          item.subject.isEmpty ? '(无主题)' : item.subject,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          '收件人：${item.to.join(', ')}\n预定时间：$when · ${item.status}',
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
                                child: const Text('取消'),
                              )
                            : null,
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('关闭'),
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
    ) = context.select(
      (AppState state) => (
        accounts: state.accounts,
        serverUrl: state.serverUrl,
        username: state.username,
        themeMode: state.themeMode,
        localeCode: state.localeCode,
        homeMode: state.homeMode,
      ),
    );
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
                      '你的信屿',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                    tooltip: '关闭',
                  ),
                ],
              ),
              const SizedBox(height: 18),
              const Text(
                '已连接的邮箱',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 12),
              if (accounts.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 16),
                  child: Text('还没有连接邮箱。', style: TextStyle(color: muted)),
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
                            '${account.identities.length} 个发信身份',
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: 11,
                              color: mutedColor(context),
                            ),
                          ),
                        ],
                      ),
                      trailing: PopupMenuButton<String>(
                        tooltip: '管理邮箱',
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
                                showError(context, '收信与发信连接正常');
                              }
                            } catch (e) {
                              if (context.mounted) showError(context, e);
                            }
                          }
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: 'edit', child: Text('编辑连接与别名')),
                          PopupMenuItem(value: 'check', child: Text('检查连接')),
                          PopupMenuItem(
                            value: 'verify',
                            child: Text('验证真实收发（发给自己）'),
                          ),
                          PopupMenuItem(value: 'remove', child: Text('移除连接')),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              OutlinedButton.icon(
                onPressed: _connect,
                icon: const Icon(Icons.add),
                label: const Text('连接另一个邮箱'),
              ),
              const SizedBox(height: 24),
              const Text(
                '外观与语言',
                style: TextStyle(fontWeight: FontWeight.w700),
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
                    segments: const [
                      ButtonSegment(
                        value: ThemeMode.system,
                        label: Text('自动'),
                      ),
                      ButtonSegment(value: ThemeMode.light, label: Text('浅色')),
                      ButtonSegment(value: ThemeMode.dark, label: Text('深色')),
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
                    segments: const [
                      ButtonSegment(value: 'mail', label: Text('收件箱')),
                      ButtonSegment(value: 'chat', label: Text('旧对话')),
                    ],
                    selected: {homeMode},
                    onSelectionChanged: (values) =>
                        state.setHomeMode(values.first),
                  ),
                  OutlinedButton.icon(
                    onPressed: _showScheduledSends,
                    icon: const Icon(Icons.schedule_send_outlined, size: 17),
                    label: const Text('定时发送队列'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => showProductivityTools(context),
                    icon: const Icon(Icons.auto_awesome_outlined, size: 17),
                    label: const Text('标签 / 规则 / 模板'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => showPushSettings(context),
                    icon: const Icon(
                      Icons.notifications_active_outlined,
                      size: 17,
                    ),
                    label: const Text('后台推送与通知'),
                  ),
                ],
              ),
              const SizedBox(height: 24),
              const Divider(),
              const SizedBox(height: 24),
              const Text(
                '服务与接入',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 12),
              const Text(
                '邮箱连接保存在此服务中。其他设备登录同一账号后会自动同步，草稿也会跨设备同步。',
                style: TextStyle(fontSize: 12, color: muted),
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
                      const Text(
                        '支持现有邮箱和自建邮箱。使用其他设备时，登录相同的服务和账号即可。',
                        style: TextStyle(fontSize: 13),
                      ),
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          const Chip(
                            label: Text(
                              'IMAP / SMTP 已支持',
                              style: TextStyle(fontSize: 11),
                            ),
                          ),
                          Chip(
                            label: Text(
                              data['jmap'] == true ? 'JMAP 已启用' : 'JMAP 尚未启用',
                              style: const TextStyle(fontSize: 11),
                            ),
                          ),
                          Chip(
                            label: Text(
                              data['interactiveOAuth'] == true
                                  ? 'OAuth 登录已启用'
                                  : 'OAuth 应用尚未配置',
                              style: const TextStyle(fontSize: 11),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      const Text(
                        '邮箱主机需要加入后端允许列表。信屿后端负责应用接入，邮箱托管服务负责实际收投邮件。',
                        style: TextStyle(fontSize: 12, color: muted),
                      ),
                    ],
                  );
                },
              ),
              const SizedBox(height: 24),
              const Divider(),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '登录账户：$username',
                      style: const TextStyle(color: muted),
                    ),
                  ),
                  TextButton(
                    onPressed: () async {
                      Navigator.pop(context);
                      await state.logout();
                    },
                    child: const Text('退出登录'),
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
