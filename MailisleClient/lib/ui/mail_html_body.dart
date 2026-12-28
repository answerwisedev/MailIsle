import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show mapEquals, ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../mail_media.dart';
import '../models.dart';
import 'theme.dart';
import 'chat_text.dart';
import 'chat_link_text.dart';

/// Shared native/Web reader: table layout and CSS stay inside Flutter.
class MailHtmlBody extends StatefulWidget {
  const MailHtmlBody({super.key, required this.mail});
  final MailDetail mail;
  @override
  State<MailHtmlBody> createState() => _MailHtmlBodyState();
}

class _MailHtmlBodyState extends State<MailHtmlBody> {
  final _externalImages = ValueNotifier(true);
  final _closing = ValueNotifier(false);
  bool _imageLoadFailed = false;
  bool _hasExternal = false;
  Object _imageSources = Object();
  String _cachedRawHtml = '';
  String _normalizedHtml = '';

  String _prepareHtml(String rawHtml) {
    if (identical(rawHtml, _cachedRawHtml) || rawHtml == _cachedRawHtml) {
      return _normalizedHtml;
    }
    _cachedRawHtml = rawHtml;
    _normalizedHtml = normalizeMailHtmlForFlutter(rawHtml);
    return _normalizedHtml;
  }
  @override
  void didUpdateWidget(MailHtmlBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previous = oldWidget.mail;
    final current = widget.mail;
    if (identical(previous, current)) return;
    final sameMessage =
        previous.summary.id == current.summary.id &&
        previous.summary.accountId == current.summary.accountId;
    if (!sameMessage) _externalImages.value = true;
    if (_imageLoadFailed ||
        !sameMessage ||
        !mapEquals(_inlineLocations(previous), _inlineLocations(current))) {
      _imageSources = Object();
      _imageLoadFailed = false;
    }
    if (previous.bodyHtml != current.bodyHtml) {
      _hasExternal = false;
    }
  }

  @override
  void dispose() {
    _externalImages.dispose();
    _closing.dispose();
    super.dispose();
  }

  Map<String, (String, String?)> _inlineLocations(MailDetail mail) {
    final locations = <String, (String, String?)>{};
    for (final file in mail.attachments) {
      final cid = file.contentId;
      if (cid != null && cid.isNotEmpty) {
        // Match inlineMailAttachment when a content ID appears more than once.
        locations.putIfAbsent(cid, () => (file.part, file.downloadMessageId));
      }
    }
    return locations;
  }

