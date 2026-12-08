import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../controller.dart';
import '../ui/atoms/player_actions.dart';

/// Reusable keyboard shortcut handler for desktop, web, and hardware-keyboard
/// mobile/tablet playback.
///
/// Supported keys:
/// - `Space`: toggle play / pause
/// - `ArrowLeft` / `ArrowRight`: seek backward / forward by [seekStep]
/// - `ArrowUp` / `ArrowDown`: adjust volume by ±10%
/// - `M`: toggle mute
/// - `F`: toggle fullscreen
/// - `Escape`: exit fullscreen
class PlayerKeyboardHandler extends StatelessWidget {
  const PlayerKeyboardHandler({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.enabled,
    required this.isLocked,
    required this.child,
    this.seekStep = const Duration(seconds: 10),
    this.onShowControls,
  });

  final BrightonVideoController controller;
  final FocusNode focusNode;
  final bool enabled;
  final bool isLocked;
  final Duration seekStep;
  final VoidCallback? onShowControls;
  final Widget child;

  void _runIfUnlocked(VoidCallback action) {
    if (!enabled || isLocked || controller.hasError) return;
    action();
    onShowControls?.call();
  }

  @override
  Widget build(BuildContext context) {
    if (!enabled) return child;
    return Focus(
      focusNode: focusNode,
      child: CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{
          const SingleActivator(LogicalKeyboardKey.space): () => _runIfUnlocked(
            () => unawaited(BrightonPlayerActions.togglePlayPause(controller)),
          ),
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
              _runIfUnlocked(
                () => unawaited(
                  BrightonPlayerActions.seekRelative(controller, -seekStep),
                ),
              ),
          const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
              _runIfUnlocked(
                () => unawaited(
                  BrightonPlayerActions.seekRelative(controller, seekStep),
                ),
              ),
          const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
              _runIfUnlocked(
                () => unawaited(controller.setVolume(controller.volume + 0.1)),
              ),
          const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
              _runIfUnlocked(
                () => unawaited(controller.setVolume(controller.volume - 0.1)),
              ),
          const SingleActivator(LogicalKeyboardKey.keyM): () =>
              _runIfUnlocked(() => unawaited(controller.toggleMute())),
          const SingleActivator(LogicalKeyboardKey.keyF): () =>
              _runIfUnlocked(controller.toggleFullscreen),
          const SingleActivator(LogicalKeyboardKey.escape): () {
            if (controller.isFullscreen) {
              controller.exitFullscreen();
            }
          },
        },
        child: child,
      ),
    );
  }
}
