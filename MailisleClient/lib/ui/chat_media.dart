import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app_state.dart';
import '../mail_media.dart';
import '../models.dart';
import 'attachment_preview.dart';
import 'theme.dart';

class MailImageView extends StatefulWidget {
  const MailImageView({
    super.key,
    required this.session,
    required this.image,
    this.allowExternal = false,
    this.thumbnail = true,
    this.onLoadExternal,
  });
  final MailMediaSession session;
  final MailImageAsset image;
  final bool allowExternal, thumbnail;
  final VoidCallback? onLoadExternal;
  @override
  State<MailImageView> createState() => _MailImageViewState();
}

class _MailImageViewState extends State<MailImageView> {
  Future<Uint8List>? _bytes;
  Uint8List? _initialBytes;
  Completer<void>? _imageLifetime;
  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(MailImageView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session ||
        !identical(oldWidget.image, widget.image) ||
        oldWidget.allowExternal != widget.allowExternal ||
        oldWidget.thumbnail != widget.thumbnail) {
      _load();
    }
  }

  void _load({bool retry = false}) {
    final previous = _imageLifetime;
    final image = widget.image;
    final session = widget.session;
    final allowExternal = widget.allowExternal;
    final lifetime = _imageLifetime = image.external && !allowExternal
        ? null
        : Completer<void>();
    _bytes = lifetime == null
        ? null
        : widget.thumbnail && !retry
        ? session.thumbnail(
            image,
            allowExternal: allowExternal,
            lifetime: lifetime,
          )
        : session.image(
            image,
            allowExternal: allowExternal,
            until: lifetime.future,
          );
    _bytes?.ignore();
    _initialBytes = lifetime == null
        ? null
        : session.cachedImagePreview(image, allowExternal: allowExternal);
    previous?.complete();
  }

  @override
  void dispose() {
    _imageLifetime?.complete();
    super.dispose();
  }

  Widget _label(String message, {VoidCallback? action}) => Center(
    child: TextButton.icon(
      onPressed: action,
      icon: const Icon(Icons.image_outlined, size: 22),
      label: Text(
        message,
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 12),
      ),
    ),
  );
  @override
  Widget build(BuildContext context) {
    if (_bytes == null) {
      return _label(
        widget.image.label.isEmpty
            ? trLocale('点击加载图片', 'Tap to load image')
            : trLocale('外部图片：${widget.image.label}', 'External image: ${widget.image.label}'),
        action: widget.onLoadExternal,
      );
    }
    return FutureBuilder<Uint8List>(
      key: ObjectKey(_bytes),
      future: _bytes,
      initialData: _initialBytes,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return _label(
            trLocale('图片加载失败，点击重试', 'Image failed to load. Tap to retry'),
            action: () => setState(() => _load(retry: true)),
          );
        }
        if (!snapshot.hasData) {
          return const Center(
            child: SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          );
        }
        return InkWell(
          onTap: () => showAttachmentPreview(
            context,
            widget.session,
            image: widget.image,
            allowExternal: widget.allowExternal,
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final density = MediaQuery.devicePixelRatioOf(context);
              int decodeSize(double size) => !widget.thumbnail
                  ? 3200
                  : size.isFinite
                  ? (size * density).ceil().clamp(1, 480)
                  : 480;
              return Image(
                image: ResizeImage(
                  MemoryImage(snapshot.requireData),
                  width: decodeSize(constraints.maxWidth),
                  height: decodeSize(constraints.maxHeight),
                  policy: ResizeImagePolicy.fit,
                ),
                fit: BoxFit.contain,
                errorBuilder: (_, error, stack) => _label(
                  trLocale('无法显示图片，点击查看文件', 'Unable to display image. Tap to view file'),
                  action: () => showAttachmentPreview(
                    context,
                    widget.session,
                    image: widget.image,
                    allowExternal: widget.allowExternal,
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }
}

class ChatMailMedia extends StatefulWidget {
  const ChatMailMedia({super.key, required this.mail, this.session});
  final MailDetail mail;
  final MailMediaSession? session;
  @override
  State<ChatMailMedia> createState() => _ChatMailMediaState();
}

typedef _ChatMediaCatalog = ({
  List<MailImageAsset> images,
  List<MailImageAsset> embedded,
  List<({MailAttachment file, AttachmentKind kind})> files,
});
final _catalogs = Expando<_ChatMediaCatalog>();

class _ChatMailMediaState extends State<ChatMailMedia> {
  static const _initialThumbnailCount = 6;

  MailMediaSession? _session;
  bool _external = true, _more = false;
  MailMediaSession get session => _session ??=
      widget.session ?? context.read<AppState>().mediaSession(widget.mail);

  @override
  void didUpdateWidget(ChatMailMedia oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.mail, widget.mail) &&
        identical(oldWidget.session, widget.session)) {
      return;
    }
    final catalog = _catalogs[oldWidget.mail];
    if (catalog != null && reuseMailImages(widget.mail, from: oldWidget.mail)) {
      _catalogs[widget.mail] ??= catalog;
    }
    final previous = _session;
    _session = null;
    if (previous != null &&
        oldWidget.session == null &&
        widget.session == null) {
      _session = context.read<AppState>().mediaSession(
        widget.mail,
        previousMail: oldWidget.mail,
      );
      if (identical(previous, _session)) return;
    }
    _external = true;
    final oldSummary = oldWidget.mail.summary;
    final summary = widget.mail.summary;
    if (oldSummary.id != summary.id || oldSummary.accountId != summary.accountId) {
      _more = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final mail = widget.mail;
    final (:images, :embedded, :files) = _catalogs[mail] ??= _catalog(mail);
    if (images.isEmpty && files.isEmpty) return const SizedBox.shrink();
    final external = images.length - embedded.length;
    final available = _external ? images : embedded;
    final visible = _more || available.length <= _initialThumbnailCount
        ? available
        : {
            ...available.take(_initialThumbnailCount),
            // External images can precede attachments already on screen.
            if (_external) ...embedded.take(_initialThumbnailCount),
          };
    final remaining = available.length - visible.length;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (external > 0 && !_external)
            TextButton.icon(
              onPressed: () => setState(() => _external = true),
              icon: const Icon(Icons.image_outlined, size: 18),
              label: Text(
                trLocale('加载 $external 张外部图片', 'Load $external external image(s)'),
              ),
            ),
          if (visible.isNotEmpty)
            LayoutBuilder(
              builder: (context, constraints) {
                final width = (visible.length == 1 ? 240.0 : 160.0).clamp(
                  0.0,
                  constraints.maxWidth,
                );
                return Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: visible
                      .map(
                        (image) => Container(
                          key: ValueKey(image.key),
                          width: width,
                          height: 160,
                          clipBehavior: Clip.antiAlias,
                          decoration: BoxDecoration(
                            color: chipBg(context),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: MailImageView(
                            session: session,
                            image: image,
                            allowExternal: _external && image.external,
                          ),
                        ),
                      )
                      .toList(),
                );
              },
            ),
          if (remaining > 0)
            TextButton(
              onPressed: () => setState(() => _more = true),
              child: Text(
                trLocale('显示其余 $remaining 张图片', 'Show $remaining more image(s)'),
              ),
            ),
          for (final (:file, :kind) in files)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () =>
                      showAttachmentPreview(context, session, attachment: file),
                  child: Container(
                    constraints: const BoxConstraints(maxWidth: 340),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      border: Border.all(color: line),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          kind == AttachmentKind.pdf
                              ? Icons.picture_as_pdf_outlined
                              : Icons.description_outlined,
                          color: accent,
                          size: 28,
                        ),
                        const SizedBox(width: 10),
                        Flexible(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                file.name,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                trLocale(
                                  '${attachmentSize(file.size)} · 点击查看',
                                  '${attachmentSize(file.size)} · Tap to view',
                                ),
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: muted,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        const Icon(Icons.chevron_right, size: 18, color: muted),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  static _ChatMediaCatalog _catalog(MailDetail mail) {
    final images = mailImages(mail);
    final imageParts = {for (final image in images) image.attachment?.part};
    final files = <({MailAttachment file, AttachmentKind kind})>[];
    for (final file in mail.attachments) {
      if (imageParts.contains(file.part)) continue;
      final kind = attachmentKind(file);
      if (file.inline && kind == AttachmentKind.image) continue;
      files.add((file: file, kind: kind));
    }
    return (
      images: images,
      embedded: images.where((image) => !image.external).toList(),
      files: files,
    );
  }
}