  Widget _placeholder(String label) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Text(label, style: const TextStyle(fontSize: 12, color: muted)),
  );

  Widget _image(Map<Object, String> attributes) {
    final source = attributes['src'] ?? '';
    double? dimension(String name) {
      final value = double.tryParse(attributes[name] ?? '');
      return value != null && value.isFinite && value > 0
          ? value.clamp(1.0, 10000.0)
          : null;
    }

    final width = dimension('width'), height = dimension('height');
    final loading = _placeholder(trLocale('正在加载图片…', 'Loading image...'));
    final reserved = width == null || height == null
        ? null
        : SizedBox(
            width: width,
            child: AspectRatio(
              aspectRatio: width / height,
              child: ClipRect(child: loading),
            ),
          );
    final label = attributes['alt']?.trim();
    final unavailable = _placeholder(
      label?.isNotEmpty == true
          ? trLocale('图片：$label', 'Image: $label')
          : trLocale('图片暂不可用', 'Image unavailable'),
    );
    final embedded = isMailDataImage(source);
    final external = isExternalMailImage(source);
    if (external && !_hasExternal && !_externalImages.value) {
      _hasExternal = true;
      // The HTML renderer is still building its children.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _hasExternal) setState(() {});
      });
    }
    final attachment = embedded || external
        ? null
        : inlineMailAttachment(widget.mail, source);
    if (!embedded && !external && attachment == null) return unavailable;
    Widget display(bool allowed) => _MailHtmlImage(
      session: context.read<AppState>().mediaSession(widget.mail),
      image: MailImageAsset(source, attachment: attachment),
      allowExternal: allowed,
      closing: _closing,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          _imageLoadFailed = true;
          return unavailable;
        }
        if (!snapshot.hasData) return reserved ?? loading;
        final readingWidth = context
            .dependOnInheritedWidgetOfExactType<_MailReadingWidth>()!
            .width;
        final pixelRatio = MediaQuery.devicePixelRatioOf(context);
        // Tables and preformatted content can scroll beyond the reading width.
        var decodeWidth = width ?? readingWidth;
        if (readingWidth > 0 &&
            decodeWidth > readingWidth &&
            Scrollable.maybeOf(context, axis: Axis.horizontal) == null) {
          decodeWidth = readingWidth;
        }
        final cacheWidth = decodeWidth.isFinite && decodeWidth > 0
            ? (decodeWidth * pixelRatio).ceil().clamp(1, 3200)
            : null;
        return Image.memory(
          snapshot.data!,
          width: width,
          cacheWidth: cacheWidth,
          fit: BoxFit.contain,
          frameBuilder: reserved == null
              ? null
              : (_, child, frame, _) => frame == null ? reserved : child,
          errorBuilder: (_, error, stack) => unavailable,
        );
      },
    );
    if (!external) return display(false);
    final blocked = _placeholder(
      label?.isNotEmpty == true
          ? trLocale('外部图片：$label', 'External image: $label')
          : trLocale('外部图片未加载', 'External image not loaded'),
    );
    return ValueListenableBuilder<bool>(
      valueListenable: _externalImages,
      builder: (_, allowed, _) => allowed ? display(true) : blocked,
    );
  }

  static final _hexColor = RegExp(r'^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6})$');
  static final _rgbColor = RegExp(
    r'^rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)(?:\s*,\s*([0-9.]+))?\s*\)$',
    caseSensitive: false,
  );

  static Color? _parseCssColor(String? raw) {
    if (raw == null) return null;
    final value = raw.trim().toLowerCase().replaceAll('!important', '').trim();
    if (value.isEmpty ||
        value == 'transparent' ||
        value == 'none' ||
        value == 'inherit' ||
        value == 'initial') {
      return null;
    }
    if (value == 'black') return const Color(0xFF000000);
    if (value == 'white') return const Color(0xFFFFFFFF);
    if (value == 'gray' || value == 'grey') return const Color(0xFF808080);
    final hex = _hexColor.firstMatch(value);
    if (hex != null) {
      var digits = hex.group(1)!;
      if (digits.length == 3) {
        digits =
            '${digits[0]}${digits[0]}${digits[1]}${digits[1]}${digits[2]}${digits[2]}';
      }
      final parsed = int.tryParse('FF$digits', radix: 16);
      return parsed == null ? null : Color(parsed);
    }
    final rgb = _rgbColor.firstMatch(value);
    if (rgb != null) {
      final a = double.tryParse(rgb.group(4) ?? '1') ?? 1.0;
      if (a <= 0.05) return null;
      return Color.fromARGB(
        255,
        int.parse(rgb.group(1)!).clamp(0, 255),
        int.parse(rgb.group(2)!).clamp(0, 255),
        int.parse(rgb.group(3)!).clamp(0, 255),
      );
    }
    return null;
  }

  static Map<String, String> _inlineStyleMap(dom.Element element) =>
      _parseInlineStyles(element);

  static Color? _explicitBackground(dom.Element element) =>
      _elementExplicitBackground(element);

  static bool _hasLightBackgroundAncestor(dom.Element element) {
    dom.Element? cursor = element;
    while (cursor != null) {
      final bg = _explicitBackground(cursor);
      if (bg != null) return bg.computeLuminance() > 0.45;
      cursor = cursor.parent;
    }
    return false;
  }

  static Map<String, String>? _darkModeStyles(dom.Element element) {
    final styles = _inlineStyleMap(element);
    final ownBg = _explicitBackground(element);
    final ownFg =
        _parseCssColor(styles['color']) ??
        _parseCssColor(element.attributes['color']);
    if (ownBg != null && ownBg.computeLuminance() > 0.45) {
      if (ownFg == null) return const {'color': '#182d32'};
      return null;
    }
    if (_hasLightBackgroundAncestor(element)) return null;
    if (ownFg != null && ownFg.computeLuminance() < 0.35) {
      return const {'color': '#e4efe9'};
    }
    if (element.localName == 'a' &&
        (ownFg == null || ownFg.computeLuminance() < 0.35)) {
      return const {'color': '#5fc69a'};
    }
    return null;
  }

  static final _styledHtml = RegExp(
    r'(<table\b|\bbgcolor\s*=|\bbackground(?:-color)?\s*:|\bcolor\s*:)',
    caseSensitive: false,
  );

  @override
  Widget build(BuildContext context) {
    final dark = isDarkTheme(context);
    final rawHtml = widget.mail.bodyHtml ?? '';
    final normalizedHtml = _prepareHtml(rawHtml);
    final useLightPaper = dark && _styledHtml.hasMatch(rawHtml);
    final body = HtmlWidget(
      normalizedHtml,
      rebuildTriggers: [_imageSources, dark, useLightPaper],
      factoryBuilder: _MailWidgetFactory.new,
      textStyle: TextStyle(
        fontSize: 15,
        height: 1.5,
        color: useLightPaper ? ink : inkColor(context),
      ),
      customStylesBuilder: dark && !useLightPaper ? _darkModeStyles : null,
      customWidgetBuilder: (element) {
        if (element.localName != 'img') return null;
        if (isHiddenMailImage(element)) return const SizedBox.shrink();
        return _image(element.attributes);
      },
      onTapUrl: (url) async {
        final uri = mailLinkUri(url);
        if (uri != null) await openMailLink(context, uri);
        return true;
      },
    );
    final content = ClipRect(
      child: LayoutBuilder(
        builder: (context, constraints) =>
            _MailReadingWidth(width: constraints.maxWidth, child: body),
      ),
    );
    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _closing.value = true;
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_hasExternal && !_externalImages.value)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () => setState(() => _externalImages.value = true),
                icon: const Icon(Icons.image_outlined, size: 17),
                label: Text(
                  trLocale('显示外部图片', 'Show external images'),
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ),
          if (useLightPaper)
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFFF6F7F5),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: borderLine(context)),
              ),
              child: content,
            )
          else
            content,
        ],
      ),
    );
  }
}

