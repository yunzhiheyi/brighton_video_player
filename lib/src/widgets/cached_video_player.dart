import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import '../controller.dart';
import '../core/thumbnail_sprite_parser.dart';
import '../interaction/player_gesture_layer.dart';
import '../interaction/system_bridge.dart';
import '../interaction/system_ui_coordinator.dart';
import '../ui/overlays/player_ui_scope.dart';
import '../ui/overlays/thumbnail_preview_overlay.dart';
import '../ui/skins/modern_skin.dart';
import '../ui/skins/ui_delegate.dart';

class BrightonVideoPlayer extends StatefulWidget {
  const BrightonVideoPlayer({
    super.key,
    required this.controller,
    this.uiDelegate,
    this.autoRotate = false,
    this.posterUrl,
    this.fit = BoxFit.contain,
    this.showDebugInfo = false,
    this.enableGestures = true,
    this.longPressSpeed = 2.0,
    this.initialBrightness = 1.0,
    this.onBrightnessChanged,
    this.gestureConfig,
    this.systemBridge,
    this.overlays = const [],
    this.thumbnailTrack,
    this.fullscreenOrientations = const [
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ],
    this.restoreOrientations,
    this.restoreSystemUiMode = SystemUiMode.edgeToEdge,
  });

  final BrightonVideoController controller;
  final BrightonVideoUiDelegate? uiDelegate;

  /// Kept until playback progress is observed. This is a progress heuristic,
  /// not native decoded, submitted or visible-frame evidence.
  final String? posterUrl;
  final bool autoRotate;
  final BoxFit fit;
  final bool showDebugInfo;

  /// Enables horizontal swipe-to-seek, left-side vertical brightness swipe,
  /// right-side vertical volume swipe, and long-press speed boost.
  final bool enableGestures;

  /// Temporary playback speed applied while long-pressing the video surface.
  final double longPressSpeed;

  /// Initial relative brightness in `[0.0, 1.0]` used by the left-side swipe.
  final double initialBrightness;

  /// Optional hook for applying brightness to the OS screen. When null, a
  /// smooth dimming overlay is applied.
  final ValueChanged<double>? onBrightnessChanged;

  /// Optional fine-grained gesture configuration. When provided, overrides
  /// [enableGestures], [longPressSpeed], [initialBrightness], and
  /// [onBrightnessChanged].
  final BrightonGestureConfig? gestureConfig;

  /// Optional host bridge for OS screen brightness, PiP, wake-lock, and audio
  /// focus. Keeps the core package free of third-party plugin dependencies.
  final BrightonSystemBridge? systemBridge;

  /// Optional pluggable overlays (e.g. network status, subtitles, danmaku,
  /// watermarks) mounted above the video surface and below controls.
  final List<Widget> overlays;

  /// Optional WebVTT sprite thumbnail track rendered automatically above the
  /// seek bar while the user drags horizontally or scrubs.
  final BrightonThumbnailTrack? thumbnailTrack;

  /// The host's orientations to restore after rotation or fullscreen.
  /// Null preserves the host's orientation policy and disables player rotation.
  final List<DeviceOrientation>? restoreOrientations;

  /// Orientations allowed for fullscreen output. Can preserve portrait layouts.
  final List<DeviceOrientation> fullscreenOrientations;

  /// System UI mode restored when exiting fullscreen.
  final SystemUiMode restoreSystemUiMode;

  @override
  State<BrightonVideoPlayer> createState() => _BrightonVideoPlayerState();
}

