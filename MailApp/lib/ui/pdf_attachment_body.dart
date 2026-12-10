import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';

import 'chat_link_text.dart';

Future<void> preparePdfAttachment() => pdfrxFlutterInitialize();

class PdfAttachmentBody extends StatefulWidget {
  const PdfAttachmentBody({
    super.key,
    required this.bytes,
    required this.sourceName,
    required this.onUnavailable,
  });

  final Uint8List bytes;
  final String sourceName;
  final Widget Function() onUnavailable;

  @override
  State<PdfAttachmentBody> createState() => _PdfAttachmentBodyState();
}

class _PdfAttachmentBodyState extends State<PdfAttachmentBody> {
  final _controller = PdfViewerController();

  @override
  Widget build(BuildContext context) => PdfViewer.data(
    widget.bytes,
    sourceName: widget.sourceName,
    controller: _controller,
    params: PdfViewerParams(
      loadingBannerBuilder: (_, _, _) =>
          const Center(child: CircularProgressIndicator()),
      errorBannerBuilder: (_, _, _, _) => widget.onUnavailable(),
      linkHandlerParams: PdfLinkHandlerParams(
        onLinkTap: (link) {
          if (link.url != null) {
            unawaited(openMailLink(context, link.url!));
          } else if (link.dest != null) {
            unawaited(_controller.goToDest(link.dest!));
          }
        },
      ),
    ),
  );
}