// Let images resize independently of the cached HTML widget tree.
class _MailReadingWidth extends InheritedWidget {
  const _MailReadingWidth({required this.width, required super.child});

  final double width;

  @override
  bool updateShouldNotify(_MailReadingWidth oldWidget) =>
      width != oldWidget.width;
}

class _MailHtmlImage extends StatefulWidget {
  const _MailHtmlImage({
    required this.session,
    required this.image,
    required this.allowExternal,
    required this.closing,
    required this.builder,
  });

  final MailMediaSession session;
  final MailImageAsset image;
  final bool allowExternal;
  final ValueListenable<bool> closing;
  final AsyncWidgetBuilder<Uint8List> builder;

  @override
  State<_MailHtmlImage> createState() => _MailHtmlImageState();
}

class _MailHtmlImageState extends State<_MailHtmlImage> {
  Completer<void>? _lifetime;
  Future<Uint8List>? _bytes;
  Uint8List? _initialBytes;
  AsyncSnapshot<Uint8List> _displayed = const AsyncSnapshot.nothing();

  @override
  void initState() {
    super.initState();
    widget.closing.addListener(_stop);
    if (!widget.closing.value) _load();
  }

  void _stop() {
    final lifetime = _lifetime;
    if (lifetime == null) return;
    setState(() => _lifetime = null);
    lifetime.complete();
  }

  @override
  void didUpdateWidget(_MailHtmlImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previous = _lifetime;
    if (previous == null ||
        (oldWidget.session == widget.session &&
            oldWidget.image.source == widget.image.source &&
            oldWidget.image.attachment?.part == widget.image.attachment?.part &&
            oldWidget.allowExternal == widget.allowExternal)) {
      return;
    }
    _load();
    previous.complete();
  }

  void _load() {
    final lifetime = _lifetime = Completer<void>();
    _bytes = widget.session.thumbnail(
      widget.image,
      allowExternal: widget.allowExternal,
      lifetime: lifetime,
    )..ignore();
    _initialBytes = widget.session.cachedImagePreview(
      widget.image,
      allowExternal: widget.allowExternal,
    );
  }

