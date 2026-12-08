import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:brighton_native_android/frame_source.dart';
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'demo_l10n.dart';
import 'video_samples.dart';

/// Metadata wrapper combining a playable [VideoSample] with Douyin-style feed
/// presentation info (author, caption, tags, counters, and music label).
class DouyinFeedItem {
  const DouyinFeedItem({
    required this.sample,
    required this.author,
    required this.description,
    required this.tags,
    required this.musicTitle,
    required this.likes,
    required this.comments,
    required this.bookmarks,
    required this.shares,
  });

  factory DouyinFeedItem.fromSample(VideoSample sample, int index) {
    const authors = [
      '@Housebell精选',
      '@狮城看房记',
      '@空间美学Lab',
      '@海景房探店',
      '@自然系住居',
      '@建筑控小周',
    ];
    const musics = [
      '原声 · Housebell Studio',
      'Ambient Chill · Sunset Walk',
      'Lo-Fi Morning · Coffee Shop',
      'Ocean Breeze · Acoustic',
      'City Pop · Neon Groove',
      'Soft Jazz · Evening',
    ];
    const tagSets = [
      ['#好房实拍', '#沉浸看房', '#实景漫游'],
      ['#新加坡房产', '#空间设计', '#生活方式'],
      ['#轻奢家居', '#采光绝佳', '#好房推荐'],
      ['#视野开阔', '#质感生活', '#一镜到底'],
    ];
    final author = authors[index % authors.length];
    final music = musics[index % musics.length];
    final tags = tagSets[index % tagSets.length];
    final seed = index + 1;
    return DouyinFeedItem(
      sample: sample,
      author: author,
      description: '${sample.title} 实景沉浸带看，一镜到底感受空间采光与景观视野。',
      tags: tags,
      musicTitle: music,
      likes: 4200 + seed * 1370,
      comments: 95 + seed * 38,
      bookmarks: 680 + seed * 215,
      shares: 80 + seed * 29,
    );
  }

  final VideoSample sample;
  final String author;
  final String description;
  final List<String> tags;
  final String musicTitle;
  final int likes;
  final int comments;
  final int bookmarks;
  final int shares;
}

/// Full-screen Douyin / TikTok style vertical video feed demo page directly
/// reusing the SDK's [BrightonFeedPrewarmPool] and [BrightonPrewarmFeedView].
class DouyinFeedDemoPage extends StatefulWidget {
  const DouyinFeedDemoPage({
    super.key,
    required this.loader,
    required this.proxy,
    this.fallbackSamples = defaultNetworkDemoSamples,
    this.initialIndex = 0,
    this.useRangeProxy = true,
    this.l10n = DemoL10n.en,
  });

  final Mp4RangeLoader loader;
  final Mp4LoopbackProxy proxy;
  final List<VideoSample> fallbackSamples;
  final int initialIndex;
  final bool useRangeProxy;
  final DemoL10n l10n;

  @override
  State<DouyinFeedDemoPage> createState() => _DouyinFeedDemoPageState();
}

const bool _enableIosFeedFrameEvidence = bool.fromEnvironment(
  'IOS_FEED_FRAME_EVIDENCE',
  defaultValue: true,
);

