import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show mapEquals, ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter_widget_from_html_core/flutter_widget_from_html_core.dart';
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
  final _externalImages = ValueNotifier(false);
  final _closing = ValueNotifier(false);
  bool _imageLoadFailed = false;
  bool _hasExternal = false;
  Object _imageSources = Object();
  @override
  void didUpdateWidget(MailHtmlBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previous = oldWidget.mail;
    final current = widget.mail;
    if (identical(previous, current)) return;
    final sameMessage =
        previous.summary.id == current.summary.id &&
        previous.summary.accountId == current.summary.accountId;
    if (!sameMessage) _externalImages.value = false;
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
    final loading = _placeholder('正在加载图片…');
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
      label?.isNotEmpty == true ? '图片：$label' : '图片暂不可用',
    );
    final embedded = isMailDataImage(source);
    final external = isExternalMailImage(source);
    if (external && !_hasExternal) {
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
      label?.isNotEmpty == true ? '外部图片：$label' : '外部图片未加载',
    );
    return ValueListenableBuilder<bool>(
      valueListenable: _externalImages,
      builder: (_, allowed, _) => allowed ? display(true) : blocked,
    );
  }

  @override
  Widget build(BuildContext context) {
    final body = HtmlWidget(
      widget.mail.bodyHtml ?? '',
      rebuildTriggers: [_imageSources],
      factoryBuilder: _MailWidgetFactory.new,
      textStyle: const TextStyle(fontSize: 15, height: 1.5, color: ink),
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
                label: const Text('显示外部图片', style: TextStyle(fontSize: 12)),
              ),
            ),
          ClipRect(
            child: LayoutBuilder(
              builder: (context, constraints) =>
                  _MailReadingWidth(width: constraints.maxWidth, child: body),
            ),
          ),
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