  @override
  void dispose() {
    widget.closing.removeListener(_stop);
    _lifetime?.complete();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
    key: ObjectKey(_bytes),
    future: _lifetime == null ? null : _bytes,
    initialData: _initialBytes,
    builder: (context, snapshot) {
      // Keep the last displayed image or placeholder during the exit animation.
      if (_lifetime != null) _displayed = snapshot;
      return widget.builder(context, _displayed);
    },
  );
}

// All image requests go through the explicit mail policy above, including CSS backgrounds.
class _MailWidgetFactory extends WidgetFactory {
  @override
  ImageProvider? imageProviderFromNetwork(String url) => null;
  @override
  ImageProvider? imageProviderFromAsset(String url) => null;
  @override
  ImageProvider? imageProviderFromFileUri(String url) => null;
}

final _tableTagPattern = RegExp(r'<table\b', caseSensitive: false);
final _fullDocumentTagPattern = RegExp(
  r'<(?:!doctype|html|body)\b',
  caseSensitive: false,
);
final _invisibleSpacePattern = RegExp(r'[\s\u00A0\u200B\uFEFF]+');
final _pxValuePattern = RegExp(
  r'^([0-9]+(?:\.[0-9]+)?)(?:px)?$',
  caseSensitive: false,
);
final _percentValuePattern = RegExp(r'^([0-9]+(?:\.[0-9]+)?)%$');
final _zeroBorderWidthPattern = RegExp(
  r'(?:^|\s)0+(?:\.0+)?(?:px|em|rem|pt|%)?(?:\s|$)',
  caseSensitive: false,
);
final _nonZeroBorderWidthPattern = RegExp(
  r'(?:^|\s)(?!0+(?:\.0+)?(?:px|em|rem|pt|%)?(?:\s|$))([0-9]*\.?[0-9]+(?:px|em|rem|pt|%)|thin|medium|thick)(?:\s|$)',
  caseSensitive: false,
);

Map<String, String> _parseInlineStyles(dom.Element element) {
  final style = element.attributes['style'];
  if (style == null || style.isEmpty) return const {};
  final map = <String, String>{};
  for (final part in style.split(';')) {
    final sep = part.indexOf(':');
    if (sep <= 0) continue;
    final key = part.substring(0, sep).trim().toLowerCase();
    final val = part.substring(sep + 1).trim();
    if (key.isNotEmpty && val.isNotEmpty) map[key] = val;
  }
  return map;
}

void _writeInlineStyles(dom.Element element, Map<String, String> styles) {
  if (styles.isEmpty) {
    element.attributes.remove('style');
    return;
  }
  element.attributes['style'] = styles.entries
      .map((entry) => '${entry.key}:${entry.value}')
      .join(';');
}

Color? _elementExplicitBackground(dom.Element element) {
  final styles = _parseInlineStyles(element);
  return _MailHtmlBodyState._parseCssColor(styles['background-color']) ??
      _MailHtmlBodyState._parseCssColor(styles['background']) ??
      _MailHtmlBodyState._parseCssColor(element.attributes['bgcolor']);
}

bool _hasVisibleBoxDecoration(dom.Element element) {
  if (_elementExplicitBackground(element) != null) return true;
  final styles = _parseInlineStyles(element);
  final bg = styles['background']?.toLowerCase() ?? '';
  if (bg.contains('url(') || bg.contains('gradient(')) return true;
  for (final key in const [
    'border',
    'border-top',
    'border-right',
    'border-bottom',
    'border-left',
    'border-width',
  ]) {
    final raw = styles[key];
    if (raw == null) continue;
    final normalized = raw
        .toLowerCase()
        .replaceAll('!important', '')
        .trim();
    if (normalized.isEmpty ||
        normalized == '0' ||
        normalized == '0px' ||
        normalized == 'none' ||
        normalized == 'hidden' ||
        normalized.contains('transparent') ||
        _zeroBorderWidthPattern.hasMatch(normalized)) {
      continue;
    }
    if (_nonZeroBorderWidthPattern.hasMatch(normalized) ||
        normalized.contains('solid') ||
        normalized.contains('dashed') ||
        normalized.contains('dotted') ||
        normalized.contains('double')) {
      return true;
    }
  }
  return false;
}

