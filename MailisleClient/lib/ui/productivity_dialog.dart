import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../models.dart';
import 'theme.dart';

Future<void> showProductivityTools(BuildContext context) => showDialog<void>(
  context: context,
  builder: (_) => const ProductivityDialog(),
);

class ProductivityDialog extends StatefulWidget {
  const ProductivityDialog({super.key});
  @override
  State<ProductivityDialog> createState() => _ProductivityDialogState();
}

class _ProductivityDialogState extends State<ProductivityDialog> {
  static const _presetColors = [
    '#145a46',
    '#2563eb',
    '#d97706',
    '#dc2626',
    '#7c3aed',
    '#0891b2',
    '#db2777',
    '#4b5563',
  ];

  int _tab = 0; // 0=Labels, 1=Rules, 2=Templates
  bool _busy = false;

  // Label form
  final _labelName = TextEditingController();
  String _labelColor = '#145a46';

  // Rule form
  final _ruleName = TextEditingController();
  final _ruleFrom = TextEditingController();
  final _ruleSubject = TextEditingController();
  final _ruleBody = TextEditingController();
  final _moveFolder = TextEditingController();
  bool _hasAttachment = false;
  bool _alsoRead = false;
  bool _alsoLabel = false;
  String _ruleAction = 'ADD_LABEL';
  String _ruleActionValue = '';

  // Template form
  final _tplName = TextEditingController();
  final _tplSubject = TextEditingController();
  final _tplBody = TextEditingController();

  @override
  void initState() {
    super.initState();
    final state = context.read<AppState>();
    unawaited(state.loadLabels().catchError((_) {}));
    unawaited(state.loadRules().catchError((_) {}));
    unawaited(state.loadTemplates().catchError((_) {}));
  }

  @override
  void dispose() {
    _labelName.dispose();
    _ruleName.dispose();
    _ruleFrom.dispose();
    _ruleSubject.dispose();
    _ruleBody.dispose();
    _moveFolder.dispose();
    _tplName.dispose();
    _tplSubject.dispose();
    _tplBody.dispose();
    super.dispose();
  }

