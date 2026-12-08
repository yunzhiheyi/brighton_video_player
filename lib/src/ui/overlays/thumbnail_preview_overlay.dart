import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../core/thumbnail_sprite_parser.dart';
import '../atoms/player_motion.dart';

typedef BrightonThumbnailImageBuilder =
    Widget Function(BuildContext context, BrightonThumbnailCue cue);

/// Floating seek-bar thumbnail preview overlay that tracks the user's scrub
/// position and renders the matching WebVTT sprite tile (with `#xywh` cropping)
/// and timestamp pill, clamped cleanly within the player bounds.
class BrightonSeekThumbnailOverlay extends StatelessWidget {
  const BrightonSeekThumbnailOverlay({
    super.key,
    required this.visible,
    required this.previewPosition,
    required this.duration,
    required this.track,
    this.previewSize = const Size(144, 81),
    this.bottomMargin = 62.0,
    this.horizontalPadding = 12.0,
    this.httpHeaders,
    this.thumbnailBuilder,
  });

  final bool visible;
  final Duration previewPosition;
  final Duration duration;
  final BrightonThumbnailTrack? track;
  final Size previewSize;
  final double bottomMargin;
  final double horizontalPadding;
  final Map<String, String>? httpHeaders;
  final BrightonThumbnailImageBuilder? thumbnailBuilder;

  @override
  Widget build(BuildContext context) {
    final activeTrack = track;
    final cue = activeTrack?.cueAt(previewPosition);
    final show = visible && cue != null;
    final totalMs = duration.inMilliseconds;
    final fraction = totalMs <= 0
        ? 0.0
        : (previewPosition.inMilliseconds / totalMs).clamp(0.0, 1.0);

    return IgnorePointer(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final maxWidth = constraints.maxWidth;
          final halfCard = previewSize.width / 2;
          final minLeft = horizontalPadding;
          final maxLeft = (maxWidth - previewSize.width - horizontalPadding)
              .clamp(minLeft, double.infinity);
          final left = (maxWidth * fraction - halfCard).clamp(minLeft, maxLeft);

          return Stack(
            fit: StackFit.expand,
            children: [
              Positioned(
                left: left,
                bottom: bottomMargin,
                child: AnimatedOpacity(
                  opacity: show ? 1.0 : 0.0,
                  duration: const Duration(milliseconds: 140),
                  curve: Curves.easeOutCubic,
                  child: AnimatedScale(
                    scale: show ? 1.0 : 0.94,
                    duration: const Duration(milliseconds: 140),
                    curve: Curves.easeOutCubic,
                    child: cue == null
                        ? const SizedBox.shrink()
                        : BrightonThumbnailPreviewCard(
                            cue: cue,
                            timestamp: previewPosition,
                            size: previewSize,
                            httpHeaders: httpHeaders,
                            thumbnailBuilder: thumbnailBuilder,
                          ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Framed thumbnail preview card with `#xywh` sprite-sheet cropping and a
/// tabular timestamp pill at the bottom edge.
class BrightonThumbnailPreviewCard extends StatelessWidget {
  const BrightonThumbnailPreviewCard({
    super.key,
    required this.cue,
    required this.timestamp,
    this.size = const Size(144, 81),
    this.httpHeaders,
    this.thumbnailBuilder,
  });

  final BrightonThumbnailCue cue;
  final Duration timestamp;
  final Size size;
  final Map<String, String>? httpHeaders;
  final BrightonThumbnailImageBuilder? thumbnailBuilder;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size.width,
      height: size.height,
      decoration: BoxDecoration(
        color: const Color(0xFF0E1118),
        borderRadius: BorderRadius.circular(10),
        boxShadow: const [
          BoxShadow(
            color: Color(0x88000000),
            blurRadius: 16,
            offset: Offset(0, 6),
          ),
        ],
      ),
      foregroundDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0x4DFFFFFF), width: 1.2),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (thumbnailBuilder != null)
              thumbnailBuilder!(context, cue)
            else
              _SpriteThumbnailImage(
                imageUri: cue.imageUri,
                cropRect: cue.cropRect,
                httpHeaders: httpHeaders,
              ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 4,
              child: Center(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: const Color(0xB8000000),
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    child: Text(
                      formatPlayerDuration(timestamp),
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SpriteThumbnailImage extends StatefulWidget {
  const _SpriteThumbnailImage({
    required this.imageUri,
    required this.cropRect,
    this.httpHeaders,
  });

  final Uri imageUri;
  final Rect? cropRect;
  final Map<String, String>? httpHeaders;

  @override
  State<_SpriteThumbnailImage> createState() => _SpriteThumbnailImageState();
}

class _SpriteThumbnailImageState extends State<_SpriteThumbnailImage> {
  ImageStream? _stream;
  ImageStreamListener? _listener;
  ImageInfo? _imageInfo;

  @override
  void initState() {
    super.initState();
    _resolveImage();
  }

  @override
  void didUpdateWidget(covariant _SpriteThumbnailImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageUri != widget.imageUri) {
      _resolveImage();
    }
  }

  void _resolveImage() {
    _detachStream();
    final provider = NetworkImage(
      widget.imageUri.toString(),
      headers: widget.httpHeaders,
    );
    final stream = provider.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener((info, _) {
      if (!mounted) return;
      final next = info.clone();
      final prev = _imageInfo;
      setState(() => _imageInfo = next);
      prev?.dispose();
    }, onError: (_, _) {});
    _stream = stream;
    _listener = listener;
    stream.addListener(listener);
  }

  void _detachStream() {
    if (_stream != null && _listener != null) {
      _stream!.removeListener(_listener!);
    }
    _stream = null;
    _listener = null;
  }

  @override
  void dispose() {
    _detachStream();
    _imageInfo?.dispose();
    _imageInfo = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final img = _imageInfo?.image;
    if (img == null) {
      return const ColoredBox(color: Color(0xFF141821));
    }
    final src =
        widget.cropRect ??
        Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble());
    return CustomPaint(
      painter: _SpriteCropPainter(image: img, src: src),
    );
  }
}

class _SpriteCropPainter extends CustomPainter {
  const _SpriteCropPainter({required this.image, required this.src});

  final ui.Image image;
  final Rect src;

  @override
  void paint(Canvas canvas, Size size) {
    final dst = Offset.zero & size;
    final paint = Paint()..filterQuality = FilterQuality.low;
    canvas.drawImageRect(image, src, dst, paint);
  }

  @override
  bool shouldRepaint(covariant _SpriteCropPainter oldDelegate) =>
      !identical(oldDelegate.image, image) || oldDelegate.src != src;
}
