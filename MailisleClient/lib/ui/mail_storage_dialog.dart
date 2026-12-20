import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import 'theme.dart';

class MailStorageDialog extends StatefulWidget {
  const MailStorageDialog({super.key});
  @override
  State<MailStorageDialog> createState() => _MailStorageDialogState();
}

class _MailStorageDialogState extends State<MailStorageDialog> {
  final days = TextEditingController(), size = TextEditingController();
  late final AppState state;
  late final int version;
  Json? usage;
  bool busy = false;
  String feedback = '';
  String t(String zh, String en) => trCode(state.localeCode, zh, en);
  @override
  void initState() {
    super.initState();
    state = context.read<AppState>();
    version = state.sessionVersion;
    load(state.cacheUsage);
  }

  @override
  void dispose() {
    days.dispose();
    size.dispose();
    super.dispose();
  }

  Future<void> load(
    Future<Json> Function() request, {
    bool save = false,
    bool clear = false,
  }) async {
    if (busy || version != state.sessionVersion) return;
    setState(() {
      busy = true;
      feedback = '';
    });
    try {
      final data = await request();
      if (!mounted || version != state.sessionVersion) return;
      usage = data;
      if (!clear) {
        days.text = data['policy']['retentionDays'].toString();
        size.text = data['policy']['maxMiB'].toString();
      }
      if (save) feedback = t('设置已保存', 'Saved');
      if (clear) {
        feedback = t(
          '已清理 ${data['removed']} 封正文',
          'Cleared ${data['removed']} bodies',
        );
      }
    } catch (e) {
      feedback = e.toString();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> clear() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(t('清理服务器缓存？', 'Clear server cache?')),
        content: Text(
          t(
            '仅清理所有账户中可重新下载的收信正文。原邮箱、已发邮件和草稿不受影响。清理后需重新打开邮件才能搜索其正文。',
            'Clear downloadable incoming bodies across accounts. Original mail, sent mail and drafts stay intact. Reopen messages to search their bodies again.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(t('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(t('清理', 'Clear')),
          ),
        ],
      ),
    );
    if (ok == true && mounted) await load(state.clearServerBodies, clear: true);
  }

  void save() {
    final d = int.tryParse(days.text), m = int.tryParse(size.text);
    if (d == null || m == null || d < 0 || m < 0 || d > 3650 || m > 1048576) {
      setState(
        () => feedback = t(
          '请输入 0–3650 天和 0–1048576 MiB 的整数',
          'Enter whole numbers, 0–3650 days and 0–1048576 MiB',
        ),
      );
      return;
    }
    load(() => state.saveCachePolicy(d, m), save: true);
  }

  @override
  Widget build(BuildContext context) {
    final data = usage;
    String mib(num value) => (value / 1048576).toStringAsFixed(2);
    return AlertDialog(
      scrollable: true,
      title: Text(t('服务器缓存', 'Server cache')),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (busy) const LinearProgressIndicator(),
            if (data != null) ...[
              Text(
                t(
                  '全文索引 ${data['indexed']} / ${data['messages']} 封',
                  'Indexed ${data['indexed']} / ${data['messages']} messages',
                ),
              ),
              Text(
                t(
                  '正文 ${mib(data['bodyBytes'])} MiB，可清理 ${mib(data['reclaimableBytes'])} MiB',
                  'Bodies ${mib(data['bodyBytes'])} MiB, reclaimable ${mib(data['reclaimableBytes'])} MiB',
                ),
              ),
              const SizedBox(height: 16),
              Text(
                t(
                  '自动清理可重新下载的收信正文，按下载时间从旧到新。每项填 0 可关闭该限制。',
                  'Oldest downloadable incoming bodies are cleared first. Set either limit to 0 to disable it.',
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: days,
                enabled: !busy,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: t('保留天数', 'Retention days'),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: size,
                enabled: !busy,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(
                  labelText: t('可清理正文上限 (MiB)', 'Reclaimable body limit (MiB)'),
                ),
              ),
              TextButton(
                onPressed: busy || data['reclaimableBytes'] == 0 ? null : clear,
                child: Text(t('立即清理正文', 'Clear bodies now')),
              ),
            ],
            if (feedback.isNotEmpty) Text(feedback),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(t('关闭', 'Close')),
        ),
        TextButton(
          onPressed: busy ? null : () => load(state.cacheUsage),
          child: Text(t('刷新', 'Refresh')),
        ),
        FilledButton(
          onPressed: busy || data == null ? null : save,
          child: Text(t('保存', 'Save')),
        ),
      ],
    );
  }
}