int _spanCount(dom.Element cell, String attr) =>
    int.tryParse(cell.attributes[attr]?.trim() ?? '') ?? 1;

bool _isEmptySpacerCell(dom.Element cell) {
  if (cell.localName != 'td') return false;
  if (_spanCount(cell, 'colspan') > 1 || _spanCount(cell, 'rowspan') > 1) {
    return false;
  }
  if (cell.text.replaceAll(_invisibleSpacePattern, '').isNotEmpty) {
    return false;
  }
  if (_hasVisibleBoxDecoration(cell)) return false;
  for (final child in cell.querySelectorAll('*')) {
    final tag = child.localName;
    if (tag == 'img') {
      if (!isHiddenMailImage(child)) return false;
      continue;
    }
    if (const {
      'table',
      'hr',
      'a',
      'button',
      'input',
      'textarea',
      'select',
      'iframe',
      'svg',
      'video',
      'audio',
      'object',
      'embed',
      'ul',
      'ol',
      'dl',
      'blockquote',
      'pre',
    }.contains(tag)) {
      return false;
    }
    if (_hasVisibleBoxDecoration(child)) return false;
  }
  return true;
}

double? _parsePx(String? raw) {
  if (raw == null) return null;
  final cleaned = raw.trim().replaceAll('!important', '').trim();
  final match = _pxValuePattern.firstMatch(cleaned);
  return match == null ? null : double.tryParse(match.group(1)!);
}

double? _parsePercent(String? raw) {
  if (raw == null) return null;
  final cleaned = raw.trim().replaceAll('!important', '').trim();
  final match = _percentValuePattern.firstMatch(cleaned);
  return match == null ? null : double.tryParse(match.group(1)!);
}

int _spacerPaddingPx(List<dom.Element> spacers) {
  var total = 0.0;
  for (final cell in spacers) {
    final styles = _parseInlineStyles(cell);
    final widthRaw = styles['width'] ?? cell.attributes['width'];
    final px = _parsePx(widthRaw);
    if (px != null) {
      total += px.clamp(0.0, 32.0);
      continue;
    }
    final pct = _parsePercent(widthRaw);
    if (pct != null && pct > 0 && pct <= 12) {
      final maxPx = _parsePx(styles['max-width']);
      total += maxPx != null ? maxPx.clamp(0.0, 20.0) : 12.0;
    }
  }
  return total.round().clamp(0, 32);
}

List<dom.Element> _directTableRows(dom.Element table) {
  final rows = <dom.Element>[];
  for (final child in table.children) {
    final tag = child.localName;
    if (tag == 'tr') {
      rows.add(child);
    } else if (tag == 'thead' || tag == 'tbody' || tag == 'tfoot') {
      for (final sectionChild in child.children) {
        if (sectionChild.localName == 'tr') rows.add(sectionChild);
      }
    }
  }
  return rows;
}

bool _stripBlockDisplayOnTablePart(dom.Element element) {
  final styles = _parseInlineStyles(element);
  final display = styles['display']
      ?.toLowerCase()
      .replaceAll('!important', '')
      .trim();
  if (display == 'block' || display == 'inline-block') {
    final updated = Map<String, String>.from(styles)..remove('display');
    _writeInlineStyles(element, updated);
    return true;
  }
  return false;
}

