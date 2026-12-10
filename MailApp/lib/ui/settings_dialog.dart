import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import 'account_dialog.dart';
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

  @override
  Widget build(BuildContext context) {
    final (:accounts, :serverUrl, :username) = context.select(
      (AppState state) => (
        accounts: state.accounts,
        serverUrl: state.serverUrl,
        username: state.username,
      ),
    );
    final state = context.read<AppState>();
    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(28),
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
                      border: Border.all(color: line),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: ListTile(
                      leading: const Icon(
                        Icons.alternate_email_rounded,
                        color: accent,
                      ),
                      title: Text(account.name),
                      subtitle: Text(
                        '${account.email}\n${account.identities.length} 个发信身份',
                      ),
                      isThreeLine: true,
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
              const SizedBox(height: 28),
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
              const SizedBox(height: 28),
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
