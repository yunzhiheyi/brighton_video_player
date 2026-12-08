import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../controller.dart';
import '../ui/atoms/player_actions.dart';
import '../ui/overlays/gesture_hud.dart';
import 'player_keyboard_handler.dart';

/// Fine-grained gesture and shortcut configuration for [PlayerGestureLayer].
class BrightonGestureConfig {
  const BrightonGestureConfig({
    this.enabled = true,
    this.enableHorizontalSeek = true,
    this.enableBrightnessSwipe = true,
    this.enableVolumeSwipe = true,
    this.verticalGesturesFullscreenOnly = false,
    this.enableLongPressSpeed = true,
    this.enableDoubleTapSeek = true,
    this.enableKeyboardShortcuts = true,
    this.longPressSpeed = 2.0,
    this.doubleTapSeekStep = const Duration(seconds: 10),
    this.initialBrightness = 1.0,
    this.onBrightnessChanged,
    this.edgeGuardPx = 16.0,
  });

  final bool enabled;
  final bool enableHorizontalSeek;
  final bool enableBrightnessSwipe;
  final bool enableVolumeSwipe;

  /// When true, vertical brightness/volume swipes are disabled while inline
  /// so vertical scrolling in detail pages is never intercepted.
  final bool verticalGesturesFullscreenOnly;
  final bool enableLongPressSpeed;
  final bool enableDoubleTapSeek;
  final bool enableKeyboardShortcuts;
  final double longPressSpeed;
  final Duration doubleTapSeekStep;
  final double initialBrightness;
  final ValueChanged<double>? onBrightnessChanged;
  final double edgeGuardPx;

  bool get anyVerticalEnabled =>
      enabled && (enableBrightnessSwipe || enableVolumeSwipe);

  bool get horizontalEnabled => enabled && enableHorizontalSeek;

  bool get longPressEnabled =>
      enabled && enableLongPressSpeed && longPressSpeed > 0;
}

/// Reusable gesture & keyboard interaction layer that handles tap, 3-zone
/// double-tap (rewind / play-pause / forward), horizontal seek, left/right
/// vertical brightness/volume swipes, long-press speed boost, and keyboard
/// shortcuts.
class PlayerGestureLayer extends StatefulWidget {
  const PlayerGestureLayer({
    super.key,
    required this.controller,
    required this.config,
    required this.isLocked,
    required this.onTap,
    required this.onDoubleTap,
    required this.onSeekPreviewStart,
    required this.onSeekPreviewUpdate,
    required this.onSeekCommit,
    required this.onSeekCancel,
    required this.child,
  });

  final BrightonVideoController controller;
  final BrightonGestureConfig config;
  final bool isLocked;
  final VoidCallback onTap;
  final VoidCallback onDoubleTap;
  final ValueChanged<Duration> onSeekPreviewStart;
  final ValueChanged<Duration> onSeekPreviewUpdate;
  final ValueChanged<Duration> onSeekCommit;
  final VoidCallback onSeekCancel;
  final Widget child;

  @override
  State<PlayerGestureLayer> createState() => _PlayerGestureLayerState();
}

class _PlayerGestureLayerState extends State<PlayerGestureLayer> {
  final FocusNode _focusNode = FocusNode(debugLabel: 'BrightonVideoPlayer');
  Timer? _hudHideTimer;
  Timer? _doubleTapHideTimer;
  PlayerGestureKind? _activeGesture;
  PlayerGestureKind _hudKind = PlayerGestureKind.seek;
  bool _hudVisible = false;
  Duration _seekStart = Duration.zero;
  Duration _seekPreview = Duration.zero;
  Duration _seekDelta = Duration.zero;
  double _brightness = 1.0;
  bool _brightnessManuallyAdjusted = false;
  double? _horizontalDragDownX;
  double _dragStartLevel = 1.0;
  double _dragAccum = 0.0;
  bool _longPressBoosting = false;
  double? _speedBeforeBoost;

  Offset? _lastDoubleTapLocal;
  bool _doubleTapRippleVisible = false;
  bool _doubleTapForward = true;
  int _doubleTapPulseId = 0;