class _BrightonVideoPlayerState extends State<BrightonVideoPlayer>
    with WidgetsBindingObserver {
  Route<void>? _fullscreenRoute;
  NavigatorState? _fullscreenNavigator;
  final _systemUi = SystemUiCoordinator();
  final ValueNotifier<int> _fullscreenRevision = ValueNotifier<int>(0);
  StreamSubscription<bool>? _pipSubscription;
  bool _inPictureInPicture = false;
  int _controllerGeneration = 0;
  bool _bridgePlaying = false;
  double? _lastBridgeVolume;
  double? _bridgeBrightness;
  bool _didAdjustBridgeBrightness = false;

  Future<void> _loadBridgeBrightness() async {
    final bridge = widget.systemBridge;
    if (bridge == null) return;
    try {
      final value = await bridge.getScreenBrightness();
      if (value != null && mounted && !_didAdjustBridgeBrightness) {
        setState(() {
          _bridgeBrightness = value.clamp(0.0, 1.0).toDouble();
        });
      }
    } catch (_) {}
  }

  BrightonGestureConfig get _effectiveGestureConfig {
    final bridge = widget.systemBridge;
    final fallbackBrightnessHandler =
        widget.onBrightnessChanged ??
        (bridge == null
            ? null
            : (double v) {
                _didAdjustBridgeBrightness = true;
                unawaited(bridge.setScreenBrightness(v));
              });
    final custom = widget.gestureConfig;
    if (custom != null) return custom;
    return BrightonGestureConfig(
      enabled: widget.enableGestures,
      longPressSpeed: widget.longPressSpeed,
      initialBrightness: _bridgeBrightness ?? widget.initialBrightness,
      onBrightnessChanged: fallbackBrightnessHandler,
    );
  }

  void _syncSystemBridge() {
    final bridge = widget.systemBridge;
    if (bridge == null) return;
    if (!widget.controller.isDisposed) {
      final volume = widget.controller.volume;
      if (_lastBridgeVolume != volume) {
        _lastBridgeVolume = volume;
        unawaited(bridge.setSystemVolume(volume));
      }
    }
    final active = !widget.controller.isDisposed && widget.controller.isPlaying;
    if (active == _bridgePlaying) return;
    _bridgePlaying = active;
    unawaited(bridge.setKeepScreenOn(active));
    if (active) {
      unawaited(bridge.requestAudioFocus());
    } else {
      unawaited(bridge.abandonAudioFocus());
    }
  }

  void _bindPipStream() {
    unawaited(_pipSubscription?.cancel());
    _pipSubscription = widget.systemBridge?.onPictureInPictureModeChanged
        ?.listen((inPip) {
          if (!mounted || _inPictureInPicture == inPip) return;
          setState(() => _inPictureInPicture = inPip);
          _fullscreenRevision.value++;
        });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _lastBridgeVolume = widget.controller.isDisposed
        ? null
        : widget.controller.volume;
    widget.controller.addListener(_syncFullscreen);
    widget.controller.addListener(_syncSystemBridge);
    _bindPipStream();
    unawaited(_loadBridgeBrightness());
    unawaited(_initialize());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _syncFullscreen();
        _syncSystemBridge();
      }
    });
  }

  @override
  void didUpdateWidget(covariant BrightonVideoPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_fullscreenRoute != null &&
        identical(oldWidget.controller, widget.controller)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _fullscreenRoute != null) {
          _fullscreenRevision.value++;
        }
      });
    }
    final bridgeChanged = !identical(
      oldWidget.systemBridge,
      widget.systemBridge,
    );
    if (bridgeChanged) {
      _bindPipStream();
      if (_bridgePlaying && oldWidget.systemBridge != null) {
        _bridgePlaying = false;
        unawaited(oldWidget.systemBridge!.setKeepScreenOn(false));
        unawaited(oldWidget.systemBridge!.abandonAudioFocus());
      }
      if (_didAdjustBridgeBrightness && oldWidget.systemBridge != null) {
        unawaited(oldWidget.systemBridge!.resetScreenBrightness());
      }
      _didAdjustBridgeBrightness = false;
      _bridgeBrightness = null;
      _lastBridgeVolume = widget.controller.isDisposed
          ? null
          : widget.controller.volume;
      unawaited(_loadBridgeBrightness());
    }
    if (identical(oldWidget.controller, widget.controller)) {
      if (bridgeChanged) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _syncSystemBridge();
        });
      }
      return;
    }
    ++_controllerGeneration;
    oldWidget.controller.removeListener(_syncFullscreen);
    oldWidget.controller.removeListener(_syncSystemBridge);
    _lastBridgeVolume = widget.controller.isDisposed
        ? null
        : widget.controller.volume;
    _removeFullscreenRoute();
    _clearFullscreenAfterFrame(oldWidget.controller);
    if (_systemUi.didOverride) _queueSystemUi(fullscreen: false);
    widget.controller.addListener(_syncFullscreen);
    widget.controller.addListener(_syncSystemBridge);
    unawaited(_initialize());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _syncFullscreen();
        _syncSystemBridge();
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(widget.controller.recoverAfterResume());
    }
  }

  Future<void> _initialize() async {
    final controller = widget.controller;
    final generation = _controllerGeneration;
    await controller.initialize();
    if (!mounted ||
        generation != _controllerGeneration ||
        controller.isDisposed) {
      return;
    }
    final player = controller.videoPlayerControllerOrNull;
    if (widget.autoRotate &&
        !controller.isFullscreen &&
        player != null &&
        player.value.isInitialized &&
        player.value.aspectRatio > 1) {
      _queueSystemUi(fullscreen: false, rotate: true);
    }
  }

  void _queueSystemUi({required bool fullscreen, bool rotate = false}) {
    _systemUi.update(
      fullscreen: fullscreen,
      rotate: rotate,
      fullscreenOrientations: widget.fullscreenOrientations,
      restoreOrientations: widget.restoreOrientations,
      restoreSystemUiMode: widget.restoreSystemUiMode,
    );
  }

  void _syncFullscreen() {
    if (!mounted) return;
    final controller = widget.controller;
    if (!controller.isFullscreen) {
      if (_fullscreenRoute != null) {
        _removeFullscreenRoute();
        _queueSystemUi(fullscreen: false);
        setState(() {});
      }
      return;
    }
    if (_fullscreenRoute != null) return;
    final navigator = Navigator.maybeOf(context, rootNavigator: true);
    if (navigator == null) {
      controller.exitFullscreen();
      return;
    }
    late final Route<void> route;
    route = PageRouteBuilder<void>(
      transitionDuration: Duration.zero,
      reverseTransitionDuration: Duration.zero,
      pageBuilder: (context, animation, secondaryAnimation) => PopScope<void>(
        onPopInvokedWithResult: (didPop, result) {
          if (didPop && !controller.isDisposed) controller.exitFullscreen();
        },
        child: Material(
          color: Colors.black,
          child: ValueListenableBuilder<int>(
            valueListenable: _fullscreenRevision,
            builder: (_, _, _) => _presentation(),
          ),
        ),
      ),
    );
    _fullscreenRoute = route;
    _fullscreenNavigator = navigator;
    _queueSystemUi(fullscreen: true);
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !identical(_fullscreenRoute, route) ||
          !navigator.mounted) {
        return;
      }
      unawaited(
        navigator.push(route).whenComplete(() {
          if (!mounted || !identical(_fullscreenRoute, route)) return;
          _fullscreenRoute = null;
          _fullscreenNavigator = null;
          if (!controller.isDisposed) controller.exitFullscreen();
          _queueSystemUi(fullscreen: false);
          setState(() {});
        }),
      );
    });
  }

  void _removeFullscreenRoute() {
    final route = _fullscreenRoute;
    final navigator = _fullscreenNavigator;
    _fullscreenRoute = null;
    _fullscreenNavigator = null;
    if (route == null || navigator == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (navigator.mounted && route.isActive) navigator.removeRoute(route);
    });
  }

  void _clearFullscreenAfterFrame(BrightonVideoController controller) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!controller.isDisposed) controller.exitFullscreen();
    });
  }

  Widget _presentation() => _PlayerPresentation(
    key: ObjectKey(widget.controller),
    controller: widget.controller,
    delegate: widget.uiDelegate ?? ModernUIDelegate(),
    posterUrl: widget.posterUrl,
    fit: widget.fit,
    showDebugInfo: widget.showDebugInfo,
    gestureConfig: _effectiveGestureConfig,
    overlays: widget.overlays,
    thumbnailTrack: widget.thumbnailTrack,
    inPictureInPicture: _inPictureInPicture,
  );

  @override
  void dispose() {
    ++_controllerGeneration;
    unawaited(_pipSubscription?.cancel());
    _fullscreenRevision.dispose();
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_syncFullscreen);
    widget.controller.removeListener(_syncSystemBridge);
    if (_bridgePlaying && widget.systemBridge != null) {
      _bridgePlaying = false;
      unawaited(widget.systemBridge!.setKeepScreenOn(false));
      unawaited(widget.systemBridge!.abandonAudioFocus());
    }
    if (_didAdjustBridgeBrightness && widget.systemBridge != null) {
      _didAdjustBridgeBrightness = false;
      unawaited(widget.systemBridge!.resetScreenBrightness());
    }
    _removeFullscreenRoute();
    _clearFullscreenAfterFrame(widget.controller);
    if (_systemUi.didOverride) _queueSystemUi(fullscreen: false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _fullscreenRoute == null
      ? _presentation()
      : const ColoredBox(color: Colors.black);
}

