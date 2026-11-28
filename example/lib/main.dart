import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';

import 'video_samples.dart';
import 'feed_demo_page.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Brighton Video Demo',
      theme: ThemeData.dark(),
      home: const DemoPage(),
    );
  }
}

class DemoPage extends StatefulWidget {
  const DemoPage({super.key, this.samples, this.controllerFactory});

  final List<VideoSample>? samples;
  final BrightonVideoController Function(VideoSample, BrightonPlaybackStrategy)?
  controllerFactory;

  @override
  State<DemoPage> createState() => _DemoPageState();
}

class _DemoPageState extends State<DemoPage> {
  static const _videoUrl = String.fromEnvironment(
    'VIDEO_URL',
    defaultValue:
        'https://commondatastorage.googleapis.com/gtv-videos-bucket/sample/BigBuckBunny.mp4',
  );
  static const _initialStrategy = String.fromEnvironment(
    'PLAYBACK_STRATEGY',
    defaultValue: 'auto',
  );
  late BrightonVideoController controller;
  late StreamSubscription<BrightonPlaybackEvent> _eventSubscription;
  late List<VideoSample> _samples;
  late BrightonPlaybackStrategy _strategy;
  int _sampleIndex = 0;
  int _session = 0;
  bool _rangeMode = false;
  Mp4RangeLoader? _rangeLoader;
  Mp4LoopbackProxy? _rangeProxy;
  String? _configurationError;
  final _events = <BrightonPlaybackEvent>[];
  bool _busy = false;
  bool _feedOpen = false;

  @override
  void initState() {
    super.initState();
    _strategy = switch (_initialStrategy) {
      'direct' => BrightonPlaybackStrategy.directOnly,
      'proxy' => BrightonPlaybackStrategy.proxyPreferred,
      'range' => BrightonPlaybackStrategy.proxyPreferred,
      _ => BrightonPlaybackStrategy.auto,
    };
    _rangeMode = _initialStrategy == 'range';
    try {
      _samples =
          widget.samples ??
          decodeVideoSamples(
            const String.fromEnvironment('VIDEO_SAMPLES', defaultValue: '[]'),
          );
    } catch (_) {
      _samples = [];
      _configurationError =
          'VIDEO_SAMPLES is invalid. Check the sample manifest.';
    }
    if (_samples.isEmpty) {
      _samples = [
        const VideoSample(
          id: 'custom',
          title: 'Configured MP4',
          url: _videoUrl,
        ),
      ];
    }
    _createController();
  }

  void _createController({bool autoPlay = true}) {
    final sample = _samples[_sampleIndex];
    controller =
        widget.controllerFactory?.call(sample, _strategy) ??
        BrightonVideoController(
          sourceUrl: sample.url,
          autoPlay: autoPlay,
          enableBackgroundCaching: false,
          loop: false,
          playbackStrategy: _strategy,
          cacheAdapter: _rangeMode ? _rangeAdapter(sample) : null,
        );
    final target = controller;
    _eventSubscription = target.events.listen((event) {
      if (!mounted || !identical(target, controller)) return;
      setState(() {
        _events.add(event);
        if (_events.length > 30) _events.removeAt(0);
      });
    });
  }

  RangeVideoCacheAdapter _rangeAdapter(VideoSample sample) {
    _ensureRangeRuntime();
    return RangeVideoCacheAdapter(
      source: sample.toDemoSource(),
      loader: _rangeLoader!,
      proxy: _rangeProxy!,
    );
  }

  void _ensureRangeRuntime() {
    final loader = _rangeLoader ??= Mp4RangeLoader(
      transport: DartIoRangeTransport(),
      cache: FileSpanCache(
        Directory('${Directory.systemTemp.path}/brighton-demo-cache'),
      ),
      maxRangeBytes: 256 * 1024,
    );
    _rangeProxy ??= Mp4LoopbackProxy(loader);
  }

