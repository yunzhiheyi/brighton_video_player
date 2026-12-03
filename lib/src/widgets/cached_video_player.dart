import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import '../controller.dart';
import 'default_ui_delegate.dart';
import 'ui_delegate.dart';

class BrightonVideoPlayer extends StatefulWidget {
  const BrightonVideoPlayer({
    super.key,
    required this.controller,
    this.uiDelegate,
    this.autoRotate = false,
    this.posterUrl,
    this.fit = BoxFit.contain,
    this.showDebugInfo = false,
    this.fullscreenOrientations = const [
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ],
    this.restoreOrientations,
  });

  final BrightonVideoController controller;
  final BrightonVideoUiDelegate? uiDelegate;

  /// Kept until playback progress is observed. This is a progress heuristic,
  /// not native decoded, submitted or visible-frame evidence.
  final String? posterUrl;
  final bool autoRotate;
  final BoxFit fit;
  final bool showDebugInfo;

  /// The host's orientations to restore after rotation or fullscreen.
  /// Null preserves the host's orientation policy and disables player rotation.
  /// Flutter cannot query the host's previous orientation lock automatically.
  final List<DeviceOrientation>? restoreOrientations;

  /// Orientations allowed for fullscreen output. Can preserve portrait layouts.
  final List<DeviceOrientation> fullscreenOrientations;

  @override
  State<BrightonVideoPlayer> createState() => _BrightonVideoPlayerState();
}

class _BrightonVideoPlayerState extends State<BrightonVideoPlayer>
    with WidgetsBindingObserver {
  Route<void>? _fullscreenRoute;
  NavigatorState? _fullscreenNavigator;
  bool _didOverrideSystemUi = false;
  List<DeviceOrientation>? _orientationRestore;
  int _controllerGeneration = 0;
  int _systemUiRevision = 0;
  Future<void> _systemUiTask = Future.value();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.addListener(_syncFullscreen);
    unawaited(_initialize());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncFullscreen();
    });
  }

  @override
  void didUpdateWidget(covariant BrightonVideoPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.controller, widget.controller)) return;
    ++_controllerGeneration;
    oldWidget.controller.removeListener(_syncFullscreen);
    _removeFullscreenRoute();
    _clearFullscreenAfterFrame(oldWidget.controller);
    if (_didOverrideSystemUi) _queueSystemUi(fullscreen: false);
    widget.controller.addListener(_syncFullscreen);
    unawaited(_initialize());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncFullscreen();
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
    final revision = ++_systemUiRevision;
    final restore = fullscreen || rotate
        ? widget.restoreOrientations
        : _orientationRestore ?? widget.restoreOrientations;
    final orientations = restore == null
        ? null
        : List<DeviceOrientation>.of(restore);
    final fullscreenOrientations = List<DeviceOrientation>.of(
      widget.fullscreenOrientations,
    );
    _didOverrideSystemUi = fullscreen || rotate;
    _orientationRestore = _didOverrideSystemUi ? orientations : null;
    _systemUiTask = _systemUiTask
        .then((_) async {
          if (revision != _systemUiRevision) return;
          await SystemChrome.setEnabledSystemUIMode(
            fullscreen ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
          );
          if (revision != _systemUiRevision) return;
          if (orientations == null) return;
          await SystemChrome.setPreferredOrientations(
            fullscreen
                ? fullscreenOrientations
                : rotate
                ? [
                    DeviceOrientation.landscapeLeft,
                    DeviceOrientation.landscapeRight,
                  ]
                : orientations,
          );
        })
        .catchError((Object error, StackTrace stack) {
          debugPrint('Could not update player system UI: $error');
        });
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
        child: Material(color: Colors.black, child: _presentation()),
      ),
    );
    _fullscreenRoute = route;
    _fullscreenNavigator = navigator;
    _queueSystemUi(fullscreen: true);
    setState(() {});
    // Unmount the inline surface before mounting a platform view in the route.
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
    // Another route may still be listening while this widget is updated/disposed.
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
  );

  @override
  void dispose() {
    ++_controllerGeneration;
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_syncFullscreen);
    _removeFullscreenRoute();
    _clearFullscreenAfterFrame(widget.controller);
    if (_didOverrideSystemUi) _queueSystemUi(fullscreen: false);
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
  });
  final BrightonVideoController controller;
  final BrightonVideoUiDelegate delegate;
  final String? posterUrl;
  final BoxFit fit;
  final bool showDebugInfo;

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
    if (controller.hasError) return;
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
    // onSeek is emitted when the progress thumb is released, so no extra delay
    // or forced play command is needed. The controller serializes rapid seeks.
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
    // Progress only rebuilds the bottom bar. Surface selection and chrome use
    // the separate state signal; custom controller.notifyListeners still works.
    return AnimatedBuilder(
      animation: controller.presentation,
      child: _VideoSurface(
        controller: controller,
        delegate: delegate,
        posterUrl: widget.posterUrl,
        fit: widget.fit,
      ),
      builder: (context, surface) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: controller.hasError ? null : _toggleControls,
        onDoubleTap: controller.hasError
            ? null
            : () => unawaited(_togglePlay()),
        child: ClipRect(
          child: Stack(
            fit: StackFit.expand,
            children: [
              surface!,
              if (!controller.hasError) ...[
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
                  animation: controller,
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
  // Fullscreen removal can dispose its old surface after the inline one mounts.
  // Each mounted surface owns its attachment; an old owner cannot detach a new one.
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
    // A new attachment also invalidates receipts from the outgoing surface.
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
    final started =
        ready &&
        ((identical(player, _player) && _started) ||
            widget.controller.hasPlaybackProgress);
    final changed =
        !identical(player, _player) ||
        ready != _ready ||
        started != _started ||
        error != _error ||
        size != _size;
    _player = player;
    _ready = ready;
    _started = started;
    _error = error;
    _size = size;
    return changed;
  }

  void _onChanged() {
    if (_readState() && mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _syncOutput(widget.controller);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _detachOutput(widget.controller);
    widget.controller.removeListener(_onChanged);
    super.dispose();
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
        if (_ready)
          RepaintBoundary(
            child: ClipRect(
              child: FittedBox(
                fit: widget.fit,
                child: SizedBox(
                  width: _size.width > 0 ? _size.width : 1,
                  height: _size.height > 0 ? _size.height : 1,
                  child: VideoPlayer(_player!),
                ),
              ),
            ),
          ),
        if (!_started)
          delegate.buildPoster(context, widget.posterUrl, widget.fit),
        if (!_ready) delegate.buildLoading(context),
      ],
    );
  }
}

typedef CachedVideoPlayer = BrightonVideoPlayer;