  Future<void> _addLabel() async {
    final name = _labelName.text.trim();
    if (name.isEmpty || _busy) return;
    setState(() => _busy = true);
    try {
      await context.read<AppState>().createLabel(name, _labelColor);
      _labelName.clear();
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _addRule() async {
    final name = _ruleName.text.trim();
    if (name.isEmpty || _busy) return;
    if (_ruleFrom.text.trim().isEmpty &&
        _ruleSubject.text.trim().isEmpty &&
        !_hasAttachment &&
        _ruleBody.text.trim().isEmpty) {
      showError(
        context,
        trLocale('请至少填写一个匹配条件', 'Enter at least one match condition'),
      );
      return;
    }
    setState(() => _busy = true);
    try {
      final state = context.read<AppState>();
      final label = state.labels.any((l) => l.id == _ruleActionValue)
          ? _ruleActionValue
          : state.labels.firstOrNull?.id;
      if (_ruleAction == 'MOVE' && _moveFolder.text.trim().isEmpty) {
        showError(context, trLocale('请输入目标文件夹', 'Enter a target folder'));
        return;
      }
      if ((_ruleAction == 'ADD_LABEL' || _alsoLabel) && label == null) {
        showError(context, trLocale('请先创建标签', 'Create a label first'));
        return;
      }
      await state.createRule({
        'name': name,
        'enabled': true,
        if (_ruleFrom.text.trim().isNotEmpty)
          'matchFrom': _ruleFrom.text.trim(),
        if (_ruleSubject.text.trim().isNotEmpty)
          'matchSubject': _ruleSubject.text.trim(),
        if (_ruleBody.text.trim().isNotEmpty)
          'matchBody': _ruleBody.text.trim(),
        'matchHasAttachment': _hasAttachment,
        if (_ruleAction == 'ADD_LABEL' || _alsoLabel) 'actionLabelId': label,
        if (_ruleAction == 'MOVE') 'actionMoveFolder': _moveFolder.text.trim(),
        if (_ruleAction == 'MARK_READ' || _alsoRead) 'actionMarkRead': true,
        if (_ruleAction == 'ARCHIVE') 'actionArchive': true,
        if (_ruleAction == 'TRASH') 'actionTrash': true,
        if (_ruleAction == 'SPAM') 'actionSpam': true,
      });
      _ruleName.clear();
      _ruleFrom.clear();
      _ruleSubject.clear();
      _ruleBody.clear();
      _hasAttachment = false;
      _alsoRead = false;
      _alsoLabel = false;
      _moveFolder.clear();
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _runRules() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final res = await context.read<AppState>().runRulesNow();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              trLocale(
                '规则执行完成：检查 ${res.evaluated} 封，命中 ${res.matched} 封，执行 ${res.applied} 条规则${res.errors.isEmpty ? '' : '\n${res.errors.first}'}',
                'Rules finished: checked ${res.evaluated}, matched ${res.matched}, applied ${res.applied}${res.errors.isEmpty ? '' : '\n${res.errors.first}'}',
              ),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _addTemplate() async {
    final name = _tplName.text.trim();
    final body = _tplBody.text.trim();
    if (name.isEmpty || body.isEmpty || _busy) return;
    setState(() => _busy = true);
    try {
      await context.read<AppState>().createTemplate(
        name: name,
        subject: _tplSubject.text.trim(),
        bodyText: body,
      );
      _tplName.clear();
      _tplSubject.clear();
      _tplBody.clear();
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final view = context.select(
      (AppState s) => (
        labels: s.labels,
        rules: s.rules,
        templates: s.templates,
        locale: s.localeCode,
      ),
    );
    final state = context.read<AppState>();
    final compact = MediaQuery.sizeOf(context).width < 600;
    return Dialog(
      insetPadding: compact
          ? const EdgeInsets.symmetric(horizontal: 12, vertical: 20)
          : const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680, maxHeight: 680),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 20, 14, 12),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      trCode(view.locale, '效率工具', 'Productivity Tools'),
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                    tooltip: trCode(view.locale, '关闭', 'Close'),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: SegmentedButton<int>(
                segments: [
                  ButtonSegment(
                    value: 0,
                    label: Text(
                      '${trCode(view.locale, '标签', 'Labels')} (${view.labels.length})',
                    ),
                  ),
                  ButtonSegment(
                    value: 1,
                    label: Text(
                      '${trCode(view.locale, '规则', 'Rules')} (${view.rules.length})',
                    ),
                  ),
                  ButtonSegment(
                    value: 2,
                    label: Text(
                      '${trCode(view.locale, '模板', 'Templates')} (${view.templates.length})',
                    ),
                  ),
                ],
                selected: {_tab},
                onSelectionChanged: (v) => setState(() => _tab = v.first),
              ),
            ),
            const SizedBox(height: 12),
            const Divider(),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: switch (_tab) {
                  0 => _buildLabels(context, state, view.labels, view.locale),
                  1 => _buildRules(
                    context,
                    state,
                    view.rules,
                    view.labels,
                    view.locale,
                  ),
                  _ => _buildTemplates(
                    context,
                    state,
                    view.templates,
                    view.locale,
                  ),
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLabels(
    BuildContext context,
    AppState state,
    List<MailLabelView> labels,
    String locale,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        children: [
          Expanded(
            child: TextField(
              controller: _labelName,
              decoration: InputDecoration(
                hintText: trCode(locale, '新建跨邮箱标签名称', 'New label name'),
                isDense: true,
              ),
            ),
          ),
          const SizedBox(width: 10),
          FilledButton(
            onPressed: _busy ? null : _addLabel,
            child: Text(trCode(locale, '添加', 'Add')),
          ),
        ],
      ),
      const SizedBox(height: 12),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final hex in _presetColors)
            GestureDetector(
              onTap: () => setState(() => _labelColor = hex),
              child: Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  color: parseHexColor(hex),
                  shape: BoxShape.circle,
                  border: _labelColor == hex
                      ? Border.all(
                          color: Theme.of(context).colorScheme.onSurface,
                          width: 2.5,
                        )
                      : null,
                ),
              ),
            ),
        ],
      ),
      const SizedBox(height: 18),
      if (labels.isEmpty)
        Text(
          trCode(locale, '暂无自定义标签。', 'No custom labels yet.'),
          style: const TextStyle(color: muted),
        )
      else
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final label in labels)
              Chip(
                avatar: CircleAvatar(
                  radius: 6,
                  backgroundColor: parseHexColor(label.color),
                ),
                label: Text(label.name),
                onDeleted: () async {
                  try {
                    await state.deleteLabel(label.id);
                  } catch (e) {
                    if (context.mounted) showError(context, e);
                  }
                },
              ),
          ],
        ),
    ],
  );

  Widget _buildRules(
    BuildContext context,
    AppState state,
    List<MailRuleView> rules,
    List<MailLabelView> labels,
    String locale,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        trCode(
          locale,
          '新来信在通知前自动处理。正文条件会下载邮件。手动执行检查最近 200 封收件箱邮件。',
          'New mail is filtered before alerts. Body filters download content. Manual runs check the latest 200 inbox messages.',
        ),
      ),
      CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        value: _hasAttachment,
        title: Text(trCode(locale, '含附件', 'Has attachments')),
        onChanged: (v) => setState(() => _hasAttachment = v == true),
      ),
      TextField(
        controller: _ruleName,
        decoration: InputDecoration(
          hintText: trCode(locale, '规则名称（如：账单归类）', 'Rule name'),
          isDense: true,
        ),
      ),
      const SizedBox(height: 10),
      Row(
        children: [
          Expanded(
            child: TextField(
              controller: _ruleFrom,
              decoration: InputDecoration(
                hintText: trCode(locale, '发件人包含', 'From contains'),
                isDense: true,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              controller: _ruleSubject,
              decoration: InputDecoration(
                hintText: trCode(locale, '主题包含', 'Subject contains'),
                isDense: true,
              ),
            ),
          ),
        ],
      ),
      const SizedBox(height: 10),
      TextField(
        controller: _ruleBody,
        decoration: InputDecoration(
          hintText: trCode(locale, '正文包含（可选）', 'Body contains (optional)'),
          isDense: true,
        ),
      ),
      const SizedBox(height: 10),
      Wrap(
        spacing: 10,
        runSpacing: 10,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          DropdownButton<String>(
            value: _ruleAction,
            items: [
              DropdownMenuItem(
                value: 'ADD_LABEL',
                child: Text(trCode(locale, '自动打标签', 'Apply label')),
              ),
              DropdownMenuItem(
                value: 'MARK_READ',
                child: Text(trCode(locale, '自动标为已读', 'Mark read')),
              ),
              DropdownMenuItem(
                value: 'ARCHIVE',
                child: Text(trCode(locale, '自动归档', 'Archive')),
              ),
              DropdownMenuItem(
                value: 'MOVE',
                child: Text(trCode(locale, '移动到文件夹', 'Move to folder')),
              ),
              DropdownMenuItem(
                value: 'SPAM',
                child: Text(trCode(locale, '标记垃圾邮件', 'Mark spam')),
              ),
              DropdownMenuItem(
                value: 'TRASH',
                child: Text(trCode(locale, '移入垃圾箱', 'Trash')),
              ),
            ],
            onChanged: (v) {
              if (v == null) return;
              setState(() {
                _ruleAction = v;
                if (v == 'ADD_LABEL' &&
                    labels.isNotEmpty &&
                    _ruleActionValue.isEmpty) {
                  _ruleActionValue = labels.first.id;
                }
              });
            },
          ),
          if (_ruleAction == 'MOVE')
            SizedBox(
              width: 200,
              child: TextField(
                controller: _moveFolder,
                decoration: InputDecoration(
                  hintText: trCode(locale, '目标文件夹路径', 'Folder path'),
                ),
              ),
            ),
          if (_ruleAction != 'MARK_READ')
            FilterChip(
              label: Text(trCode(locale, '同时标为已读', 'Also mark read')),
              selected: _alsoRead,
              onSelected: (v) => setState(() => _alsoRead = v),
            ),
          if (_ruleAction != 'ADD_LABEL' && labels.isNotEmpty)
            FilterChip(
              label: Text(trCode(locale, '同时打标签', 'Also label')),
              selected: _alsoLabel,
              onSelected: (v) => setState(() => _alsoLabel = v),
            ),
          if ((_ruleAction == 'ADD_LABEL' || _alsoLabel) && labels.isNotEmpty)
            DropdownButton<String>(
              value: labels.any((l) => l.id == _ruleActionValue)
                  ? _ruleActionValue
                  : labels.first.id,
              items: [
                for (final l in labels)
                  DropdownMenuItem(value: l.id, child: Text(l.name)),
              ],
              onChanged: (v) => setState(() => _ruleActionValue = v ?? ''),
            ),
          FilledButton(
            onPressed: _busy ? null : _addRule,
            child: Text(trCode(locale, '保存规则', 'Save Rule')),
          ),
          OutlinedButton.icon(
            onPressed: _busy || rules.isEmpty ? null : _runRules,
            icon: const Icon(Icons.play_arrow_outlined, size: 18),
            label: Text(trCode(locale, '立即运行', 'Run Now')),
          ),
        ],
      ),
      const SizedBox(height: 18),
      if (rules.isEmpty)
        Text(
          trCode(locale, '暂无自动化规则。', 'No automation rules yet.'),
          style: const TextStyle(color: muted),
        )
      else
        for (final rule in rules)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(rule.name),
            subtitle: Text(
              '${[if (rule.options['matchHasAttachment'] == true) trCode(locale, '含附件', 'Attachments'), if (rule.matchFrom?.isNotEmpty == true) 'From:${rule.matchFrom}', if (rule.matchSubject?.isNotEmpty == true) 'Subject:${rule.matchSubject}', if (rule.matchBody?.isNotEmpty == true) 'Body:${rule.matchBody}'].join(' · ')} → ${rule.actionType}',
              style: const TextStyle(fontSize: 12, color: muted),
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Switch(
                  value: rule.enabled,
                  onChanged: (_) =>
                      state.toggleRule(rule).catchError((Object e) {
                        if (context.mounted) showError(context, e);
                        return rule;
                      }),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, size: 19),
                  onPressed: () =>
                      state.deleteRule(rule.id).catchError((Object e) {
                        if (context.mounted) showError(context, e);
                      }),
                ),
              ],
            ),
          ),
    ],
  );

  Widget _buildTemplates(
    BuildContext context,
    AppState state,
    List<MailTemplateView> templates,
    String locale,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      TextField(
        controller: _tplName,
        decoration: InputDecoration(
          hintText: trCode(locale, '模板名称（如：面试邀约）', 'Template name'),
          isDense: true,
        ),
      ),
      const SizedBox(height: 10),
      TextField(
        controller: _tplSubject,
        decoration: InputDecoration(
          hintText: trCode(locale, '默认主题（可选）', 'Default subject (optional)'),
          isDense: true,
        ),
      ),
      const SizedBox(height: 10),
      TextField(
        controller: _tplBody,
        minLines: 3,
        maxLines: 6,
        decoration: InputDecoration(
          hintText: trCode(locale, '模板正文内容…', 'Template body…'),
        ),
      ),
      const SizedBox(height: 10),
      FilledButton(
        onPressed: _busy ? null : _addTemplate,
        child: Text(trCode(locale, '保存模板', 'Save Template')),
      ),
      const SizedBox(height: 18),
      if (templates.isEmpty)
        Text(
          trCode(locale, '暂无常用回复模板。', 'No reply templates yet.'),
          style: const TextStyle(color: muted),
        )
      else
        for (final tpl in templates)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(tpl.name),
            subtitle: Text(
              '${tpl.subject.isEmpty ? '' : '${tpl.subject} · '}${tpl.bodyText}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, color: muted),
            ),
            trailing: IconButton(
              icon: const Icon(Icons.delete_outline, size: 19),
              onPressed: () =>
                  state.deleteTemplate(tpl.id).catchError((Object e) {
                    if (context.mounted) showError(context, e);
                  }),
            ),
          ),
    ],
  );
}
