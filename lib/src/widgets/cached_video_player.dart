import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';
import '../controller.dart';
import 'default_ui_delegate.dart';
import 'ui_delegate.dart';

class BrightonVideoPlayer extends StatefulWidget {
  /// 视频播放控制核心逻辑对象
  final BrightonVideoController controller;

  /// UI 表现层的代理实现
  /// 负责定义播放器的按钮、进度条、加载状态等视觉组件。
  /// 如果为 null，内部通常会使用默认的 [ModernUIDelegate]。
  final JVideoUIDelegate? uiDelegate;

  /// 视频封面图地址
  /// 在视频初始化完成并播放出首帧之前，会一直显示该图片。
  final String? posterUrl;

  /// 是否开启自动旋转横屏
  /// 默认 false。开启后，若检测到视频为横向比例，初始化成功后将自动切换设备至横屏状态。
  final bool autoRotate;

  /// 视频画面的缩放适配模式
  /// 默认 [BoxFit.contain]，确保视频内容完整显示在容器内。
  final BoxFit fit;
  final bool showDebugInfo;

  const BrightonVideoPlayer({
    super.key,
    required this.controller,
    this.uiDelegate,
    this.autoRotate = false, // 默认关闭
    this.posterUrl,
    this.fit = BoxFit.contain,
    this.showDebugInfo = false,
  });

  @override
  State<BrightonVideoPlayer> createState() => _BrightonVideoPlayerState();
}

class _BrightonVideoPlayerState extends State<BrightonVideoPlayer> {
  bool _showControls = false; // 控制层是否显示
  bool _isScrubbing = false; // 是否正在拖动进度条
  bool _wasPlayingBeforeScrub = false; // 拖动前是否在播放（用于拖动后恢复）
  Duration _pendingSeek = Duration.zero; // 拖动时的临时进度
  Timer? _seekDebounce; // Seek 防抖定时器
  Timer? _autoHideTimer; // 自动隐藏定时器
  bool _isStarted = false;
  bool _isFullscreenApplied = false;
  bool _completedUiShown = false;
  bool _didApplyAutoRotate = false;

  @override
  void initState() {
    super.initState();
    _attachController(widget.controller);
    if (_isFullscreenApplied) {
      unawaited(_applyFullscreen(true));
    }
    _initAndRotate();
  }

