import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'chat_text.dart';
import 'theme.dart';

Future<void> openMailLink(BuildContext context, Uri uri) async {
  if (mailLinkUri(uri.toString()) == null) return;
  try {
    final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!opened && context.mounted) {
      showError(context, trLocale('无法打开此链接', 'Unable to open this link'));
    }
  } catch (_) {
    if (context.mounted) {
      showError(context, trLocale('无法打开此链接', 'Unable to open this link'));
    }
  }
}

/// Selectable text with real HTML destinations and link recognition for plain mail.
class ChatLinkText extends StatefulWidget {
  const ChatLinkText({
    super.key,
    required this.text,
    required this.links,
    this.onOpen,
  });
  final String text;
  final List<ChatLink> links;
  final Future<void> Function(Uri)? onOpen;
  @override
  State<ChatLinkText> createState() => _ChatLinkTextState();
}

class _ChatLinkTextState extends State<ChatLinkText> {
  final _recognizers = <ChatLink, TapGestureRecognizer>{};
  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(ChatLinkText oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    final active = widget.links
        .where(
          (link) =>
              link.start >= 0 &&
              link.end > link.start &&
              link.end <= widget.text.length &&
              mailLinkUri(link.uri.toString()) != null,
        )
        .toSet();
    for (final link in _recognizers.keys.toList()) {
      if (!active.contains(link)) _recognizers.remove(link)!.dispose();
    }
    for (final link in active) {
      _recognizers.putIfAbsent(link, TapGestureRecognizer.new).onTap = () {
        unawaited(
          widget.onOpen?.call(link.uri) ?? openMailLink(context, link.uri),
        );
      };
    }
  }

  @override
  void dispose() {
    for (final recognizer in _recognizers.values) {
      recognizer.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final linkColor = accentColor(context);
    final textColor = inkColor(context);
    final spans = <InlineSpan>[];
    var cursor = 0;
    final links = _recognizers.keys.toList()
      ..sort((a, b) => a.start.compareTo(b.start));
    for (final link in links) {
      if (link.start < cursor) continue;
      if (link.start > cursor) {
        spans.add(TextSpan(text: widget.text.substring(cursor, link.start)));
      }
      spans.add(
        TextSpan(
          text: widget.text.substring(link.start, link.end),
          style: TextStyle(
            color: linkColor,
            decoration: TextDecoration.underline,
            decorationColor: linkColor,
          ),
          mouseCursor: SystemMouseCursors.click,
          recognizer: _recognizers[link],
        ),
      );
      cursor = link.end;
    }
    if (cursor < widget.text.length) {
      spans.add(TextSpan(text: widget.text.substring(cursor)));
    }
    return SelectableText.rich(
      TextSpan(children: spans),
      style: TextStyle(fontSize: 14, height: 1.7, color: textColor),
    );
  }
}
