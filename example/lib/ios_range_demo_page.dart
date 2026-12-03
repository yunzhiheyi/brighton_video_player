import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart' show VideoViewType;

import 'video_samples.dart';

/// Separate native-cache experiment. No Dart prefetcher or HTTP proxy runs here.
class IOSRangeDemoPage extends StatefulWidget {
  const IOSRangeDemoPage({super.key, required this.sample});
  final VideoSample sample;
  @override
  State<IOSRangeDemoPage> createState() => _IOSRangeDemoPageState();
}

class _IOSRangeDemoPageState extends State<IOSRangeDemoPage>
    with WidgetsBindingObserver {
  BrightonIOSRangeLease? _lease;
  BrightonVideoController? _player;
  BrightonIOSRangePrefetch? _prefetch;
  BrightonIOSPrerollTask? _preroll;
  String? _prerollOutcome;
  Future<void>? _closeFuture;
  BrightonIOSRangeStats? _stats;
  bool _busy = false, _closing = false, _allowPop = false, _foreground = true;
  String _message = '先预取，再播放，可查看播放器实际读取的缓存字节。';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) {
      unawaited(_prefetch?.cancel());
      unawaited(_preroll?.cancel());
      _prerollOutcome = null;
      unawaited(_player?.pause());
    }
  }

  Future<BrightonIOSRangeLease> _source() async {
    final size = widget.sample.contentLength;
    if (size == null) throw StateError('Missing media descriptor');
    final lease = _lease ??= await BrightonIOSRangeCache().register(
      widget.sample.toDemoSource(),
      contentLength: size,
    );
    if (_closing) {
      await lease.release();
      throw StateError('Page closing');
    }
    return lease;
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy || _closing) return;
    setState(() {
      _busy = true;
      _prerollOutcome = null;
    });
    try {
      await action();
      if (!_closing) _stats = await _lease?.stats();
      if (mounted && !_closing) setState(() => _message = '操作完成');
    } catch (_) {
      if (mounted && !_closing) setState(() => _message = '操作未完成：请检查素材配置或重试。');
    } finally {
      if (mounted && !_closing) setState(() => _busy = false);
    }
  }

  Future<void> _warm() async {
    final source = await _source();
    final task = _prefetch = source.prefetch(
      length: min(256 * 1024, source.contentLength),
    );
    if (mounted && !_closing) setState(() {});
    try {
      await task.done;
    } finally {
      if (identical(_prefetch, task)) _prefetch = null;
    }
  }

  Future<BrightonVideoController> _readyPlayer() async {
    final source = await _source();
    final player = _player ??= BrightonVideoController(
      sourceUrl: source.playbackUri.toString(),
      playbackStrategy: BrightonPlaybackStrategy.directOnly,
      enableBackgroundCaching: false,
      viewType: VideoViewType.textureView,
      cacheAdapter: BrightonIOSVideoCacheAdapter(source),
      frameBinding: BrightonFrameBinding(
        source: BrightonAVFrameSource(),
        resourceDigest: source.source.key.digest,
      ),
    );
    await player.initialize();
    if (mounted && !_closing) setState(() {});
    return player;
  }

  Future<void> _play() async {
    final player = await _readyPlayer();
    if (!_closing && _foreground) await player.play();
  }

  Future<void> _prepare() async {
    final player = await _readyPlayer();
    await player.pause();
    final target = player.duration ~/ 4;
    await player.seekTo(target);
    if (_closing || !_foreground) return;
    final task = _preroll = BrightonIOSPreroll().prepare(
      player.videoPlayerControllerOrNull!,
      lease: _lease!,
      target: target,
    );
    if (mounted) setState(() {});
    final result = await task.done;
    if (!_closing && _foreground && mounted) {
      setState(() => _prerollOutcome = result['outcome'] as String);
    }
  }

  Future<void> _close() => _closeFuture ??= () async {
    _closing = true;
    await _prefetch?.cancel();
    await _preroll?.cancel();
    await _player?.close();
    await _lease?.release();
  }();

  Future<void> _leave() async {
    if (_closing) return;
    setState(() => _closing = true);
    try {
      await _close().timeout(const Duration(seconds: 15));
      if (!mounted) return;
      setState(() => _allowPop = true);
      await WidgetsBinding.instance.endOfFrame;
      if (mounted) Navigator.of(context).pop(true);
    } catch (_) {
      if (mounted) setState(() => _message = '释放未完成，请重启演示后再打开播放器。');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_close().catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = _player;
    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_leave());
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('iOS 区间与准备')),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(widget.sample.title),
            const SizedBox(height: 12),
            SizedBox(
              height: 260,
              child: player?.isInitialized == true
                  ? BrightonVideoPlayer(
                      controller: player!,
                      fit: BoxFit.contain,
                      autoRotate: false,
                      fullscreenOrientations: const [
                        DeviceOrientation.portraitUp,
                      ],
                      restoreOrientations: const [DeviceOrientation.portraitUp],
                    )
                  : const Center(child: Text('点击播放开始加载')),
            ),
            Text(_message),
            if (_prerollOutcome != null)
              Text('本次准备结果：$_prerollOutcome（不代表画面已显示）'),
            const SizedBox(height: 12),
            if (widget.sample.contentLength == null ||
                widget.sample.etag == null)
              const Text('本实验需要提供带强 ETag 和 contentLength 的 MP4 素材。'),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  onPressed: _busy || _closing ? null : () => _run(_warm),
                  child: const Text('预取 256 KiB'),
                ),
                OutlinedButton(
                  onPressed: _prefetch == null
                      ? null
                      : () => _prefetch?.cancel(),
                  child: const Text('取消预取'),
                ),
                FilledButton(
                  onPressed: _busy || _closing ? null : () => _run(_prepare),
                  child: const Text('准备 25%'),
                ),
                OutlinedButton(
                  onPressed: _preroll == null || _closing
                      ? null
                      : () async {
                          await _preroll?.cancel();
                          if (mounted) {
                            setState(() => _prerollOutcome = 'cancelled');
                          }
                        },
                  child: const Text('取消准备'),
                ),
                FilledButton(
                  onPressed: _busy || _closing ? null : () => _run(_play),
                  child: const Text('播放'),
                ),
                OutlinedButton(
                  onPressed: _busy || _closing || player == null
                      ? null
                      : () => _run(player.pause),
                  child: const Text('暂停'),
                ),
                OutlinedButton(
                  onPressed: _busy || _closing || player == null
                      ? null
                      : () => _run(() => player.seekTo(player.duration ~/ 4)),
                  child: const Text('跳到 25%'),
                ),
                OutlinedButton(
                  onPressed: _busy || _closing || player == null
                      ? null
                      : () =>
                            _run(() => player.seekTo(player.duration * 3 ~/ 4)),
                  child: const Text('跳到 75%'),
                ),
                TextButton(
                  onPressed: _busy || _closing ? null : () => _run(() async {}),
                  child: const Text('刷新统计'),
                ),
                TextButton(
                  onPressed: _stats == null
                      ? null
                      : () => Clipboard.setData(
                          ClipboardData(
                            text: jsonEncode({
                              'schema': 1,
                              'route': 'ios_resource_loader_preroll',
                              'stats': _stats!.toJson(),
                              'visibleFrameAcceptance': 'not_evaluated',
                            }),
                          ),
                        ),
                  child: const Text('复制统计'),
                ),
              ],
            ),
            const SizedBox(height: 16),
            if (_stats case final stats?)
              Text(
                '缓存覆盖：${stats.cachedBytes} / ${stats.totalBytes} 字节\n'
                '播放读取缓存：${stats.playbackCachedBytes} 字节\n播放读取上游：${stats.playbackUpstreamBytes} 字节\n'
                '预取读取上游：${stats.prefetchUpstreamBytes} 字节',
              ),
            const SizedBox(height: 12),
            const Text('缓存字节统计不代表画面已显示。本页不运行 Dart 预取或本地代理。'),
          ],
        ),
      ),
    );
  }
}
