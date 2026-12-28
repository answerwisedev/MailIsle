import 'package:flutter/material.dart';

import 'theme.dart';

String _initial(String value) =>
    value.characters.firstOrNull?.toUpperCase() ?? trLocale('信', 'M');
String chatTime(int millis, {bool full = false}) {
  final d = DateTime.fromMillisecondsSinceEpoch(millis).toLocal();
  final hm =
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  return full ? trLocale('${d.month}月${d.day}日 $hm', '${d.month}/${d.day} $hm') : hm;
}

/// List dates stay meaningful when conversations span several days or years.
String conversationTime(int millis, {DateTime? now}) {
  final d = DateTime.fromMillisecondsSinceEpoch(millis).toLocal();
  final today = (now ?? DateTime.now()).toLocal();
  final day = DateTime(today.year, today.month, today.day);
  if (d.year == today.year && d.month == today.month && d.day == today.day) {
    return chatTime(millis);
  }
  final yesterday = DateTime(day.year, day.month, day.day - 1);
  if (d.year == yesterday.year &&
      d.month == yesterday.month &&
      d.day == yesterday.day) {
    return trLocale('昨天', 'Yesterday');
  }
  return d.year == today.year
      ? trLocale('${d.month}月${d.day}日', '${d.month}/${d.day}')
      : '${d.year}/${d.month}/${d.day}';
}

final _replyPrefixes = RegExp(
  r'^(?:(?:re|fw|fwd|回复|答复|转发)\s*[:：]\s*)+',
  caseSensitive: false,
);

String conversationSubject(String subject) =>
    subject.replaceFirst(_replyPrefixes, '').trim();

class ChatAvatar extends StatelessWidget {
  const ChatAvatar({
    super.key,
    required this.label,
    this.group = false,
    this.own = false,
  });
  final String label;
  final bool group, own;
  @override
  Widget build(BuildContext context) => Container(
    width: 42,
    height: 42,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: own ? accent : chipBg(context),
      borderRadius: BorderRadius.circular(13),
    ),
    child: group
        ? Icon(Icons.people_outline, color: accentColor(context), size: 22)
        : Text(
            _initial(label),
            style: TextStyle(
              color: own ? Colors.white : accentColor(context),
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
          ),
  );
}

class UnreadBadge extends StatelessWidget {
  const UnreadBadge({super.key, required this.count});
  final int count;
  @override
  Widget build(BuildContext context) {
    if (count <= 0) return const SizedBox.shrink();
    final label = count > 99 ? '99+' : '$count';
    final height =
        20.0 *
        (MediaQuery.textScalerOf(context).scale(11) / 11).clamp(1.0, 2.5);
    return Semantics(
      label: trLocale('$count 封未读邮件', '$count unread messages'),
      child: ExcludeSemantics(
        child: Container(
          height: height,
          width: label.length == 1 ? height : null,
          constraints: BoxConstraints(minWidth: height),
          padding: EdgeInsets.symmetric(horizontal: label.length == 1 ? 0 : 6),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: const Color(0xFFD46B54),
            borderRadius: BorderRadius.circular(height / 2),
            border: Border.all(color: surfaceBg(context), width: 1.5),
          ),
          child: Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11,
              height: 1,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }
}
