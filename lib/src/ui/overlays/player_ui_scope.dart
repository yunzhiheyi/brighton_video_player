import 'package:flutter/widgets.dart';

/// Ambient player UI state published by [BrightonVideoPlayer] so pluggable
/// overlays (such as [BrightonSubtitleOverlay]) can adapt cleanly to control
/// bar visibility and fullscreen transitions without tight coupling.
class BrightonPlayerUiScope extends InheritedWidget {
  const BrightonPlayerUiScope({
    super.key,
    required this.controlsVisible,
    required this.isFullscreen,
    this.bottomBarInset = 0.0,
    required super.child,
  });

  /// Whether the player chrome (top/bottom control bars) is currently visible.
  final bool controlsVisible;

  /// Whether the player is currently displayed in its fullscreen route.
  final bool isFullscreen;

  /// Approximate vertical height occupied by the visible bottom control bar.
  final double bottomBarInset;

  static BrightonPlayerUiScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BrightonPlayerUiScope>();

  @override
  bool updateShouldNotify(BrightonPlayerUiScope oldWidget) =>
      controlsVisible != oldWidget.controlsVisible ||
      isFullscreen != oldWidget.isFullscreen ||
      bottomBarInset != oldWidget.bottomBarInset;
}