  @override
  void initState() {
    super.initState();
    _brightness = widget.config.initialBrightness.clamp(0.0, 1.0).toDouble();
  }

  @override
  void didUpdateWidget(covariant PlayerGestureLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller) &&
        _longPressBoosting) {
      final restore = _speedBeforeBoost ?? 1.0;
      _longPressBoosting = false;
      _speedBeforeBoost = null;
      if (!oldWidget.controller.isDisposed) {
        unawaited(oldWidget.controller.setPlaybackSpeed(restore));
      }
    }
    if (!_brightnessManuallyAdjusted &&
        oldWidget.config.initialBrightness != widget.config.initialBrightness) {
      _brightness = widget.config.initialBrightness.clamp(0.0, 1.0).toDouble();
    }
  }

  bool get _canRun =>
      widget.config.enabled && !widget.controller.hasError && !widget.isLocked;

  bool get _isDesktopPlatform => switch (defaultTargetPlatform) {
    TargetPlatform.macOS ||
    TargetPlatform.windows ||
    TargetPlatform.linux => true,
    _ => false,
  };

  void _requestFocus() {
    // Only steal focus automatically on desktop platforms so tapping an inline
    // video on mobile does not dismiss comment/input keyboards unexpectedly.
    if (widget.config.enableKeyboardShortcuts &&
        _isDesktopPlatform &&
        !_focusNode.hasFocus) {
      _focusNode.requestFocus();
    }
  }

  void _scheduleHudHide() {
    _hudHideTimer?.cancel();
    _hudHideTimer = Timer(const Duration(milliseconds: 420), () {
      if (mounted && _activeGesture == null) {
        setState(() => _hudVisible = false);
      }
    });
  }

  void _handleDoubleTap(double width) {
    _requestFocus();
    if (widget.controller.hasError || widget.isLocked) return;
    final pos = _lastDoubleTapLocal;
    final canZoneSeek =
        widget.config.enabled &&
        widget.config.enableDoubleTapSeek &&
        pos != null &&
        width > 0 &&
        widget.controller.isInitialized &&
        widget.controller.duration > Duration.zero;
    if (canZoneSeek) {
      final ratio = pos.dx / width;
      if (ratio < 0.30 || ratio > 0.70) {
        final forward = ratio > 0.70;
        final delta = forward
            ? widget.config.doubleTapSeekStep
            : -widget.config.doubleTapSeekStep;
        unawaited(HapticFeedback.selectionClick());
        unawaited(BrightonPlayerActions.seekRelative(widget.controller, delta));
        _doubleTapHideTimer?.cancel();
        setState(() {
          _doubleTapForward = forward;
          _doubleTapRippleVisible = true;
          _doubleTapPulseId++;
        });
        _doubleTapHideTimer = Timer(const Duration(milliseconds: 460), () {
          if (mounted) setState(() => _doubleTapRippleVisible = false);
        });
        return;
      }
    }
    widget.onDoubleTap();
  }

  void _onHorizontalDragStart(DragStartDetails details, double width) {
    final controller = widget.controller;
    if (!_canRun ||
        !widget.config.enableHorizontalSeek ||
        !controller.isInitialized ||
        controller.duration <= Duration.zero) {
      return;
    }
    final dx = _horizontalDragDownX ?? details.localPosition.dx;
    _horizontalDragDownX = null;
    final guard = widget.config.edgeGuardPx;
    if (width > guard * 2 && (dx < guard || dx > width - guard)) return;
    _hudHideTimer?.cancel();
    final start = controller.position;
    setState(() {
      _activeGesture = PlayerGestureKind.seek;
      _hudKind = PlayerGestureKind.seek;
      _hudVisible = true;
      _seekStart = start;
      _seekPreview = start;
      _seekDelta = Duration.zero;
      _dragAccum = 0.0;
    });
    widget.onSeekPreviewStart(start);
  }

  void _onHorizontalDragUpdate(DragUpdateDetails details, double width) {
    if (_activeGesture != PlayerGestureKind.seek || width <= 0) return;
    final totalMs = widget.controller.duration.inMilliseconds;
    if (totalMs <= 0) return;
    _dragAccum += details.delta.dx;
    final maxSwipeMs = totalMs < 90000 ? totalMs : 90000;
    final deltaMs = ((_dragAccum / width) * maxSwipeMs).round();
    final targetMs = (_seekStart.inMilliseconds + deltaMs).clamp(0, totalMs);
    final target = Duration(milliseconds: targetMs);
    setState(() {
      _seekPreview = target;
      _seekDelta = target - _seekStart;
    });
    widget.onSeekPreviewUpdate(target);
  }

  void _onHorizontalDragEnd() {
    _horizontalDragDownX = null;
    if (_activeGesture != PlayerGestureKind.seek) return;
    final target = _seekPreview;
    _activeGesture = null;
    _scheduleHudHide();
    widget.onSeekCommit(target);
  }

  void _onHorizontalDragCancel() {
    _horizontalDragDownX = null;
    if (_activeGesture != PlayerGestureKind.seek) return;
    _activeGesture = null;
    _scheduleHudHide();
    widget.onSeekCancel();
  }

  void _onVerticalDragStart(DragStartDetails details, Size size) {
    if (!_canRun || size.width <= 0 || size.height <= 0) return;
    if (widget.config.verticalGesturesFullscreenOnly &&
        !widget.controller.isFullscreen) {
      return;
    }
    final dy = details.localPosition.dy;
    final guard = widget.config.edgeGuardPx;
    if (dy < guard || dy > size.height - guard) return;
    final isLeft = details.localPosition.dx < size.width * 0.5;
    if (isLeft && !widget.config.enableBrightnessSwipe) return;
    if (!isLeft && !widget.config.enableVolumeSwipe) return;
    final kind = isLeft
        ? PlayerGestureKind.brightness
        : PlayerGestureKind.volume;
    _hudHideTimer?.cancel();
    setState(() {
      _activeGesture = kind;
      _hudKind = kind;
      _hudVisible = true;
      _dragAccum = 0.0;
      _dragStartLevel = isLeft ? _brightness : widget.controller.volume;
    });
  }

  void _onVerticalDragUpdate(DragUpdateDetails details, double height) {
    final kind = _activeGesture;
    if ((kind != PlayerGestureKind.brightness &&
            kind != PlayerGestureKind.volume) ||
        height <= 0) {
      return;
    }
    _dragAccum -= details.delta.dy;
    final next = (_dragStartLevel + (_dragAccum / (height * 0.72)))
        .clamp(0.0, 1.0)
        .toDouble();
    if (kind == PlayerGestureKind.brightness) {
      _brightnessManuallyAdjusted = true;
      if (_brightness != next) {
        setState(() => _brightness = next);
        widget.config.onBrightnessChanged?.call(next);
      }
    } else {
      unawaited(widget.controller.setVolume(next));
    }
  }

  void _onVerticalDragEnd() {
    if (_activeGesture != PlayerGestureKind.brightness &&
        _activeGesture != PlayerGestureKind.volume) {
      return;
    }
    _activeGesture = null;
    _scheduleHudHide();
  }

  void _onLongPressStart(LongPressStartDetails details) {
    final controller = widget.controller;
    if (!_canRun ||
        !widget.config.longPressEnabled ||
        !controller.isInitialized ||
        !controller.isPlayRequested ||
        controller.isCompleted) {
      return;
    }
    _speedBeforeBoost = controller.playbackSpeed;
    unawaited(HapticFeedback.lightImpact());
    setState(() => _longPressBoosting = true);
    unawaited(controller.setPlaybackSpeed(widget.config.longPressSpeed));
  }

  void _endLongPressBoost() {
    if (!_longPressBoosting) return;
    final restore = _speedBeforeBoost ?? 1.0;
    _speedBeforeBoost = null;
    if (mounted) {
      setState(() => _longPressBoosting = false);
    } else {
      _longPressBoosting = false;
    }
    if (!widget.controller.isDisposed) {
      unawaited(widget.controller.setPlaybackSpeed(restore));
    }
  }

  @override
  void dispose() {
    if (_longPressBoosting && !widget.controller.isDisposed) {
      final restore = _speedBeforeBoost ?? 1.0;
      unawaited(widget.controller.setPlaybackSpeed(restore));
    }
    _longPressBoosting = false;
    _speedBeforeBoost = null;
    _hudHideTimer?.cancel();
    _doubleTapHideTimer?.cancel();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final config = widget.config;
    final dimOpacity = config.onBrightnessChanged == null
        ? ((1.0 - _brightness) * 0.72).clamp(0.0, 0.72)
        : 0.0;

    return PlayerKeyboardHandler(
      controller: controller,
      focusNode: _focusNode,
      enabled: config.enableKeyboardShortcuts,
      isLocked: widget.isLocked,
      seekStep: config.doubleTapSeekStep,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final size = Size(constraints.maxWidth, constraints.maxHeight);
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: controller.hasError
                ? null
                : () {
                    _requestFocus();
                    widget.onTap();
                  },
            onDoubleTapDown: (d) => _lastDoubleTapLocal = d.localPosition,
            onDoubleTap: controller.hasError
                ? null
                : () => _handleDoubleTap(size.width),
            onLongPressStart: config.longPressEnabled
                ? _onLongPressStart
                : null,
            onLongPressEnd: config.longPressEnabled
                ? (_) => _endLongPressBoost()
                : null,
            onLongPressCancel: config.longPressEnabled
                ? _endLongPressBoost
                : null,
            onHorizontalDragDown: config.horizontalEnabled && _canRun
                ? (d) => _horizontalDragDownX = d.localPosition.dx
                : null,
            onHorizontalDragStart: config.horizontalEnabled && _canRun
                ? (d) => _onHorizontalDragStart(d, size.width)
                : null,
            onHorizontalDragUpdate: config.horizontalEnabled && _canRun
                ? (d) => _onHorizontalDragUpdate(d, size.width)
                : null,
            onHorizontalDragEnd: config.horizontalEnabled && _canRun
                ? (_) => _onHorizontalDragEnd()
                : null,
            onHorizontalDragCancel: config.horizontalEnabled && _canRun
                ? _onHorizontalDragCancel
                : null,
            onVerticalDragStart: config.anyVerticalEnabled && _canRun
                ? (d) => _onVerticalDragStart(d, size)
                : null,
            onVerticalDragUpdate: config.anyVerticalEnabled && _canRun
                ? (d) => _onVerticalDragUpdate(d, size.height)
                : null,
            onVerticalDragEnd: config.anyVerticalEnabled && _canRun
                ? (_) => _onVerticalDragEnd()
                : null,
            onVerticalDragCancel: config.anyVerticalEnabled && _canRun
                ? _onVerticalDragEnd
                : null,
            child: Stack(
              fit: StackFit.expand,
              children: [
                widget.child,
                if (dimOpacity > 0.001)
                  IgnorePointer(
                    child: ColoredBox(
                      color: Colors.black.withValues(alpha: dimOpacity),
                    ),
                  ),
                if (config.enabled && !controller.hasError) ...[
                  DoubleTapSeekRipple(
                    visible: _doubleTapRippleVisible,
                    forward: _doubleTapForward,
                    pulseId: _doubleTapPulseId,
                  ),
                  AnimatedBuilder(
                    animation: controller.presentation,
                    builder: (context, _) => PlayerGestureHud(
                      visible: _hudVisible,
                      kind: _hudKind,
                      seekPosition: _seekPreview,
                      seekDelta: _seekDelta,
                      duration: controller.duration,
                      level: _hudKind == PlayerGestureKind.brightness
                          ? _brightness
                          : controller.volume,
                    ),
                  ),
                  LongPressSpeedPill(
                    visible: _longPressBoosting,
                    speed: config.longPressSpeed,
                    topInset:
                        (controller.isFullscreen
                            ? MediaQuery.viewPaddingOf(context).top
                            : 0.0) +
                        12.0,
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}
