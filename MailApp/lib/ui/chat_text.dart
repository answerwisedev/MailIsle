import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;

import '../models.dart';

final _comparisonWhitespace = RegExp(r'[\s\u00a0\u200b\ufeff]+');
final _blankLine = RegExp(r'^[\s\u00a0\u200b\ufeff]*$');
final _htmlWhitespace = RegExp(r'[\s\u00a0]+');
final _spaceEnd = RegExp(r'\s$');
final _linkWhitespace = RegExp(r'[\x00-\x20\x7f]');
final _linkControl = RegExp(r'[\x00-\x1f\x7f]');
final _linkEmailAddress = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');
final _hiddenStyle = RegExp(
  r'(?:display\s*:\s*none|visibility\s*:\s*hidden)',
  caseSensitive: false,
);
final _mailDocuments = Expando<ChatText>();

class ChatLink {
  const ChatLink(this.start, this.end, this.uri);
  final int start, end;
  final Uri uri;
  @override
  bool operator ==(Object other) =>
      other is ChatLink &&
      start == other.start &&
      end == other.end &&
      uri == other.uri;
  @override
  int get hashCode => Object.hash(start, end, uri);
}

class ChatText {
  const ChatText(this.text, [List<ChatLink> links = const []]) : _links = links;
  final String text;
  final List<ChatLink> _links;
  List<ChatLink> get links => _links;

  /// Only links whose complete label fits in the visible prefix.
  List<ChatLink> linksThrough(int end) =>
      List.unmodifiable(links.where((link) => link.end <= end));
}

class _LinkedChatText extends ChatText {
  _LinkedChatText(ChatText compact) : super(compact.text, compact.links);

  @override
  late final List<ChatLink> links = List.unmodifiable(_linkify(text, _links));

  @override
  List<ChatLink> linksThrough(int end) =>
      List.unmodifiable(_linkify(text, _links, end));
}

/// Only web links and valid email compose links may leave the mail reader.
Uri? mailLinkUri(String value) {
  final text = value.trim();
  final uri = Uri.tryParse(text);
  if (uri == null || _linkWhitespace.hasMatch(text)) return null;
  try {
    if (_linkControl.hasMatch(Uri.decodeComponent(uri.toString()))) return null;
  } catch (_) {
    return null;
  }
  if (['http', 'https'].contains(uri.scheme) &&
      uri.hasAuthority &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty) {
    return uri;
  }
  if (uri.scheme == 'mailto' &&
      !uri.hasAuthority &&
      _linkEmailAddress.hasMatch(uri.path)) {
    return uri;
  }
  return null;
}

/// Presentation only: preserve link ranges alongside the cleaned body.
ChatText chatBodyDocument(
  String plainText,
  String? htmlBody, {
  void Function(dom.DocumentFragment)? onParsedHtml,
}) {
  var document = ChatText(
    plainText.replaceAll('\r\n', '\n').replaceAll('\r', '\n'),
  );
  if (htmlBody != null && htmlBody.isNotEmpty) {
    final fragment = html.parseFragment(htmlBody);
    onParsedHtml?.call(fragment);
    final (document: rendered, :skippedHidden) = _htmlText(fragment);
    final plainWords = plainText.trim().isEmpty ? null : _words(plainText);
    if (plainWords == null ||
        plainWords == _words(rendered.text) ||
        (skippedHidden &&
            plainWords ==
                _words(
                  _htmlText(fragment, includeHidden: true).document.text,
                ))) {
      document = rendered;
    }
  }
  return _LinkedChatText(_compactSpacing(document));
}

ChatText mailBodyDocument(
  MailDetail mail, {
  void Function(dom.DocumentFragment)? onParsedHtml,
}) => _mailDocuments[mail] ??= chatBodyDocument(
  mail.bodyText,
  mail.bodyHtml,
  onParsedHtml: onParsedHtml,
);

