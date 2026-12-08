import 'package:flutter/widgets.dart';

/// Fits native video without changing its texture identity or attachment ack.
class BrightonFeedVideoLayout extends StatelessWidget {
  const BrightonFeedVideoLayout({
    super.key,
    required this.aspectRatio,
    required this.child,
    this.fit = BoxFit.contain,
  });
  final double aspectRatio;
  final Widget child;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) {
    // Reject corrupt dimensions as well as NaN/Infinity. Extreme dimensions
    // cannot represent useful video and can overflow fitted-layout arithmetic.
    final ratio =
        aspectRatio.isFinite && aspectRatio >= .01 && aspectRatio <= 100
        ? aspectRatio
        : 16 / 9;
    return LayoutBuilder(
      builder: (context, constraints) {
        if (!constraints.hasBoundedWidth || !constraints.hasBoundedHeight) {
          return Center(
            child: AspectRatio(aspectRatio: ratio, child: child),
          );
        }
        return ClipRect(
          child: SizedBox.expand(
            child: FittedBox(
              fit: fit,
              child: SizedBox(width: ratio * 720, height: 720, child: child),
            ),
          ),
        );
      },
    );
  }
}