/// Normalizes email table layouts that Flutter's `HtmlWidget` squishes:
/// - Strips leading/trailing empty spacer `<td>` columns (e.g., 3-column
///   centering/gutter tables) that `HtmlTable` otherwise distributes equally.
/// - Removes empty `<tr>` rows and `display: block` on `tbody`/`thead`/`tfoot`/`tr`
///   so nested data tables stay intact.
String normalizeMailHtmlForFlutter(String rawHtml) {
  if (rawHtml.isEmpty || !_tableTagPattern.hasMatch(rawHtml)) return rawHtml;
  final fullDoc = _fullDocumentTagPattern.hasMatch(rawHtml);
  final dom.Document? document = fullDoc ? html.parse(rawHtml) : null;
  final dom.DocumentFragment? fragment = fullDoc
      ? null
      : html.parseFragment(rawHtml);
  final tables =
      (document?.querySelectorAll('table') ??
              fragment!.querySelectorAll('table'))
          .reversed
          .toList();
  var changed = false;

  for (final table in tables) {
    for (final child in List<dom.Element>.from(table.children)) {
      final tag = child.localName;
      if (tag == 'thead' || tag == 'tbody' || tag == 'tfoot') {
        if (_stripBlockDisplayOnTablePart(child)) changed = true;
      }
    }

    final rows = <dom.Element>[];
    for (final row in _directTableRows(table)) {
      if (_stripBlockDisplayOnTablePart(row)) changed = true;
      final cells = row.children
          .where((c) => c.localName == 'td' || c.localName == 'th')
          .toList();
      if (cells.isEmpty &&
          row.text.replaceAll(_invisibleSpacePattern, '').isEmpty) {
        row.remove();
        changed = true;
        continue;
      }
      rows.add(row);
    }
    if (rows.isEmpty) continue;

    final rowCells = rows
        .map(
          (row) => row.children
              .where((c) => c.localName == 'td' || c.localName == 'th')
              .toList(),
        )
        .toList();
    if (rowCells.any(
      (cells) => cells.any((cell) => _spanCount(cell, 'rowspan') > 1),
    )) {
      continue;
    }
    var colCount = 0;
    for (final cells in rowCells) {
      if (cells.length > colCount) colCount = cells.length;
    }
    if (colCount < 2) continue;

    final normalRows = <List<dom.Element>>[];
    final fullSpanBannerCells = <dom.Element>[];
    var supportedGrid = true;
    for (final cells in rowCells) {
      if (cells.length == colCount &&
          cells.every((cell) => _spanCount(cell, 'colspan') <= 1)) {
        normalRows.add(cells);
      } else if (cells.length == 1 &&
          _spanCount(cells.single, 'colspan') == colCount) {
        fullSpanBannerCells.add(cells.single);
      } else {
        supportedGrid = false;
        break;
      }
    }
    if (!supportedGrid || normalRows.isEmpty) continue;

    var leftSpacers = 0;
    while (leftSpacers < colCount - 1 &&
        normalRows.every((cells) => _isEmptySpacerCell(cells[leftSpacers]))) {
      leftSpacers++;
    }
    var rightSpacers = 0;
    while (leftSpacers + rightSpacers < colCount - 1 &&
        normalRows.every(
          (cells) => _isEmptySpacerCell(cells[colCount - 1 - rightSpacers]),
        )) {
      rightSpacers++;
    }
    if (leftSpacers == 0 && rightSpacers == 0) continue;

    final leftPadPx = leftSpacers > 0
        ? _spacerPaddingPx(normalRows.first.sublist(0, leftSpacers))
        : 0;
    final rightPadPx = rightSpacers > 0
        ? _spacerPaddingPx(
            normalRows.first.sublist(colCount - rightSpacers, colCount),
          )
        : 0;

    for (final cells in normalRows) {
      for (var i = 0; i < leftSpacers; i++) {
        cells[i].remove();
      }
      for (var i = colCount - rightSpacers; i < colCount; i++) {
        cells[i].remove();
      }
      final remaining = cells.sublist(leftSpacers, colCount - rightSpacers);
      if (leftPadPx > 0) {
        final first = remaining.first;
        final styles = Map<String, String>.from(_parseInlineStyles(first));
        if (!styles.containsKey('padding') &&
            !styles.containsKey('padding-left')) {
          styles['padding-left'] = '${leftPadPx}px';
          _writeInlineStyles(first, styles);
        }
      }
      if (rightPadPx > 0) {
        final last = remaining.last;
        final styles = Map<String, String>.from(_parseInlineStyles(last));
        if (!styles.containsKey('padding') &&
            !styles.containsKey('padding-right')) {
          styles['padding-right'] = '${rightPadPx}px';
          _writeInlineStyles(last, styles);
        }
      }
    }
    final newColCount = colCount - leftSpacers - rightSpacers;
    for (final bannerCell in fullSpanBannerCells) {
      if (newColCount <= 1) {
        bannerCell.attributes.remove('colspan');
      } else {
        bannerCell.attributes['colspan'] = '$newColCount';
      }
    }
    changed = true;
  }

  if (!changed) return rawHtml;
  return fullDoc ? document!.outerHtml : fragment!.outerHtml;
}