bool reuseMailBodyDocument(MailDetail mail, {required MailDetail from}) {
  final cached = _mailDocuments[from];
  if (cached == null ||
      from.bodyText != mail.bodyText ||
      from.bodyHtml != mail.bodyHtml) {
    return false;
  }
  _mailDocuments[mail] ??= cached;
  return true;
}

String chatBodyText(String plainText, String? htmlBody) =>
    chatBodyDocument(plainText, htmlBody).text;

String _words(String text) => text.replaceAll(_comparisonWhitespace, '');

ChatText _compactSpacing(ChatText document) {
  final output = StringBuffer();
  final segments = document.links.isEmpty ? null : <(int, int, int)>[];
  var sourceOffset = 0;
  var blank = false;
  for (final line in document.text.split('\n')) {
    if (_blankLine.hasMatch(line)) {
      blank = output.isNotEmpty;
    } else {
      if (output.isNotEmpty) output.write(blank ? '\n\n' : '\n');
      final clean = line.trimRight();
      segments?.add((sourceOffset, sourceOffset + clean.length, output.length));
      output.write(clean);
      blank = false;
    }
    sourceOffset += line.length + 1;
  }
  if (segments == null) return ChatText(output.toString());
  final links = <ChatLink>[];
  int segmentAt(int offset, {required bool end}) {
    var low = 0, high = segments.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      final before = end
          ? segments[middle].$1 < offset
          : segments[middle].$2 <= offset;
      if (before) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return end ? low - 1 : low;
  }

  for (final link in document.links) {
    final first = segmentAt(link.start, end: false);
    final last = segmentAt(link.end, end: true);
    if (first >= segments.length || last < first) continue;
    final (firstStart, _, firstOutput) = segments[first];
    final (lastStart, lastEnd, lastOutput) = segments[last];
    final start =
        firstOutput + (link.start > firstStart ? link.start - firstStart : 0);
    final end =
        lastOutput + (link.end < lastEnd ? link.end : lastEnd) - lastStart;
    if (end > start) links.add(ChatLink(start, end, link.uri));
  }
  return ChatText(output.toString(), links);
}

final _webAddress = RegExp(
  r'''(?:https?://|www\.|mailto:)[^\s<>"'，。！？；、]+''',
  caseSensitive: false,
);
final _wordBeforeAddress = RegExp(r'[a-zA-Z0-9_@]');

List<ChatLink> _linkify(String text, List<ChatLink> anchors, [int? through]) {
  final limit = through?.clamp(0, text.length) ?? text.length;
  final visible = limit == text.length ? text : text.substring(0, limit);
  final sorted = anchors.where((link) => link.start < limit).toList()
    ..sort((a, b) => a.start.compareTo(b.start));
  final links = sorted.where((link) => link.end <= limit).toList();
  var anchorIndex = 0;
  for (final match in _webAddress.allMatches(visible)) {
    if (match.start > 0 && _wordBeforeAddress.hasMatch(text[match.start - 1])) {
      continue;
    }
    while (anchorIndex < sorted.length &&
        sorted[anchorIndex].end <= match.start) {
      anchorIndex++;
    }
    if (anchorIndex < sorted.length &&
        sorted[anchorIndex].start <= match.start) {
      continue;
    }
    // Check a URL at the cutoff against the original text before linking it.
    final complete = match.end == limit && limit < text.length
        ? _webAddress.matchAsPrefix(text, match.start)!
        : match;
    final raw = complete.group(0)!;
    Map<String, int>? counts;
    var length = raw.length;
    while (length > 0) {
      final last = raw[length - 1];
      if ('.、,:;!?：；！？'.contains(last)) {
        length--;
        continue;
      }
      final open = const {
        ')': '(',
        ']': '[',
        '}': '{',
        '）': '（',
        '】': '【',
        '》': '《',
        '」': '「',
      }[last];
      if (open == null) break;
      if (counts == null) {
        counts = {};
        for (var index = 0; index < raw.length; index++) {
          final unit = raw[index];
          counts[unit] = (counts[unit] ?? 0) + 1;
        }
      }
      if (counts[last]! <= (counts[open] ?? 0)) break;
      counts[last] = counts[last]! - 1;
      length--;
    }
    final end = match.start + length;
    if (end > limit) continue;
    if (anchorIndex < sorted.length && end > sorted[anchorIndex].start) {
      continue;
    }
    final address = raw.substring(0, length);
    final uri = mailLinkUri(
      address.length >= 4 && address.substring(0, 4).toLowerCase() == 'www.'
          ? 'https://$address'
          : address,
    );
    if (uri != null) links.add(ChatLink(match.start, end, uri));
  }
  links.sort((a, b) => a.start.compareTo(b.start));
  return links;
}

