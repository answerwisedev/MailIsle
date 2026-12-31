import 'package:flutter/material.dart';

import 'theme.dart';

/// Returns true when the active focus is inside a text input field so single-key
/// navigation/triage shortcuts never interfere with typing.
bool isTextInputFocused() {
  final ctx = FocusManager.instance.primaryFocus?.context;
  if (ctx == null) return false;
  if (ctx.widget is EditableText) return true;
  return ctx.findAncestorWidgetOfExactType<EditableText>() != null;
}

/// Draggable vertical split divider with resize cursor, hover accent, and
/// double-tap to restore default width.
class SplitPaneHandle extends StatefulWidget {
  const SplitPaneHandle({
    super.key,
    required this.onDelta,
    this.onDragEnd,
    this.onReset,
    this.tooltip,
  });

  final ValueChanged<double> onDelta;
  final VoidCallback? onDragEnd;
  final VoidCallback? onReset;
  final String? tooltip;

  @override
  State<SplitPaneHandle> createState() => _SplitPaneHandleState();
}

class _SplitPaneHandleState extends State<SplitPaneHandle> {
  bool _hovered = false;
  bool _dragging = false;

  @override
  Widget build(BuildContext context) {
    final active = _hovered || _dragging;
    final lineColor = active
        ? accentColor(context).withValues(alpha: _dragging ? 0.85 : 0.45)
        : borderLine(context);
    final handle = MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragStart: (_) => setState(() => _dragging = true),
        onHorizontalDragUpdate: (details) => widget.onDelta(details.delta.dx),
        onHorizontalDragEnd: (_) {
          setState(() => _dragging = false);
          widget.onDragEnd?.call();
        },
        onHorizontalDragCancel: () {
          setState(() => _dragging = false);
          widget.onDragEnd?.call();
        },
        onDoubleTap: widget.onReset,
        child: SizedBox(
          width: 7,
          child: Center(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              width: active ? 2.5 : 1,
              color: lineColor,
            ),
          ),
        ),
      ),
    );
    final tip = widget.tooltip;
    return tip == null ? handle : Tooltip(message: tip, child: handle);
  }
}

/// Returns true when [character] represents a control character (such as
/// `\x03` produced by Windows synthetic `Ctrl+C`) or non-ASCII IME text that
/// must never fire a bare ASCII single-key shortcut.
bool isDisallowedSingleKeyCharacter(String? character) {
  if (character == null || character.isEmpty) return false;
  return character.codeUnits.any((c) => c < 0x20 || c >= 0x7f);
}

/// Keyboard shortcuts cheat sheet modal (triggered via `?` or Cmd/Ctrl+/).
Future<void> showKeyboardShortcutsDialog(
  BuildContext context, {
  required String localeCode,
  bool? singleKeyEnabled,
  ValueChanged<bool>? onToggleSingleKey,
}) {
  String t(String zh, String en) => trCode(localeCode, zh, en);
  final sections = <({String title, List<({List<String> keys, String desc})> items})>[
    (
      title: t('导航与搜索', 'Navigation & Search'),
      items: [
        (keys: ['↓', 'J'], desc: t('下一封邮件', 'Next message')),
        (keys: ['↑', 'K'], desc: t('上一封邮件', 'Previous message')),
        (keys: ['⌘K'], desc: t('打开快捷命令面板', 'Open command palette')),
        (keys: ['/'], desc: t('聚焦搜索框', 'Focus search')),
        (keys: ['Shift', 'R'], desc: t('刷新当前邮箱', 'Refresh inbox')),
        (keys: ['Esc'], desc: t('清除筛选 / 退出多选', 'Clear filters / exit multi-select')),
      ],
    ),
    (
      title: t('快捷处理', 'Quick Triage'),
      items: [
        (keys: ['E'], desc: t('归档当前邮件（可撤销）', 'Archive selected message')),
        (keys: ['⌫'], desc: t('移入垃圾箱', 'Move to Trash')),
        (keys: ['S'], desc: t('收藏 / 取消星标', 'Toggle star')),
        (keys: ['P'], desc: t('置顶 / 取消置顶', 'Pin / unpin message')),
        (keys: ['B'], desc: t('稍后提醒 (Snooze)', 'Snooze message')),
        (keys: ['U'], desc: t('标记未读 / 已读', 'Toggle read / unread')),
        (keys: ['T'], desc: t('原位翻译 / 切换原文', 'Translate / show original')),
      ],
    ),
    (
      title: t('写信与回复', 'Compose & Reply'),
      items: [
        (keys: ['C', '⌘N'], desc: t('写新邮件', 'Compose new email')),
        (keys: ['R'], desc: t('回复当前邮件', 'Reply')),
        (keys: ['A'], desc: t('回复全部', 'Reply all')),
        (keys: ['F'], desc: t('转发当前邮件', 'Forward')),
        (keys: ['?'], desc: t('打开快捷键速查表', 'Show this shortcuts panel')),
      ],
    ),
  ];

  var singleKeyOn = singleKeyEnabled ?? false;
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setDialogState) => AlertDialog(
        title: Row(
          children: [
            Icon(
              Icons.keyboard_alt_outlined,
              size: 22,
              color: accentColor(dialogContext),
            ),
            const SizedBox(width: 10),
            Text(t('键盘快捷键', 'Keyboard Shortcuts')),
          ],
        ),
        content: SizedBox(
          width: 460,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (onToggleSingleKey != null) ...[
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Material(
                      color: subtleBg(dialogContext),
                      shape: RoundedRectangleBorder(
                        side: BorderSide(color: borderLine(dialogContext)),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: SwitchListTile(
                        dense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 2,
                        ),
                        title: Text(
                          t(
                            '启用单键快捷键（C / R / E / J / K 等）',
                            'Enable single-key shortcuts (C / R / E / J / K)',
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
                            fontSize: 11,
                            color: mutedColor(dialogContext),
                          ),
                        ),
                        value: singleKeyOn,
                        onChanged: (next) {
                          setDialogState(() => singleKeyOn = next);
                          onToggleSingleKey(next);
                        },
                      ),
                    ),
                  ),
                ],
                for (final section in sections) ...[
                  Padding(
                    padding: const EdgeInsets.only(top: 10, bottom: 8),
                    child: Text(
                      section.title,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: accentColor(dialogContext),
                      ),
                    ),
                  ),
                  for (final item in section.items)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              item.desc,
                              style: const TextStyle(fontSize: 13),
                            ),
                          ),
                          Wrap(
                            spacing: 6,
                            children: [
                              for (final key in item.keys)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: chipBg(dialogContext),
                                    border: Border.all(
                                      color: borderLine(dialogContext),
                                    ),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    key,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      fontFamily: 'monospace',
                                      color: inkColor(dialogContext),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(t('知道了', 'Done')),
          ),
        ],
      ),
    ),
  );
}