class _PlayerPresentation extends StatefulWidget {
  const _PlayerPresentation({
    super.key,
    required this.controller,
    required this.delegate,
    required this.posterUrl,
    required this.fit,
    required this.showDebugInfo,
    required this.gestureConfig,
    required this.overlays,
    this.thumbnailTrack,
    this.inPictureInPicture = false,
  });

  final BrightonVideoController controller;
  final BrightonVideoUiDelegate delegate;
  final String? posterUrl;
  final BoxFit fit;
  final bool showDebugInfo;
  final BrightonGestureConfig gestureConfig;
  final List<Widget> overlays;
  final BrightonThumbnailTrack? thumbnailTrack;
  final bool inPictureInPicture;

  @override
  State<_PlayerPresentation> createState() => _PlayerPresentationState();
}

class _PlayerPresentationState extends State<_PlayerPresentation> {
  bool _showControls = false;
  bool _isScrubbing = false;
  Duration _pendingSeek = Duration.zero;
  int _seekRequest = 0;
  Timer? _autoHideTimer;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onPlaybackState);
  }

  void _onPlaybackState() {
    if (!mounted) return;
    if (widget.controller.isCompleted) {
      _autoHideTimer?.cancel();
      if (!_showControls) setState(() => _showControls = true);
    } else if (!widget.controller.isPlaying) {
      _autoHideTimer?.cancel();
    } else if (_showControls && _autoHideTimer?.isActive != true) {
      _restartAutoHide();
    }
  }

  void _showControlsAndAutoHide() {
    if (!mounted || widget.controller.hasError) return;
    setState(() => _showControls = true);
    _restartAutoHide();
  }

  void _toggleControls() {
    if (widget.controller.hasError) return;
    if (_showControls) {
      _autoHideTimer?.cancel();
      setState(() => _showControls = false);
    } else {
      _showControlsAndAutoHide();
    }
  }

  Future<void> _togglePlay() async {
    final controller = widget.controller;
    if (controller.hasError || widget.delegate.isControlsLocked) return;
    if (controller.isPlayRequested && !controller.isCompleted) {
      await controller.pause();
    } else {
      await controller.play();
    }
    if (mounted) _showControlsAndAutoHide();
  }

  Future<void> _onUserSeek(Duration target) async {
    final controller = widget.controller;
    if (controller.hasError || !controller.isInitialized) return;
    final request = ++_seekRequest;
    _autoHideTimer?.cancel();
    setState(() {
      _isScrubbing = true;
      _pendingSeek = target;
      _showControls = true;
    });
    await controller.seekTo(target);
    if (!mounted || request != _seekRequest) return;
    setState(() => _isScrubbing = false);
    _restartAutoHide();
  }

  void _restartAutoHide() {
    _autoHideTimer?.cancel();
    if (!_showControls || _isScrubbing || !widget.controller.isPlaying) return;
    _autoHideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && !_isScrubbing && widget.controller.isPlaying) {
        setState(() => _showControls = false);
      }
    });
  }

  @override
  void dispose() {
    ++_seekRequest;
    _autoHideTimer?.cancel();
    widget.controller.removeListener(_onPlaybackState);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final delegate = widget.delegate;
    final lockListenable = delegate.controlsLockedListenable;
    return AnimatedBuilder(
      animation: lockListenable == null
          ? controller.presentation
          : Listenable.merge([controller.presentation, lockListenable]),
      child: _VideoSurface(
        controller: controller,
        delegate: delegate,
        posterUrl: widget.posterUrl,
        fit: widget.fit,
      ),
      builder: (context, surface) => ClipRect(
        child: PlayerGestureLayer(
          controller: controller,
          config: widget.gestureConfig,
          isLocked: delegate.isControlsLocked,
          onTap: _toggleControls,
          onDoubleTap: () => unawaited(_togglePlay()),
          onSeekPreviewStart: (start) {
            _autoHideTimer?.cancel();
            setState(() {
              _isScrubbing = true;
              _pendingSeek = start;
            });
          },
          onSeekPreviewUpdate: (target) {
            setState(() => _pendingSeek = target);
          },
          onSeekCommit: (target) => unawaited(_onUserSeek(target)),
          onSeekCancel: () {
            setState(() => _isScrubbing = false);
            _restartAutoHide();
          },
          child: BrightonPlayerUiScope(
            controlsVisible: _showControls && !widget.inPictureInPicture,
            isFullscreen: controller.isFullscreen,
            bottomBarInset: (_showControls && !widget.inPictureInPicture)
                ? 56.0
                : 0.0,
            child: Stack(
              fit: StackFit.expand,
              children: [
                surface!,
                ...widget.overlays,
                if (widget.thumbnailTrack != null && _isScrubbing)
                  BrightonSeekThumbnailOverlay(
                    visible: _isScrubbing,
                    previewPosition: _pendingSeek,
                    duration: controller.duration,
                    track: widget.thumbnailTrack,
                    httpHeaders: controller.httpHeaders,
                  ),
                if (!controller.hasError && !widget.inPictureInPicture) ...[
                  delegate.buildBackground(context, _showControls),
                  delegate.buildTopBar(context, controller, _showControls),
                  delegate.buildCenterControl(
                    context,
                    controller,
                    _showControls,
                    _isScrubbing,
                    _restartAutoHide,
                  ),
                  AnimatedBuilder(
                    animation: (_showControls || _isScrubbing)
                        ? controller
                        : controller.presentation,
                    builder: (context, _) => delegate.buildBottomBar(
                      context,
                      controller,
                      _showControls,
                      _isScrubbing,
                      _pendingSeek,
                      (d) => unawaited(_onUserSeek(d)),
                    ),
                  ),
                ],
                if (widget.showDebugInfo)
                  Positioned(
                    left: 8,
                    top: 8,
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.black87,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.all(6),
                          child: Text(
                            'route: ${controller.isUsingLocalProxy ? "proxy" : "direct"}\n'
                            'cache: ${controller.cacheStateText}\n'
                            'host: ${controller.resolvedPlaybackUri?.host ?? "-"}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 10,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Progress updates do not rebuild the native video surface. Only player,
/// initialization/error state or the first advancing position changes it.
class _VideoSurface extends StatefulWidget {
  const _VideoSurface({
    required this.controller,
    required this.delegate,
    required this.posterUrl,
    required this.fit,
  });
  final BrightonVideoController controller;
  final BrightonVideoUiDelegate delegate;
  final String? posterUrl;
  final BoxFit fit;

  @override
  State<_VideoSurface> createState() => _VideoSurfaceState();
}

class _VideoSurfaceState extends State<_VideoSurface>
    with WidgetsBindingObserver {
  static final _outputs = Expando<Set<_VideoSurfaceState>>();
  bool _foreground = true;

  static void _syncOutput(BrightonVideoController controller) {
    controller.setFrameOutputActive(
      _outputs[controller]?.any((owner) => owner._foreground) ?? false,
    );
  }

  void _attachOutput(BrightonVideoController controller) {
    final owners = _outputs[controller] ??= <_VideoSurfaceState>{};
    final overlaps = owners.isNotEmpty;
    owners.add(this);
    if (overlaps && _foreground) controller.setFrameOutputActive(false);
    _syncOutput(controller);
  }

  void _detachOutput(BrightonVideoController controller) {
    final owners = _outputs[controller];
    owners?.remove(this);
    if (owners?.isEmpty ?? false) _outputs[controller] = null;
    _syncOutput(controller);
  }

  VideoPlayerController? _player;
  bool _ready = false;
  bool _started = false;
  String? _error;
  Size _size = Size.zero;
  BoxFit _fit = BoxFit.contain;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _foreground = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    _attachOutput(widget.controller);
    _readState();
    widget.controller.addListener(_onChanged);
  }

  @override
  void didUpdateWidget(covariant _VideoSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      _detachOutput(oldWidget.controller);
      _attachOutput(widget.controller);
      oldWidget.controller.removeListener(_onChanged);
      widget.controller.addListener(_onChanged);
    }
    _readState();
  }

  bool _readState() {
    final player = widget.controller.videoPlayerControllerOrNull;
    final ready = player?.value.isInitialized ?? false;
    final error = widget.controller.hasError
        ? widget.controller.errorMessage
        : null;
    final size = player?.value.size ?? Size.zero;
    final fit = widget.controller.hasCustomVideoFit
        ? widget.controller.videoFit
        : widget.fit;
    final started =
        ready &&
        ((identical(player, _player) && _started) ||
            widget.controller.hasPlaybackProgress);
    final changed =
        !identical(player, _player) ||
        ready != _ready ||
        started != _started ||
        error != _error ||
        size != _size ||
        fit != _fit;
    _player = player;
    _ready = ready;
    _started = started;
    _error = error;
    _size = size;
    _fit = fit;
    return changed;
  }

  void _onChanged() {
    if (_readState() && mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground =
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    _syncOutput(widget.controller);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _detachOutput(widget.controller);
    widget.controller.removeListener(_onChanged);
    super.dispose();
  }

  Widget _buildVideoTexture() {
    final width = _size.width > 0 ? _size.width : 1.0;
    final height = _size.height > 0 ? _size.height : 1.0;
    final rawWidth = width.round();
    final isAndroidTexture =
        defaultTargetPlatform == TargetPlatform.android &&
        (widget.controller.viewType ?? VideoViewType.textureView) ==
            VideoViewType.textureView;

    Widget texture = VideoPlayer(_player!);

    // On Android API 29+ Impeller, ImageReaderSurfaceProducer can ignore
    // MediaCodec cropRect for non-16-aligned widths (e.g. 854x480), exposing
    // right-edge hardware stride padding (commonly 64px aligned -> 896).
    // Expand the texture left-aligned to the 64-aligned stride width and clip
    // back to the logical video width so the active frame fills 1:1 while
    // preserving BackdropFilter blur support.
    if (isAndroidTexture && rawWidth > 0 && rawWidth % 16 != 0) {
      final alignedWidth = ((rawWidth + 63) ~/ 64) * 64;
      final widthFactor = alignedWidth / rawWidth;
      texture = ClipRect(
        child: FractionallySizedBox(
          alignment: Alignment.centerLeft,
          widthFactor: widthFactor,
          heightFactor: 1.0,
          child: texture,
        ),
      );
    }

    return SizedBox(width: width, height: height, child: texture);
  }

  @override
  Widget build(BuildContext context) {
    final delegate = widget.delegate;
    if (_error != null) {
      return delegate.buildError(
        context,
        _error!,
        () => unawaited(widget.controller.initialize()),
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        const ColoredBox(color: Colors.black),
        if (_ready)
          RepaintBoundary(
            child: ClipRect(
              child: FittedBox(
                alignment: Alignment.center,
                fit: _fit,
                child: _buildVideoTexture(),
              ),
            ),
          ),
        if (!_started) delegate.buildPoster(context, widget.posterUrl, _fit),
        if (!_ready) delegate.buildLoading(context),
      ],
    );
  }
}

typedef CachedVideoPlayer = BrightonVideoPlayer;