({ChatText document, bool skippedHidden}) _htmlText(
  dom.DocumentFragment fragment, {
  bool includeHidden = false,
}) {
  final output = StringBuffer();
  final links = <ChatLink>[];
  final anchorStarts = <dom.Node, (int, Uri)>{};
  var newlines = 0;
  var atLineStart = true;
  var endsWithSpace = false;
  var skippedHidden = false;
  void lineBreak([int count = 1]) {
    if (output.isEmpty) return;
    while (newlines < count) {
      output.write('\n');
      newlines++;
    }
    atLineStart = true;
    endsWithSpace = true;
  }

  void text(String value, {bool preserve = false}) {
    var normalized = preserve
        ? value.replaceAll('\r\n', '\n').replaceAll('\r', '\n')
        : value.replaceAll(_htmlWhitespace, ' ');
    if (!preserve && (atLineStart || endsWithSpace)) {
      normalized = normalized.trimLeft();
    }
    if (normalized.isEmpty) return;
    output.write(normalized);
    endsWithSpace = _spaceEnd.hasMatch(normalized);
    if (normalized.trim().isNotEmpty) {
      newlines = 0;
      atLineStart = normalized.endsWith('\n');
    }
  }

  const blocks = {
    'address',
    'article',
    'aside',
    'blockquote',
    'dd',
    'div',
    'dl',
    'dt',
    'fieldset',
    'figcaption',
    'figure',
    'footer',
    'form',
    'h1',
    'h2',
    'h3',
    'h4',
    'h5',
    'h6',
    'header',
    'hr',
    'li',
    'main',
    'nav',
    'ol',
    'p',
    'pre',
    'section',
    'table',
    'tr',
    'ul',
  };
  // Walk iteratively so deeply nested mail templates cannot exhaust the stack.
  final pending = <(dom.Node, bool, bool)>[(fragment, false, false)];
  while (pending.isNotEmpty) {
    final (node, closing, preserve) = pending.removeLast();
    if (node is dom.Text) {
      if (!closing) text(node.data, preserve: preserve);
      continue;
    }
    final tag = node is dom.Element ? node.localName : null;
    if (const {'head', 'script', 'style', 'template'}.contains(tag)) continue;
    if (!includeHidden &&
        node is dom.Element &&
        (node.attributes.containsKey('hidden') ||
            _hiddenStyle.hasMatch(node.attributes['style'] ?? ''))) {
      skippedHidden = true;
      continue;
    }
    if (closing) {
      final anchor = anchorStarts.remove(node);
      if (anchor != null && output.length > anchor.$1) {
        links.add(ChatLink(anchor.$1, output.length, anchor.$2));
      }
      if (blocks.contains(tag)) lineBreak(tag == 'p' ? 2 : 1);
      if (tag == 'td' || tag == 'th') text('  ', preserve: true);
      continue;
    }
    if (!includeHidden && tag == 'a' && node is dom.Element) {
      final uri = mailLinkUri(node.attributes['href'] ?? '');
      if (uri != null) anchorStarts[node] = (output.length, uri);
    }
    if (tag == 'br') {
      lineBreak(newlines + 1);
      continue;
    }

    if (blocks.contains(tag)) lineBreak();
    pending.add((node, true, preserve));
    for (final child in node.nodes.reversed) {
      pending.add((child, false, preserve || tag == 'pre'));
    }
  }
  return (
    document: ChatText(output.toString(), links),
    skippedHidden: skippedHidden,
  );
}
