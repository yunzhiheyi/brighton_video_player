import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:brighton_video_player/brighton_feed.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'video_samples.dart';
import 'feed_route_observer.dart';

/// The same public component used by the host app. Sample metadata pagination is
/// local; replace loadPage with the business API without changing this widget.
class NativeFeedDemoPage extends StatefulWidget {
  const NativeFeedDemoPage({
    super.key,
    required this.samples,
    required this.playback,
    required this.snapshot,
    required this.disableL3,
    this.initialIndex = 0,
    this.loadPage,
    this.routeObserver,
  });
  final List<VideoSample> samples;
  final BrightonFeedPlayback playback;
  final Future<void> Function() snapshot, disableL3;
  final int initialIndex;
  final BrightonFeedLoader<VideoSample>? loadPage;
  final RouteObserver<PageRoute<dynamic>>? routeObserver;
  @override
  State<NativeFeedDemoPage> createState() => _NativeFeedDemoPageState();
}

class _NativeFeedDemoPageState extends State<NativeFeedDemoPage>
    with RouteAware {
  late final BrightonFeedController<VideoSample> _feed;
  RouteObserver<PageRoute<dynamic>>? _observer;
  PageRoute<dynamic>? _route;
  bool _closing = false, _allowPop = false, _copied = false;
  Timer? _feedback;
  String? _releaseError;
  @override
  void initState() {
    super.initState();
    _feed = BrightonFeedController<VideoSample>(
      playback: widget.playback,
      initialIndex: widget.initialIndex,
      itemId: (item) => item.id,
      mediaBuilder: (item) {
        if (item.contentLength == null) {
          throw StateError('Missing media descriptor');
        }
        return BrightonFeedMedia(
          source: item.toDemoSource(),
          contentLength: item.contentLength!,
        );
      },
      loadPage:
          widget.loadPage ??
          (request) async {
            final start = request.isRefresh ? 0 : request.cursor as int;
            final count = request.isRefresh
                ? math.max(5, widget.initialIndex + 1)
                : 5;
            final end = math.min(start + count, widget.samples.length);
            return BrightonFeedPage(
              items: widget.samples.sublist(start, end),
              hasMore: end < widget.samples.length,
              nextCursor: end,
            );
          },
    );
    _feed.addListener(_changed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _subscribeRoute();
  }

  @override
  void didUpdateWidget(covariant NativeFeedDemoPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.routeObserver != widget.routeObserver) _subscribeRoute();
  }

  void _subscribeRoute() {
    final route = ModalRoute.of(context);
    final observer = widget.routeObserver ?? feedRouteObserver;
    if (identical(observer, _observer) && identical(route, _route)) return;
    _observer?.unsubscribe(this);
    _observer = observer;
    _route = route is PageRoute<dynamic> ? route : null;
    if (_route != null) observer.subscribe(this, _route!);
  }

  @override
  void didPushNext() {
    if (!_feed.closed) unawaited(_feed.suspend());
  }

  @override
  void didPopNext() {
    if (!_feed.closed) unawaited(_feed.foreground());
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _copy() async {
    try {
      await widget.snapshot();
      await Clipboard.setData(
        ClipboardData(text: jsonEncode(_feed.diagnostics)),
      );
      if (!mounted) return;
      _feedback?.cancel();
      setState(() => _copied = true);
      _feedback = Timer(const Duration(seconds: 2), () {
        if (mounted) setState(() => _copied = false);
      });
    } catch (_) {
      /* Export never changes playback. */
    }
  }

  Future<void> _back() async {
    if (_closing) return;
    setState(() => _closing = true);
    try {
      await _feed.close();
      if (!mounted) return;
      setState(() => _allowPop = true);
      await WidgetsBinding.instance.endOfFrame;
      if (mounted) Navigator.of(context).pop(true);
    } catch (_) {
      if (mounted) {
        setState(() {
          _closing = false;
          _releaseError = '退出失败，请重启演示';
        });
      }
    }
  }

  @override
  void dispose() {
    _observer?.unsubscribe(this);
    _feedback?.cancel();
    _feed.removeListener(_changed);
    _feed.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _allowPop,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) unawaited(_back());
    },
    child: Theme(
      data: Theme.of(context).copyWith(
        colorScheme: Theme.of(context).colorScheme.copyWith(
          primary: const Color(0xfff2f2f4),
          onSurface: const Color(0xfff2f2f4),
        ),
        sliderTheme: SliderTheme.of(context).copyWith(
          activeTrackColor: const Color(0xfff2f2f4),
          inactiveTrackColor: const Color(0x24ffffff),
          thumbColor: const Color(0xfff2f2f4),
          overlayColor: const Color(0x14ffffff),
        ),
        progressIndicatorTheme: const ProgressIndicatorThemeData(
          color: Color(0xfff2f2f4),
          linearTrackColor: Color(0x24ffffff),
        ),
      ),
      child: Scaffold(
        backgroundColor: Colors.black,
        extendBodyBehindAppBar: true,
        appBar: AppBar(
          backgroundColor: const Color(0xff101114),
          surfaceTintColor: Colors.transparent,
          title: const Text(
            '房源视频',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w500),
          ),
          leading: IconButton(
            onPressed: _closing ? null : _back,
            icon: const Icon(Icons.arrow_back),
          ),
          actions: [
            IconButton(
              tooltip: '复制接管记录',
              onPressed: _closing ? null : _copy,
              icon: Icon(_copied ? Icons.check : Icons.receipt_long_outlined),
            ),
            PopupMenuButton<String>(
              tooltip: '更多',
              onSelected: (_) async {
                try {
                  await widget.disableL3();
                } catch (_) {
                  /* Preserve current owner. */
                }
              },
              itemBuilder: (_) => [
                PopupMenuItem(
                  value: 'data',
                  enabled: !_closing,
                  child: const Text('降为数据预载'),
                ),
              ],
            ),
          ],
        ),
        body: SafeArea(
          child: BrightonFeedView<VideoSample>(
            controller: _feed,
            posterBuilder: (context, item) => item.posterUrl == null
                ? const SizedBox.expand()
                : Image.network(
                    item.posterUrl!,
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) => const SizedBox.expand(),
                    excludeFromSemantics: true,
                  ),
            overlayBuilder: (context, item, index) => Stack(
              children: [
                Positioned(
                  top: 72,
                  right: 20,
                  child: IgnorePointer(
                    child: Text(
                      '${index + 1} / ${widget.loadPage == null ? widget.samples.length : _feed.items.length}',
                      key: ValueKey('native-feed-title-$index'),
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.white54,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: 20,
                  right: 20,
                  bottom: 96,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: IgnorePointer(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'Housebell · 房源视频',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.white54,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                item.title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 20,
                                  height: 1.3,
                                  fontWeight: FontWeight.w500,
                                  color: Colors.white,
                                ),
                              ),
                              if (_releaseError != null)
                                Padding(
                                  padding: const EdgeInsets.only(top: 8),
                                  child: Text(
                                    _releaseError!,
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: Colors.white70,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 16),
                      if (index == _feed.index)
                        IconButton.filledTonal(
                          key: const ValueKey('native-feed-play-toggle'),
                          tooltip: widget.playback.playingIntent ? '暂停' : '播放',
                          style: IconButton.styleFrom(
                            backgroundColor: const Color(0x14ffffff),
                            foregroundColor: Colors.white,
                            minimumSize: const Size(48, 48),
                          ),
                          onPressed: _closing || _feed.closed
                              ? null
                              : () async {
                                  try {
                                    await _feed.setPlaying(
                                      !widget.playback.playingIntent,
                                    );
                                  } catch (_) {
                                    /* Native diagnostics retain the failure. */
                                  }
                                },
                          icon: Icon(
                            widget.playback.playingIntent
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            size: 24,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