class _DouyinFeedDemoPageState extends State<DouyinFeedDemoPage>
    with TickerProviderStateMixin {
  late final BrightonFeedPrewarmPool<DouyinFeedItem> _pool;
  final BrightonAndroidFrameSource _androidFrameSource =
      BrightonAndroidFrameSource();
  final BrightonAVFrameSource _iosFrameSource = BrightonAVFrameSource();
  List<VideoSample> _sourceSamples = const [];
  int _loadedPages = 0;
  static const int _maxDemoPages = 3;
  bool _loadingFeed = true;
  bool _closing = false;
  int _topTabIndex = 1; // 0: 关注, 1: 推荐
  BoxFit _videoFit = BoxFit.contain;
  bool _showDiagnostics = false;
  RangeLoadTraceLog? _rangeTraceLog;
  bool _longPressBoosting = false;
  bool _isScrollingFeed = false;
  bool _isScrubbingTimeline = false;
  double _pullProgress = 0.0;
  double _speedBeforeBoost = 1.0;

  bool get _hasMorePages => _loadedPages < _maxDemoPages;

  final Set<String> _likedIds = {};
  final Set<String> _bookmarkedIds = {};
  final Set<String> _followedAuthors = {};

  Offset? _heartBurstPosition;
  int _heartBurstId = 0;
  bool _heartBurstVisible = false;
  Timer? _heartBurstTimer;

  late final AnimationController _discRotation = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 7),
  )..repeat();

  @override
  void initState() {
    super.initState();
    _pool = BrightonFeedPrewarmPool<DouyinFeedItem>(
      itemKeyBuilder: (item) => item.sample.id,
      preloadAhead: 1,
      preloadBehind: Platform.isAndroid ? 0 : 1,
      adaptivePreloadDirection: Platform.isAndroid,
      dataPrefetchAhead: 4,
      dataPrefetcher: widget.useRangeProxy
          ? (item, token) => prefetchMp4Head(
              widget.loader,
              item.sample.toDemoSource(),
              chunks: 2,
              registerCancel: token.onCancel,
              isCancelled: () => token.isCancelled,
            )
          : null,
      controllerBuilder: (item, autoPlay) {
        final source = item.sample.toDemoSource();
        return BrightonVideoController(
          sourceUrl: item.sample.url,
          mediaId: item.sample.id,
          autoPlay: autoPlay,
          loop: true,
          playbackStrategy: widget.useRangeProxy
              ? BrightonPlaybackStrategy.proxyPreferred
              : BrightonPlaybackStrategy.directOnly,
          frameBinding: Platform.isAndroid
              ? BrightonFrameBinding(
                  source: _androidFrameSource,
                  resourceDigest: source.key.digest,
                )
              : (Platform.isIOS &&
                    widget.useRangeProxy &&
                    _enableIosFeedFrameEvidence)
              ? BrightonFrameBinding(
                  source: _iosFrameSource,
                  resourceDigest: source.key.digest,
                )
              : null,
          cacheAdapter: widget.useRangeProxy
              ? RangeVideoCacheAdapter(
                  source: source,
                  loader: widget.loader,
                  proxy: widget.proxy,
                )
              : null,
        );
      },
    );
    _pool.addListener(_onPoolChanged);
    unawaited(_loadFeedItems());
  }

  List<DouyinFeedItem> _buildPageItems(int pageIndex) {
    final samples = _sourceSamples;
    final baseOffset = pageIndex * samples.length;
    return [
      for (var i = 0; i < samples.length; i++)
        DouyinFeedItem.fromSample(
          pageIndex == 0
              ? samples[i]
              : VideoSample(
                  id: '${samples[i].id}-p${pageIndex + 1}',
                  title: '${samples[i].title} #${pageIndex + 1}',
                  url: samples[i].url,
                  posterUrl: samples[i].posterUrl,
                  posterAsset: samples[i].posterAsset,
                  etag: samples[i].etag,
                  contentLength: samples[i].contentLength,
                ),
          baseOffset + i,
        ),
    ];
  }

  Future<void> _loadFeedItems() async {
    List<VideoSample> samples;
    try {
      final raw = await rootBundle.loadString('assets/feed_samples.json');
      samples = decodeVideoSamples(raw);
    } catch (_) {
      samples = widget.fallbackSamples;
    }
    if (samples.isEmpty) samples = defaultNetworkDemoSamples;
    if (!mounted || _closing) return;
    _sourceSamples = samples;
    _loadedPages = 1;
    final loaded = _buildPageItems(0);
    await _pool.setItems(loaded, initialIndex: widget.initialIndex);
    if (mounted) setState(() => _loadingFeed = false);
  }

  Future<void> _handleRefresh() async {
    await Future<void>.delayed(const Duration(milliseconds: 550));
    if (!mounted || _closing || _sourceSamples.isEmpty) return;
    if (_sourceSamples.length > 1) {
      _sourceSamples = [..._sourceSamples.skip(1), _sourceSamples.first];
    }
    _loadedPages = 1;
    await _pool.setItems(_buildPageItems(0), initialIndex: 0);
    if (mounted) setState(() {});
  }

  Future<void> _handleLoadMore() async {
    if (!_hasMorePages || _sourceSamples.isEmpty) return;
    await Future<void>.delayed(const Duration(milliseconds: 600));
    if (!mounted || _closing) return;
    final nextPage = _loadedPages;
    _loadedPages++;
    _pool.appendItems(_buildPageItems(nextPage));
    if (mounted) setState(() {});
  }

  void _onPoolChanged() {
    if (!mounted) return;
    final playing = _pool.activeController?.isPlaying ?? false;
    if (playing && !_discRotation.isAnimating) {
      _discRotation.repeat();
    } else if (!playing && _discRotation.isAnimating) {
      _discRotation.stop();
    }
    setState(() {});
  }

  void _togglePlayPause() {
    final player = _pool.activeController;
    if (player == null || player.hasError) return;
    unawaited(BrightonPlayerActions.togglePlayPause(player));
  }

  void _handleDoubleTapLike(Offset localPosition, String id) {
    unawaited(HapticFeedback.lightImpact());
    _heartBurstTimer?.cancel();
    setState(() {
      _likedIds.add(id);
      _heartBurstPosition = localPosition;
      _heartBurstVisible = true;
      _heartBurstId++;
    });
    _heartBurstTimer = Timer(const Duration(milliseconds: 650), () {
      if (mounted) setState(() => _heartBurstVisible = false);
    });
  }

  void _startLongPressBoost() {
    final player = _pool.activeController;
    if (player == null || !player.isInitialized || !player.isPlayRequested) {
      return;
    }
    _speedBeforeBoost = player.playbackSpeed;
    unawaited(HapticFeedback.lightImpact());
    setState(() => _longPressBoosting = true);
    unawaited(player.setPlaybackSpeed(2.0));
  }

  void _endLongPressBoost() {
    if (!_longPressBoosting) return;
    setState(() => _longPressBoosting = false);
    final player = _pool.activeController;
    if (player != null && !player.isDisposed) {
      unawaited(player.setPlaybackSpeed(_speedBeforeBoost));
    }
  }

  Future<void> _exit() async {
    if (_closing) return;
    setState(() => _closing = true);
    var released = false;
    try {
      await WidgetsBinding.instance.endOfFrame;
      _pool.removeListener(_onPoolChanged);
      await _pool.close();
      released = true;
    } catch (_) {}
    if (mounted) Navigator.of(context).pop(released);
  }

  void _openCommentsSheet(DouyinFeedItem item) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF161820),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (context) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white24,
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                widget.l10n.feedCommentsHeader(
                  item.comments,
                  item.sample.title,
                ),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 14),
              _MockCommentRow(
                user: 'Lin',
                text: widget.l10n.feedMockComment1,
                time: widget.l10n.feedTime1,
              ),
              const SizedBox(height: 12),
              _MockCommentRow(
                user: 'Alex',
                text: widget.l10n.feedMockComment2,
                time: widget.l10n.feedTime2,
              ),
              const SizedBox(height: 16),
            ],
          ),
        ),
      ),
    );
  }

  void _setDiagnosticsEnabled(bool enabled) {
    if (_showDiagnostics == enabled) return;
    setState(() => _showDiagnostics = enabled);
    if (enabled) {
      _rangeTraceLog ??= RangeLoadTraceLog(
        widget.loader.events,
        labelForDigest: (digest) {
          for (final item in _pool.items) {
            if (item.sample.toDemoSource().key.digest == digest) {
              return item.sample.id;
            }
          }
          return digest.length > 8 ? digest.substring(0, 8) : digest;
        },
        onLine: debugPrint,
      );
    } else {
      unawaited(_rangeTraceLog?.close());
      _rangeTraceLog = null;
    }
  }

  @override
  void dispose() {
    unawaited(_rangeTraceLog?.close());
    _rangeTraceLog = null;
    _heartBurstTimer?.cancel();
    _discRotation.dispose();
    if (!_closing) {
      _pool.removeListener(_onPoolChanged);
      unawaited(_pool.close());
    }
    super.dispose();
  }

  static String _formatCount(int count) {
    if (count >= 10000) return '${(count / 10000).toStringAsFixed(1)}w';
    if (count >= 1000) return '${(count / 1000).toStringAsFixed(1)}k';
    return '$count';
  }

  @override
  Widget build(BuildContext context) {
    final topInset = MediaQuery.viewPaddingOf(context).top;
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;

    return PopScope<bool>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_exit());
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            if (_loadingFeed)
              const Center(
                child: CircularProgressIndicator(color: Colors.white),
              )
            else
              BrightonPrewarmFeedView<DouyinFeedItem>(
                pool: _pool,
                fit: _videoFit,
                posterUrlBuilder: (item) => item.sample.posterUrl,
                posterAssetBuilder: (item) => item.sample.posterAsset,
                onPerfEvent: _showDiagnostics
                    ? (event) => debugPrint(event.formatLogLine())
                    : null,
                onRefresh: _handleRefresh,
                onLoadMore: _handleLoadMore,
                hasMore: _hasMorePages,
                fadeOverlayWhileScrolling: true,
                onScrollingChanged: (scrolling) {
                  if (mounted && _isScrollingFeed != scrolling) {
                    setState(() => _isScrollingFeed = scrolling);
                  }
                },
                onPullProgressChanged: (progress) {
                  if (mounted && (_pullProgress - progress).abs() > 0.02) {
                    setState(() => _pullProgress = progress);
                  }
                },
                pullToRefreshLabel: widget.l10n.isZh
                    ? '下拉刷新推荐'
                    : 'Pull to refresh',
                releaseToRefreshLabel: widget.l10n.isZh
                    ? '松手立即刷新'
                    : 'Release to refresh',
                refreshingLabel: widget.l10n.isZh ? '正在刷新...' : 'Refreshing...',
                loadingMoreLabel: widget.l10n.isZh
                    ? '正在加载更多视频...'
                    : 'Loading more videos...',
                noMoreLabel: widget.l10n.isZh ? '已经到底了' : 'No more videos',
                onPageChanged: (_) => setState(() {
                  _longPressBoosting = false;
                  _isScrubbingTimeline = false;
                }),
                overlayBuilder: (context, item, index, player, isActive) =>
                    _buildDouyinOverlay(
                      item: item,
                      index: index,
                      isActive: isActive,
                      player: player,
                      bottomInset: bottomInset,
                    ),
              ),
            Positioned(
              top: topInset + 8,
              left: 12,
              right: 12,
              child: IgnorePointer(
                ignoring:
                    _isScrollingFeed ||
                    _isScrubbingTimeline ||
                    _pullProgress > 0.15,
                child: AnimatedOpacity(
                  opacity:
                      (_isScrollingFeed ||
                          _isScrubbingTimeline ||
                          _pullProgress > 0.15)
                      ? 0.0
                      : 1.0,
                  duration: Duration(
                    milliseconds: (_isScrollingFeed || _isScrubbingTimeline)
                        ? 120
                        : 220,
                  ),
                  curve: Curves.easeOutCubic,
                  child: Row(
                    children: [
                      SpringTapButton(
                        onTap: _exit,
                        child: const FrostedGlassPill(
                          width: 34,
                          height: 34,
                          child: Center(
                            child: Icon(
                              Icons.arrow_back_ios_new_rounded,
                              color: Colors.white,
                              size: 16,
                            ),
                          ),
                        ),
                      ),
                      const Spacer(),
                      _buildTopTab(widget.l10n.feedTabFollowing, 0),
                      const SizedBox(width: 18),
                      _buildTopTab(widget.l10n.feedTabForYou, 1),
                      const Spacer(),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SpringTapButton(
                            onTap: () =>
                                _setDiagnosticsEnabled(!_showDiagnostics),
                            child: FrostedGlassPill(
                              width: 34,
                              height: 34,
                              child: Center(
                                child: Icon(
                                  Icons.analytics_outlined,
                                  color: _showDiagnostics
                                      ? const Color(0xFF64D2FF)
                                      : Colors.white,
                                  size: 17,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          SpringTapButton(
                            onTap: () => setState(
                              () => _videoFit = _videoFit == BoxFit.contain
                                  ? BoxFit.cover
                                  : BoxFit.contain,
                            ),
                            child: FrostedGlassPill(
                              width: 34,
                              height: 34,
                              child: Center(
                                child: Icon(
                                  _videoFit == BoxFit.contain
                                      ? Icons.fit_screen_rounded
                                      : Icons.crop_free_rounded,
                                  color: Colors.white,
                                  size: 17,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          SpringTapButton(
                            onTap: _pool.toggleMute,
                            child: FrostedGlassPill(
                              width: 34,
                              height: 34,
                              child: Center(
                                child: Icon(
                                  _pool.isMuted
                                      ? Icons.volume_off_rounded
                                      : Icons.volume_up_rounded,
                                  color: Colors.white,
                                  size: 17,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (_showDiagnostics && _pool.activeController != null)
              BrightonDiagnosticsOverlay(
                controller: _pool.activeController!,
                visible: _showDiagnostics,
                margin: EdgeInsets.fromLTRB(12, topInset + 52, 12, 12),
                cacheStatsLoader: widget.loader.cache is FileSpanCache
                    ? (widget.loader.cache as FileSpanCache).stats
                    : null,
                l2WarmSlotCount: _pool.warmSlotCount,
                l1PrefetchedCount: _pool.prefetchedIndices.length,
                l1ActivePrefetchIndex: _pool.activePrefetchIndex,
                isMemoryDegraded: _pool.isMemoryDegraded,
              ),
            LongPressSpeedPill(
              visible: _longPressBoosting,
              speed: 2.0,
              topInset: topInset + 50,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopTab(String label, int index) {
    final selected = _topTabIndex == index;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => _topTabIndex = index),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(
              color: selected ? Colors.white : Colors.white60,
              fontSize: selected ? 16 : 15,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              shadows: const [Shadow(color: Colors.black54, blurRadius: 6)],
            ),
          ),
          const SizedBox(height: 4),
          AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
            width: selected ? 20 : 0,
            height: 2.5,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(999),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDouyinOverlay({
    required DouyinFeedItem item,
    required int index,
    required bool isActive,
    required BrightonVideoController? player,
    required double bottomInset,
  }) {
    final id = item.sample.id;
    final liked = _likedIds.contains(id);
    final bookmarked = _bookmarkedIds.contains(id);
    final followed = _followedAuthors.contains(item.author);
    Offset? doubleTapPos;

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: isActive ? _togglePlayPause : null,
      onDoubleTapDown: (details) => doubleTapPos = details.localPosition,
      onDoubleTap: isActive
          ? () =>
                _handleDoubleTapLike(doubleTapPos ?? const Offset(180, 320), id)
          : null,
      onLongPressStart: isActive ? (_) => _startLongPressBoost() : null,
      onLongPressEnd: isActive ? (_) => _endLongPressBoost() : null,
      onLongPressCancel: isActive ? _endLongPressBoost : null,
      child: Stack(
        fit: StackFit.expand,
        children: [
          const IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: [0.0, 0.16, 0.65, 1.0],
                  colors: [
                    Color(0x66000000),
                    Color(0x00000000),
                    Color(0x00000000),
                    Color(0xB8000000),
                  ],
                ),
              ),
            ),
          ),
          if (isActive && player != null)
            AnimatedBuilder(
              animation: player.presentation,
              builder: (context, _) {
                if (player.hasError) {
                  return Center(
                    child: SpringTapButton(
                      onTap: () => _pool.retry(index),
                      child: const FrostedGlassPill(
                        width: 46,
                        height: 46,
                        child: Center(
                          child: Icon(
                            Icons.refresh_rounded,
                            color: Colors.white,
                            size: 24,
                          ),
                        ),
                      ),
                    ),
                  );
                }
                final visual = BrightonFeedPageVisualState.maybeOf(context);
                final waitingInit = !player.isInitialized;
                final waitingBuffer =
                    player.isInitialized &&
                    player.isBuffering &&
                    player.isPlayRequested;
                final waitingUnrenderedSeek =
                    player.isInitialized &&
                    player.hasUnrenderedSeek &&
                    player.isPlayRequested;
                final waitingRestoreWithoutSnapshot =
                    visual?.isWaitingForTargetFrame == true &&
                    visual?.hasMatchingSnapshot != true &&
                    player.isPlayRequested;
                if (waitingInit ||
                    waitingBuffer ||
                    waitingUnrenderedSeek ||
                    waitingRestoreWithoutSnapshot) {
                  final bgRecovering = _pool.isRecoveringFromBackground;
                  final hasRestoredSnapshot =
                      visual?.hasMatchingSnapshot == true;
                  final pageRestoring =
                      !bgRecovering &&
                      hasRestoredSnapshot &&
                      _pool.activeRestoreTargetPosition != null;
                  final recovering = bgRecovering || pageRestoring;
                  return DebouncedFeedLoadingSpinner(
                    key: ValueKey(
                      'feed-spinner-$id-${bgRecovering ? 'bg' : (pageRestoring ? 'restore' : 'normal')}',
                    ),
                    isRecovering: recovering,
                    delay: recovering
                        ? feedRecoverySpinnerDelay
                        : (waitingInit || waitingRestoreWithoutSnapshot)
                        ? feedInitialSpinnerDelay
                        : feedBufferingSpinnerDelay,
                  );
                }
                final paused = !player.isPlayRequested && !player.isCompleted;
                return IgnorePointer(
                  child: Center(
                    child: AnimatedScale(
                      scale: paused ? 1.0 : 1.35,
                      duration: const Duration(milliseconds: 180),
                      curve: Curves.easeOutCubic,
                      child: AnimatedOpacity(
                        opacity: paused ? 0.85 : 0.0,
                        duration: const Duration(milliseconds: 160),
                        child: const Icon(
                          Icons.play_arrow_rounded,
                          color: Colors.white,
                          size: 64,
                          shadows: [
                            Shadow(color: Colors.black45, blurRadius: 14),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          if (isActive && _heartBurstPosition != null)
            _DoubleTapHeartBurst(
              visible: _heartBurstVisible,
              position: _heartBurstPosition!,
              pulseId: _heartBurstId,
            ),
          Positioned(
            right: 12,
            bottom: bottomInset + 36,
            child: IgnorePointer(
              ignoring: _isScrubbingTimeline,
              child: AnimatedOpacity(
                opacity: _isScrubbingTimeline ? 0.0 : 1.0,
                duration: Duration(
                  milliseconds: _isScrubbingTimeline ? 120 : 200,
                ),
                curve: Curves.easeOutCubic,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _AuthorAvatarAction(
                      author: item.author,
                      followed: followed,
                      onTap: () => setState(() {
                        if (followed) {
                          _followedAuthors.remove(item.author);
                        } else {
                          _followedAuthors.add(item.author);
                        }
                      }),
                    ),
                    const SizedBox(height: 18),
                    _RailActionButton(
                      icon: Icons.favorite_rounded,
                      color: liked ? const Color(0xFFFF2C55) : Colors.white,
                      count: _formatCount(item.likes + (liked ? 1 : 0)),
                      onTap: () => setState(() {
                        if (liked) {
                          _likedIds.remove(id);
                        } else {
                          _likedIds.add(id);
                        }
                      }),
                    ),
                    const SizedBox(height: 16),
                    _RailActionButton(
                      icon: Icons.mode_comment_rounded,
                      color: Colors.white,
                      count: _formatCount(item.comments),
                      onTap: () => _openCommentsSheet(item),
                    ),
                    const SizedBox(height: 16),
                    _RailActionButton(
                      icon: Icons.bookmark_rounded,
                      color: bookmarked
                          ? const Color(0xFFFFD666)
                          : Colors.white,
                      count: _formatCount(
                        item.bookmarks + (bookmarked ? 1 : 0),
                      ),
                      onTap: () => setState(() {
                        if (bookmarked) {
                          _bookmarkedIds.remove(id);
                        } else {
                          _bookmarkedIds.add(id);
                        }
                      }),
                    ),
                    const SizedBox(height: 16),
                    _RailActionButton(
                      icon: Icons.share_rounded,
                      color: Colors.white,
                      count: _formatCount(item.shares),
                      onTap: () {
                        ScaffoldMessenger.of(context)
                          ..hideCurrentSnackBar()
                          ..showSnackBar(
                            SnackBar(
                              content: Text(
                                widget.l10n.feedCopiedLink(item.sample.title),
                              ),
                              duration: const Duration(milliseconds: 1100),
                            ),
                          );
                      },
                    ),
                    const SizedBox(height: 18),
                    AnimatedBuilder(
                      animation: _discRotation,
                      builder: (_, child) => Transform.rotate(
                        angle: _discRotation.value * 2 * math.pi,
                        child: child,
                      ),
                      child: Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: const SweepGradient(
                            colors: [
                              Color(0xFF2B2D36),
                              Color(0xFF14151B),
                              Color(0xFF393C47),
                              Color(0xFF14151B),
                            ],
                          ),
                          border: Border.all(color: Colors.white24, width: 1.5),
                        ),
                        child: Center(
                          child: Container(
                            width: 14,
                            height: 14,
                            decoration: const BoxDecoration(
                              shape: BoxShape.circle,
                              color: Color(0xFFFF2C55),
                            ),
                            child: const Center(
                              child: Icon(
                                Icons.music_note_rounded,
                                color: Colors.white,
                                size: 9,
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
          Positioned(
            left: 14,
            right: 76,
            bottom: bottomInset + 32,
            child: IgnorePointer(
              child: AnimatedOpacity(
                opacity: _isScrubbingTimeline ? 0.0 : 1.0,
                duration: Duration(
                  milliseconds: _isScrubbingTimeline ? 120 : 200,
                ),
                curve: Curves.easeOutCubic,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          item.author,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 15.5,
                            fontWeight: FontWeight.w700,
                            shadows: [
                              Shadow(color: Colors.black54, blurRadius: 6),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0x4D000000),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            '${index + 1}/${_pool.items.length}',
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      item.description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xF0FFFFFF),
                        fontSize: 13.5,
                        height: 1.35,
                        shadows: [Shadow(color: Colors.black54, blurRadius: 6)],
                      ),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      item.tags.join('  '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        shadows: [Shadow(color: Colors.black54, blurRadius: 6)],
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        const Icon(
                          Icons.music_note_rounded,
                          color: Colors.white,
                          size: 14,
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            item.musicTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 12,
                              shadows: [
                                Shadow(color: Colors.black54, blurRadius: 6),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (isActive && player != null)
            Positioned(
              left: 12,
              right: 12,
              bottom: bottomInset + 2,
              child: AnimatedBuilder(
                animation: player,
                builder: (context, _) {
                  final visual = BrightonFeedPageVisualState.maybeOf(context);
                  final restorePos = _pool.pendingRestorePosition;
                  final restoreDur = _pool.pendingRestoreDuration;
                  final effectiveDuration = player.duration > Duration.zero
                      ? player.duration
                      : (restoreDur ?? Duration.zero);
                  final waitingRestore =
                      visual?.isWaitingForTargetFrame == true;
                  final hasMidSnapshot =
                      visual?.hasMatchingSnapshot == true &&
                      (visual?.snapshotPosition ?? Duration.zero) >
                          Duration.zero;
                  final Duration displayPosition;
                  final Duration displayBuffered;
                  if (waitingRestore) {
                    if (hasMidSnapshot) {
                      displayPosition =
                          visual!.snapshotPosition ??
                          restorePos ??
                          player.renderedPosition;
                      displayBuffered = player.duration > Duration.zero
                          ? player.bufferedDuration
                          : Duration.zero;
                    } else {
                      // Intro/poster is still on screen while target frame loads:
                      // keep normal playback progress honest at 0 instead of 46%.
                      displayPosition = Duration.zero;
                      displayBuffered = Duration.zero;
                    }
                  } else if (player.hasUnrenderedSeek) {
                    // Keep the seek bar anchored to the user's seek target
                    // while the seeked frame loads/buffers instead of snapping
                    // back to the pre-seek rendered position.
                    displayPosition =
                        player.pendingSeekTarget ?? player.position;
                    displayBuffered = Duration.zero;
                  } else {
                    displayPosition = player.position;
                    displayBuffered = player.bufferedDuration;
                  }
                  return InteractivePlayerSeekBar(
                    position: displayPosition,
                    duration: effectiveDuration,
                    buffered: displayBuffered,
                    onSeek: (target) => unawaited(player.seekTo(target)),
                    activeColor: Colors.white,
                    bufferedColor: const Color(0x4DFFFFFF),
                    trackColor: const Color(0x26FFFFFF),
                    thumbColor: Colors.white,
                    trackHeight: 1.8,
                    draggingTrackHeight: 5.5,
                    thumbRadius: 0.0,
                    draggingThumbRadius: 6.5,
                    touchHeight: 34.0,
                    showDragTimeOverlay: true,
                    onDragStateChanged: (dragging) {
                      if (mounted && _isScrubbingTimeline != dragging) {
                        setState(() => _isScrubbingTimeline = dragging);
                      }
                    },
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

class _AuthorAvatarAction extends StatelessWidget {
  const _AuthorAvatarAction({
    required this.author,
    required this.followed,
    required this.onTap,
  });

  final String author;
  final bool followed;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final initial = author.length > 1 ? author.substring(1, 2) : 'B';
    return SpringTapButton(
      onTap: onTap,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.bottomCenter,
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: const Color(0xFF262A36),
              border: Border.all(color: Colors.white, width: 1.5),
            ),
            child: Center(
              child: Text(
                initial,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
          Positioned(
            bottom: -7,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              width: 18,
              height: 18,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: followed ? Colors.white : const Color(0xFFFF2C55),
              ),
              child: Center(
                child: Icon(
                  followed ? Icons.check_rounded : Icons.add_rounded,
                  color: followed ? const Color(0xFFFF2C55) : Colors.white,
                  size: 13,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _RailActionButton extends StatelessWidget {
  const _RailActionButton({
    required this.icon,
    required this.color,
    required this.count,
    required this.onTap,
  });

  final IconData icon;
  final Color color;
  final String count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return SpringTapButton(
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            icon,
            color: color,
            size: 30,
            shadows: const [Shadow(color: Colors.black45, blurRadius: 8)],
          ),
          const SizedBox(height: 3),
          Text(
            count,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              shadows: [Shadow(color: Colors.black54, blurRadius: 4)],
            ),
          ),
        ],
      ),
    );
  }
}

class _DoubleTapHeartBurst extends StatefulWidget {
  const _DoubleTapHeartBurst({
    required this.visible,
    required this.position,
    required this.pulseId,
  });

  final bool visible;
  final Offset position;
  final int pulseId;

  @override
  State<_DoubleTapHeartBurst> createState() => _DoubleTapHeartBurstState();
}

class _DoubleTapHeartBurstState extends State<_DoubleTapHeartBurst>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 620),
  );

  @override
  void didUpdateWidget(covariant _DoubleTapHeartBurst oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible && widget.pulseId != oldWidget.pulseId) {
      _anim.forward(from: 0.0);
    }
  }

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible) return const SizedBox.shrink();
    return IgnorePointer(
      child: AnimatedBuilder(
        animation: _anim,
        builder: (context, _) {
          final t = _anim.value;
          final scale = t < 0.25
              ? 0.4 + 0.9 * (t / 0.25)
              : t < 0.55
              ? 1.3 - 0.2 * ((t - 0.25) / 0.3)
              : 1.1 + 0.35 * ((t - 0.55) / 0.45);
          final opacity = t < 0.55
              ? 1.0
              : (1.0 - (t - 0.55) / 0.45).clamp(0.0, 1.0);
          final dy = -48.0 * Curves.easeOutCubic.transform(t);
          return Stack(
            children: [
              Positioned(
                left: widget.position.dx - 40,
                top: widget.position.dy - 40 + dy,
                child: Opacity(
                  opacity: opacity,
                  child: Transform.rotate(
                    angle: (widget.pulseId.isEven ? 1 : -1) * 0.16,
                    child: Transform.scale(
                      scale: scale,
                      child: const Icon(
                        Icons.favorite_rounded,
                        color: Color(0xFFFF2C55),
                        size: 80,
                        shadows: [
                          Shadow(color: Colors.black38, blurRadius: 16),
                        ],
                      ),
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

class _MockCommentRow extends StatelessWidget {
  const _MockCommentRow({
    required this.user,
    required this.text,
    required this.time,
  });

  final String user;
  final String text;
  final String time;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CircleAvatar(
          radius: 14,
          backgroundColor: const Color(0xFF2D3140),
          child: Text(
            user.substring(0, 1),
            style: const TextStyle(color: Colors.white, fontSize: 12),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '$user · $time',
                style: const TextStyle(color: Colors.white54, fontSize: 11.5),
              ),
              const SizedBox(height: 3),
              Text(
                text,
                style: const TextStyle(color: Colors.white, fontSize: 13.5),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Debounce delays for the Douyin feed demo loading spinner.
const Duration feedInitialSpinnerDelay = Duration(milliseconds: 250);
const Duration feedBufferingSpinnerDelay = Duration(milliseconds: 350);
const Duration feedRecoverySpinnerDelay = Duration(milliseconds: 2200);

/// Delays revealing the loading spinner so brief transient buffering blips or
/// short foreground recoveries (<= ~2s) over a preserved frame never flash.
@visibleForTesting
class DebouncedFeedLoadingSpinner extends StatefulWidget {
  const DebouncedFeedLoadingSpinner({
    super.key,
    required this.delay,
    this.isRecovering = false,
  });

  final Duration delay;
  final bool isRecovering;

  @override
  State<DebouncedFeedLoadingSpinner> createState() =>
      _DebouncedFeedLoadingSpinnerState();
}

class _DebouncedFeedLoadingSpinnerState
    extends State<DebouncedFeedLoadingSpinner>
    with WidgetsBindingObserver {
  Timer? _timer;
  bool _visible = false;
  bool _inBackground = false;

  bool _isBackgroundState(AppLifecycleState? state) =>
      state == AppLifecycleState.inactive ||
      state == AppLifecycleState.paused ||
      state == AppLifecycleState.hidden;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _inBackground = _isBackgroundState(WidgetsBinding.instance.lifecycleState);
    if (!_inBackground) {
      _schedule();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isBackgroundState(state)) {
      _inBackground = true;
      _timer?.cancel();
      _timer = null;
      if (_visible && mounted) {
        setState(() => _visible = false);
      } else {
        _visible = false;
      }
      return;
    }
    if (state == AppLifecycleState.resumed) {
      _inBackground = false;
      if (_visible && mounted) {
        setState(() => _visible = false);
      } else {
        _visible = false;
      }
      _schedule();
    }
  }

  @override
  void didUpdateWidget(covariant DebouncedFeedLoadingSpinner oldWidget) {
    super.didUpdateWidget(oldWidget);
    final enteredRecovery = !oldWidget.isRecovering && widget.isRecovering;
    final extendedDelay = widget.delay > oldWidget.delay;
    if (enteredRecovery || extendedDelay) {
      _timer?.cancel();
      _timer = null;
      if (_visible && mounted) {
        setState(() => _visible = false);
      } else {
        _visible = false;
      }
      if (!_inBackground) _schedule();
      return;
    }
    if (!_visible && oldWidget.delay != widget.delay && !_inBackground) {
      _schedule();
    }
  }

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(widget.delay, () {
      if (mounted && !_inBackground) setState(() => _visible = true);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Center(
        child: AnimatedOpacity(
          opacity: _visible ? 1.0 : 0.0,
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          child: const SizedBox(
            width: 28,
            height: 28,
            child: CircularProgressIndicator(
              color: Colors.white70,
              strokeWidth: 2.2,
            ),
          ),
        ),
      ),
    );
  }
}