  @override
  void didUpdateWidget(covariant BrightonVideoPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.controller, widget.controller)) {
      return;
    }

    _detachController(oldWidget.controller);
    _seekDebounce?.cancel();
    _cancelAutoHide();
    _isStarted = false;
    _showControls = false;
    _isScrubbing = false;
    _completedUiShown = false;
    _pendingSeek = Duration.zero;
    _wasPlayingBeforeScrub = false;

    final bool hadOrientationOverride =
        _isFullscreenApplied || _didApplyAutoRotate;
    _isFullscreenApplied = false;
    _didApplyAutoRotate = false;
    if (hadOrientationOverride) {
      unawaited(_restoreSystemUi());
    }

    _attachController(widget.controller);
    if (_isFullscreenApplied) {
      unawaited(_applyFullscreen(true));
    }
    _initAndRotate();
  }

  @override
  void dispose() {
    _detachController(widget.controller);
    _seekDebounce?.cancel();
    _cancelAutoHide();
    if (_isFullscreenApplied || _didApplyAutoRotate) {
      unawaited(_restoreSystemUi());
    }
    super.dispose();
  }

  void _attachController(BrightonVideoController controller) {
    _isFullscreenApplied = controller.isFullscreen;
    controller.addListener(_listenForFullscreenChange);
    controller.addListener(_listenForPlaybackCompletion);
  }

  void _detachController(BrightonVideoController controller) {
    controller.removeListener(_listenForStarted);
    controller.removeListener(_listenForFullscreenChange);
    controller.removeListener(_listenForPlaybackCompletion);
  }

  bool _isPlaybackCompleted() {
    final c = widget.controller;
    if (c.duration <= Duration.zero) return false;
    return !c.isPlaying &&
        c.position >= c.duration - const Duration(seconds: 1);
  }

  void _listenForPlaybackCompletion() {
    final completed = _isPlaybackCompleted();
    if (completed && !_completedUiShown) {
      _completedUiShown = true;
      _cancelAutoHide();
      if (mounted) {
        setState(() => _showControls = true);
      }
      return;
    }

    if (!completed && _completedUiShown) {
      _completedUiShown = false;
    }
  }

  void _listenForFullscreenChange() {
    final bool next = widget.controller.isFullscreen;
    if (next == _isFullscreenApplied) return;
    _isFullscreenApplied = next;
    unawaited(_applyFullscreen(next));
  }

  Future<void> _applyFullscreen(bool fullscreen) async {
    if (fullscreen) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      return;
    }

    await _restoreSystemUi();
  }

  Future<void> _restoreSystemUi() async {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
  }

  Future<void> _initAndRotate() async {
    widget.controller.removeListener(_listenForStarted);
    widget.controller.addListener(_listenForStarted);

    await widget.controller.initialize();
    if (!mounted) return;

    if (widget.autoRotate) {
      final vpc = widget.controller.videoPlayerControllerOrNull;
      if (vpc != null &&
          vpc.value.isInitialized &&
          vpc.value.aspectRatio > 1.0) {
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
        _didApplyAutoRotate = true;
      }
    }
  }

  /// 监听视频首帧是否到达的逻辑
  void _listenForStarted() {
    final vpc = widget.controller.videoPlayerControllerOrNull;

    // 判断条件：
    // 1. 控制器不为空且已初始化
    // 2. 视频正在播放 (isPlaying)
    // 3. 视频播放进度已经超过了 0 (position > 0)，这代表首帧画面已经渲染出来了
    if (vpc != null &&
        vpc.value.isInitialized &&
        vpc.value.isPlaying &&
        vpc.value.position > Duration.zero) {
      if (mounted && !_isStarted) {
        setState(() {
          _isStarted = true; // 标记视频已正式开始
        });
        // 关键：首帧一旦出现，立即移除此监听器，避免不必要的性能消耗
        widget.controller.removeListener(_listenForStarted);
      }
    }
  }

  // --- 控制显隐逻辑 ---
  void _showControlsAndAutoHide() {
    if (widget.controller.hasError) return;
    setState(() => _showControls = true);
    _restartAutoHide();
  }

  void _toggleControls() {
    if (widget.controller.hasError) return;
    if (_showControls) {
      _cancelAutoHide();
      setState(() => _showControls = false);
    } else {
      _showControlsAndAutoHide();
    }
  }

  // --- 播放/暂停逻辑 ---
  void _togglePlay() {
    final c = widget.controller;
    if (c.hasError) return;
    unawaited(_handleTogglePlay(c));
  }

  Future<void> _handleTogglePlay(BrightonVideoController c) async {
    if (c.isPlaying) {
      await c.pause();
      _showControlsAndAutoHide();
      return;
    }

    if (_isPlaybackCompleted()) {
      await c.seekTo(Duration.zero);
    }
    await c.play();
    _showControlsAndAutoHide();
  }

  // --- 进度拖动逻辑 (核心：解决音画同步与抖动) ---
  void _onUserSeek(Duration d) {
    final c = widget.controller;
    if (c.hasError) return;
    final vpc = c.videoPlayerControllerOrNull;
    if (vpc == null) return;

    // 1. 拖动开始：锁定 UI，并取消现有的隐藏计时
    setState(() {
      _wasPlayingBeforeScrub = c.isPlaying;
      _isScrubbing = true;
      _pendingSeek = d;
      _showControls = true; // 拖动中强制显示
    });
    _cancelAutoHide(); // 拖动期间停止倒计时
    _seekDebounce?.cancel();
    _seekDebounce = Timer(const Duration(milliseconds: 200), () async {
      // 2. 执行跳转
      await vpc.seekTo(d);
      await Future.delayed(const Duration(milliseconds: 50));

      // 3. 等待缓冲
      await _waitReadyThenResume(c, resume: _wasPlayingBeforeScrub);

      if (!mounted) return;

      // 4. 释放锁并恢复播放状态
      setState(() {
        _isScrubbing = false;
      });

      // 如果跳转前是播放状态，或者我们希望跳转后立即播放
      if (_wasPlayingBeforeScrub) {
        await vpc.play();
      }
      //播放后，重新开启 3 秒隐藏倒计时
      _restartAutoHide();
    });
  }

  // 等待视频缓冲就位，避免恢复播放时闪烁
  Future<void> _waitReadyThenResume(BrightonVideoController c,
      {required bool resume}) async {
    final vpc = c.videoPlayerControllerOrNull;
    if (vpc == null) return;

    // 1. 等待底层 position 追上我们的目标 seek 位置（误差 200ms 内）
    int retry = 0;
    while (retry < 10) {
      final diff =
          (vpc.value.position.inMilliseconds - _pendingSeek.inMilliseconds)
              .abs();
      if (diff < 200) break;
      await Future.delayed(const Duration(milliseconds: 30));
      retry++;
    }

    // 2. 无论是否还在报 buffering，只要我们等过一小会儿，就强制 play
    if (resume) {
      await vpc.play();

      // 3. 重要：play 之后立刻通知 UI 刷新，
      // 此时 isPlaying 变为 true，UI 代理中的 Loading 就会被播放按钮或画面取代
      if (mounted) setState(() {});
    }
  }

  void _restartAutoHide() {
    _cancelAutoHide();

    // 1. 如果控制条已经隐藏了，不需要计时
    // 2. 如果正在拖动，不需要计时（由 seek 逻辑接管）
    if (!_showControls || _isScrubbing || !widget.controller.isPlaying) return;

    _autoHideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && !_isScrubbing) {
        // 再次检查防止拖动时突然消失
        setState(() => _showControls = false);
      }
    });
  }

  void _cancelAutoHide() => _autoHideTimer?.cancel();

  @override
  Widget build(BuildContext context) {
    // 如果外部没传，就使用你写好的 ModernUIDelegate (默认皮肤)
    final delegate = widget.uiDelegate ?? ModernUIDelegate();
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final bool hasError = widget.controller.hasError;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: hasError ? null : _toggleControls,
          onDoubleTap: hasError ? null : _togglePlay,
          child: Stack(
            alignment: Alignment.center,
            children: [
              // 1. 视频/状态/封面层
              Builder(
                builder: (context) {
                  final vpc = widget.controller.videoPlayerControllerOrNull;
                  if (widget.controller.hasError) {
                    return delegate.buildError(
                      context,
                      widget.controller.errorMessage,
                      () => unawaited(widget.controller.initialize()),
                    );
                  }

                  // B. 如果还没初始化好，显示封面 + Loading
                  if (vpc == null || !vpc.value.isInitialized) {
                    return Stack(
                      children: [
                        delegate.buildPoster(
                            context, widget.posterUrl, widget.fit),
                        delegate.buildLoading(context),
                      ],
                    );
                  }

                  // C. 初始化好了，渲染视频
                  final videoSize = vpc.value.size;
                  final width = videoSize.width > 0 ? videoSize.width : 1.0;
                  final height = videoSize.height > 0 ? videoSize.height : 1.0;
                  return RepaintBoundary(
                    child: SizedBox.expand(
                      child: ClipRect(
                        child: FittedBox(
                          fit: widget.fit,
                          alignment: Alignment.center,
                          child: SizedBox(
                            width: width,
                            height: height,
                            child: VideoPlayer(vpc),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),

              // 3. 隐形交互层：当 UI 显示时，点击空白处重置自动隐藏计时
              if (_showControls && !hasError)
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: _showControlsAndAutoHide,
                  ),
                ),
              // 2. UI 代理层：调用 delegate 构建具体 UI
              if (!hasError)
                Stack(
                  children: [
                    // 调用背景代理
                    delegate.buildBackground(context, _showControls),
                    // 调用顶部代理
                    delegate.buildTopBar(
                        context, widget.controller, _showControls),
                    // 调用中心代理
                    delegate.buildCenterControl(context, widget.controller,
                        _showControls, _isScrubbing, _restartAutoHide),
                    // 调用底部代理
                    delegate.buildBottomBar(
                      context,
                      widget.controller,
                      _showControls,
                      _isScrubbing,
                      _pendingSeek,
                      (Duration d) {
                        _onUserSeek(d);
                      },
                    ),
                  ],
                ),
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
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 6),
                        child: DefaultTextStyle(
                          style: const TextStyle(
                              color: Colors.white, fontSize: 10),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                  'route: ${widget.controller.isUsingLocalProxy ? "proxy" : "direct"}'),
                              Text(
                                  'cache: ${widget.controller.cacheStateText}'),
                              Text(
                                  'host: ${widget.controller.resolvedPlaybackUri?.host ?? "-"}'),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

typedef CachedVideoPlayer = BrightonVideoPlayer;
