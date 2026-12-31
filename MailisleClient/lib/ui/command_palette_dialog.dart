import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import 'theme.dart';

class CommandPaletteEntry {
  const CommandPaletteEntry({
    required this.id,
    required this.groupLabel,
    required this.title,
    this.subtitle,
    this.shortcut,
    this.keywords = '',
    required this.icon,
    required this.onRun,
  });

  final String id;
  final String groupLabel;
  final String title;
  final String? subtitle;
  final String? shortcut;
  final String keywords;
  final IconData icon;
  final VoidCallback onRun;
}

Future<void> showCommandPalette(
  BuildContext context, {
  required AppState state,
  required List<CommandPaletteEntry> entries,
  required ValueChanged<String> onRunSearch,
}) => showDialog<void>(
  context: context,
  builder: (_) => _CommandPaletteDialog(
    localeCode: state.localeCode,
    entries: entries,
    onRunSearch: onRunSearch,
  ),
);

class _CommandPaletteDialog extends StatefulWidget {
  const _CommandPaletteDialog({
    required this.localeCode,
    required this.entries,
    required this.onRunSearch,
  });

  final String localeCode;
  final List<CommandPaletteEntry> entries;
  final ValueChanged<String> onRunSearch;

  @override
  State<_CommandPaletteDialog> createState() => _CommandPaletteDialogState();
}

class _CommandPaletteDialogState extends State<_CommandPaletteDialog> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  final _scrollController = ScrollController();
  final Map<int, GlobalKey> _itemKeys = <int, GlobalKey>{};
  int _selectedIndex = 0;

  void _scrollSelectedIntoView(int index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _itemKeys[index]?.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          duration: const Duration(milliseconds: 80),
          alignmentPolicy: ScrollPositionAlignmentPolicy.explicit,
          alignment: 0.5,
        );
      } else if (_scrollController.hasClients) {
        final target = (index * 54.0).clamp(
          0.0,
          _scrollController.position.maxScrollExtent,
        );
        _scrollController.jumpTo(target);
      }
    });
  }

  String t(String zh, String en) => trCode(widget.localeCode, zh, en);

  List<CommandPaletteEntry> get _filtered {
    final q = _controller.text.trim().toLowerCase();
    final matched = q.isEmpty
        ? widget.entries
        : widget.entries.where((e) {
            final hay = '${e.title} ${e.subtitle ?? ''} ${e.keywords}'.toLowerCase();
            return hay.contains(q);
          }).toList();
    if (q.isNotEmpty) {
      return [
        ...matched,
        CommandPaletteEntry(
          id: 'search-direct',
          groupLabel: t('搜索', 'Search'),
          title: t('全文搜索：「${_controller.text.trim()}」', 'Search all mail for "${_controller.text.trim()}"'),
          subtitle: t(
            '支持 from:、filename:、newer_than:7d、label:、-排除',
            'Supports from:, filename:, newer_than:7d, label:, -exclude',
          ),
          shortcut: '↵',
          icon: Icons.manage_search_rounded,
          onRun: () => widget.onRunSearch(_controller.text.trim()),
        ),
      ];
    }
    return matched;
  }

  void _execute(CommandPaletteEntry entry) {
    Navigator.of(context).pop();
    entry.onRun();
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final items = _filtered;
    if (_selectedIndex >= items.length) {
      _selectedIndex = items.isEmpty ? 0 : items.length - 1;
    }
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 64),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: borderLine(context)),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 520),
        child: Focus(
          onKeyEvent: (_, event) {
            if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
              return KeyEventResult.ignored;
            }
            if (event.logicalKey == LogicalKeyboardKey.escape) {
              Navigator.of(context).pop();
              return KeyEventResult.handled;
            }
            if (items.isEmpty) return KeyEventResult.ignored;
            if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
              final next = (_selectedIndex + 1) % items.length;
              setState(() => _selectedIndex = next);
              _scrollSelectedIntoView(next);
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
              final prev = (_selectedIndex - 1 + items.length) % items.length;
              setState(() => _selectedIndex = prev);
              _scrollSelectedIntoView(prev);
              return KeyEventResult.handled;
            }
            if (event.logicalKey == LogicalKeyboardKey.enter) {
              _execute(items[_selectedIndex]);
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                color: subtleBg(context),
                padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
                child: Row(
                  children: [
                    Icon(
                      Icons.terminal_rounded,
                      size: 18,
                      color: accentColor(context),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _controller,
                        focusNode: _focus,
                        autofocus: true,
                        onChanged: (_) => setState(() => _selectedIndex = 0),
                        onSubmitted: (_) {
                          final current = _filtered;
                          if (current.isNotEmpty) {
                            _execute(current[_selectedIndex.clamp(0, current.length - 1)]);
                          }
                        },
                        decoration: InputDecoration(
                          border: InputBorder.none,
                          isDense: true,
                          contentPadding: EdgeInsets.zero,
                          hintText: t(
                            '输入命令、切换邮箱、打开智能视图，或直接全文搜索…',
                            'Type a command, switch mailbox, open smart view, or search…',
                          ),
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: chipBg(context),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: borderLine(context)),
                      ),
                      child: const Text(
                        'Esc',
                        style: TextStyle(fontSize: 10, fontFamily: 'monospace'),
                      ),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: borderLine(context)),
              Flexible(
                child: ListView.separated(
                  controller: _scrollController,
                  shrinkWrap: true,
                  itemCount: items.length,
                  separatorBuilder: (_, _) =>
                      Divider(height: 1, color: borderLine(context).withValues(alpha: 0.45)),
                  itemBuilder: (ctx, idx) {
                    final item = items[idx];
                    final selected = idx == _selectedIndex;
                    final itemKey = _itemKeys.putIfAbsent(idx, GlobalKey.new);
                    return Material(
                      key: itemKey,
                      color: selected ? selectedTileBg(ctx) : Colors.transparent,
                      child: InkWell(
                        onTap: () => _execute(item),
                        onHover: (hovering) {
                          if (hovering && _selectedIndex != idx) {
                            setState(() => _selectedIndex = idx);
                          }
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                          child: Row(
                            children: [
                              Icon(
                                item.icon,
                                size: 18,
                                color: selected ? accentColor(ctx) : mutedColor(ctx),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      item.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: selected ? accentColor(ctx) : inkColor(ctx),
                                      ),
                                    ),
                                    if (item.subtitle != null && item.subtitle!.isNotEmpty)
                                      Text(
                                        item.subtitle!,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: mutedColor(ctx),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: chipBg(ctx),
                                  borderRadius: BorderRadius.circular(5),
                                ),
                                child: Text(
                                  item.groupLabel,
                                  style: TextStyle(fontSize: 10, color: mutedColor(ctx)),
                                ),
                              ),
                              if (item.shortcut != null) ...[
                                const SizedBox(width: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                  decoration: BoxDecoration(
                                    border: Border.all(color: borderLine(ctx)),
                                    borderRadius: BorderRadius.circular(5),
                                  ),
                                  child: Text(
                                    item.shortcut!,
                                    style: const TextStyle(
                                      fontSize: 10,
                                      fontFamily: 'monospace',
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
              Divider(height: 1, color: borderLine(context)),
              Container(
                color: subtleBg(context),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      t('↑/↓ 选择 · Enter 执行 · Esc 关闭', '↑/↓ navigate · Enter run · Esc close'),
                      style: TextStyle(fontSize: 11, color: mutedColor(context)),
                    ),
                    Text(
                      t('MailIsle 命令面板', 'MailIsle Command Palette'),
                      style: TextStyle(fontSize: 11, color: mutedColor(context)),
                    ),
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