  Future<void> _openFeed() async {
    if (_busy) return;
    final wasPlaying = controller.isPlaying;
    setState(() {
      _busy = true;
      _feedOpen = true;
    });
    try {
      await WidgetsBinding.instance.endOfFrame;
      await _eventSubscription.cancel();
      await controller.close();
      if (!mounted) return;
      _ensureRangeRuntime();
      final released = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => FeedDemoPage(
            samples: _samples,
            loader: _rangeLoader!,
            proxy: _rangeProxy!,
            initialIndex: _sampleIndex,
            initialRoute: _rangeMode
                ? FeedDemoRoute.rangeProxy
                : _strategy == BrightonPlaybackStrategy.proxyPreferred
                ? FeedDemoRoute.legacyProxy
                : FeedDemoRoute.direct,
            controllerFactory: widget.controllerFactory,
          ),
        ),
      );
      if (!mounted) return;
      if (released != true) {
        throw StateError('Feed resources were not released');
      }
      setState(() {
        _session++;
        _events.clear();
        _createController(autoPlay: wasPlaying);
        _feedOpen = false;
        _busy = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _configurationError =
              'Player release failed. Restart the demo before opening another player.';
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Playback stopped because release did not complete. Restart the demo.',
            ),
          ),
        );
      }
    }
  }

  void _replaceSession({
    int? index,
    BrightonPlaybackStrategy? strategy,
    bool? rangeMode,
  }) {
    unawaited(_eventSubscription.cancel());
    final previous = controller;
    setState(() {
      _sampleIndex = index ?? _sampleIndex;
      _strategy = strategy ?? _strategy;
      _rangeMode = rangeMode ?? _rangeMode;
      _session++;
      _events.clear();
      _createController();
    });
    previous.dispose();
  }

  @override
  void dispose() {
    unawaited(_eventSubscription.cancel());
    controller.dispose();
    unawaited(() async {
      await _rangeProxy?.close();
      await _rangeLoader?.close();
    }());
    super.dispose();
  }

  Future<void> _runCacheAction(Future<void> Function() action) async {
    setState(() => _busy = true);
    try {
      await action();
      await controller.refreshCacheState();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Cache action failed. Check the resource and network.',
            ),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Brighton Video Player')),
      body: AnimatedBuilder(
        animation: controller,
        builder: (context, _) {
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (_configurationError != null) Text(_configurationError!),
              DropdownButtonFormField<int>(
                key: ValueKey('sample-$_sampleIndex'),
                initialValue: _sampleIndex,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Video sample'),
                items: [
                  for (var i = 0; i < _samples.length; i++)
                    DropdownMenuItem(
                      value: i,
                      child: Text(
                        '${i + 1}. ${_samples[i].title}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: _busy
                    ? null
                    : (index) {
                        if (index != null && index != _sampleIndex) {
                          _replaceSession(index: index);
                        }
                      },
              ),
              const SizedBox(height: 12),
              SegmentedButton<BrightonPlaybackStrategy>(
                segments: [
                  const ButtonSegment(
                    value: BrightonPlaybackStrategy.auto,
                    label: Text('Auto'),
                  ),
                  const ButtonSegment(
                    value: BrightonPlaybackStrategy.directOnly,
                    label: Text('Direct'),
                  ),
                  ButtonSegment(
                    value: BrightonPlaybackStrategy.proxyPreferred,
                    label: Text(_rangeMode ? 'Range proxy' : 'Legacy proxy'),
                  ),
                ],
                selected: {_strategy},
                onSelectionChanged: _busy
                    ? null
                    : (selected) => _replaceSession(
                        strategy: selected.single,
                        rangeMode:
                            selected.single ==
                                BrightonPlaybackStrategy.proxyPreferred &&
                            _rangeMode,
                      ),
              ),
              SwitchListTile(
                title: const Text('Experimental MP4 range proxy'),
                subtitle: const Text(
                  'Requires localhost access; origin fallback remains enabled.',
                ),
                value: _rangeMode,
                onChanged: _busy
                    ? null
                    : (enabled) => _replaceSession(
                        rangeMode: enabled,
                        strategy: enabled
                            ? BrightonPlaybackStrategy.proxyPreferred
                            : BrightonPlaybackStrategy.directOnly,
                      ),
              ),
              const SizedBox(height: 12),
              AspectRatio(
                aspectRatio: 16 / 9,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: _feedOpen
                      ? const ColoredBox(color: Colors.black)
                      : BrightonVideoPlayer(
                          key: ValueKey(_session),
                          controller: controller,
                          posterUrl: _samples[_sampleIndex].posterUrl,
                          fit: BoxFit.cover,
                          autoRotate: true,
                          showDebugInfo: true,
                        ),
                ),
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  FilledButton.tonal(
                    onPressed: _busy ? null : _openFeed,
                    child: const Text('Feed demo'),
                  ),
                  OutlinedButton(
                    onPressed: _busy ? null : _replaceSession,
                    child: const Text('Reopen same video'),
                  ),
                  FilledButton(
                    onPressed: _busy
                        ? null
                        : () => _runCacheAction(
                            () => controller.preCache(downloadNow: true),
                          ),
                    child: const Text('Pre-cache'),
                  ),
                  FilledButton.tonal(
                    onPressed: _busy
                        ? null
                        : () =>
                              _runCacheAction(controller.downloadInBackground),
                    child: const Text('Full download'),
                  ),
                  OutlinedButton(
                    onPressed: _busy
                        ? null
                        : () => _runCacheAction(controller.removeCache),
                    child: const Text('Remove cache'),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Playback',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 8),
                      Text('Initialized: ${controller.isInitialized}'),
                      Text('Playing: ${controller.isPlaying}'),
                      Text('Fullscreen: ${controller.isFullscreen}'),
                      Text(
                        'Route: ${controller.isUsingLocalProxy ? "proxy" : "direct"}',
                      ),
                      Text('Cache state: ${controller.cacheStateText}'),
                      if (controller.cacheStateError != null)
                        Text('Cache error: ${controller.cacheStateError}'),
                      if (controller.hasError)
                        Text('Error: ${controller.technicalErrorMessage}'),
                      const SizedBox(height: 12),
                      const Text(
                        'Controller timing (not visible-frame timing)',
                      ),
                      for (final event in _events)
                        Text(
                          '${event.elapsed.inMilliseconds}ms · ${event.type.name}'
                          '${event.operationId == null ? "" : " #${event.operationId}"}',
                        ),
                    ],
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
