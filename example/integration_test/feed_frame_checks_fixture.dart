import 'dart:async';
import 'dart:convert';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:brighton_video_player_example/playback_checks.dart';
import 'package:brighton_video_player_example/video_samples.dart';

enum FeedDemoRoute { direct, rangeProxy }

/// Test-only host for the native frame and playback position checks.
class FeedDemoPage extends StatefulWidget {
  FeedDemoPage({
    super.key,
    required List<VideoSample> samples,
    required this.loader,
    required this.proxy,
    this.initialIndex = 0,
    this.initialRoute = FeedDemoRoute.direct,
    this.controllerFactory,
    this.frameSource,
    this.onReport,
    this.releaseTimeout = const Duration(seconds: 15),
    this.checkPositionReader,
    this.checkOperationTimeout = const Duration(seconds: 12),
  }) : samples = List.unmodifiable(samples) {
    if (samples.isEmpty ||
        initialIndex < 0 ||
        initialIndex >= samples.length ||
        samples.map((sample) => sample.id).toSet().length != samples.length ||
        releaseTimeout <= Duration.zero ||
        checkOperationTimeout <= Duration.zero) {
      throw ArgumentError(
        'Feed requires unique samples and a valid initial index',
      );
    }
  }
  final List<VideoSample> samples;
  final Mp4RangeLoader loader;
  final Mp4LoopbackProxy proxy;
  final int initialIndex;
  final FeedDemoRoute initialRoute;
  final BrightonVideoController Function(VideoSample, BrightonPlaybackStrategy)?
  controllerFactory;
  final ValueChanged<Map<String, Object?>>? onReport;
  final BrightonFrameSource? frameSource;
  final Duration releaseTimeout;
  final PlaybackPositionReader? checkPositionReader;
  final Duration checkOperationTimeout;
  @override
  State<FeedDemoPage> createState() => _FeedDemoPageState();
}

class _FeedDemoPageState extends State<FeedDemoPage>
    with WidgetsBindingObserver {
  late final PageController _pages;
  late FeedDemoRoute _route;
  late FeedPrefetchCoordinator _prefetch;
  late BrightonFeedSession _session;
  late FeedActivationReport _report;
  late StreamSubscription<FeedActivationEvent> _events;
  BrightonFeedActivation? _activation;
  Future<bool>? _closingRun;
  final _history = <Map<String, Object?>>[];
  StreamSubscription<RangeLoadEvent>? _rangeEvents;
  late final RangeLoadDiagnostics _rangeDiagnostics;
  Timer? _statsTimer;
  Widget? _videoView;
  BrightonVideoController? _viewController;
  int? _viewActivation;
  int _discardedRuns = 0;
  int _selected = 0, _direction = 1, _run = 1;
  bool _switching = false;
  bool _releaseFailed = false;
  bool _foreground = true;
  bool _resumePlaying = false;
  bool _resumeNeedsActivation = false;
  String? _error;
  String _releaseStatus = 'not_requested';
  PlaybackChecks? _checks;
  Map<String, Object?>? _checkSnapshot;
  bool _checksBusy = false;
  final _nativeFrames = <Map<String, Object?>>[];
  int _droppedFrames = 0;

  @override
  void initState() {
    super.initState();
    _selected = widget.initialIndex;
    _route = widget.initialRoute;
    _pages = PageController(initialPage: _selected);
    WidgetsBinding.instance.addObserver(this);
    _newRun();
    _rangeDiagnostics = RangeLoadDiagnostics(widget.loader.events);
    _rangeEvents = widget.loader.events.listen((event) {
      if (_statsTimer != null) return;
      _statsTimer = Timer(const Duration(milliseconds: 250), () {
        _statsTimer = null;
        if (mounted) setState(() {});
      });
    });
    _activate(_selected, force: true);
  }

  void _newRun() {
    _closingRun = null;
    _releaseStatus = 'not_requested';
    _nativeFrames.clear();
    _droppedFrames = 0;
    _checkSnapshot = null;
    // Only Range proxy playback consumes the feed prefetch cache.
    _prefetch = FeedPrefetchCoordinator(
      widget.loader,
      scene: _route == FeedDemoRoute.rangeProxy
          ? PlaybackScene.feed
          : PlaybackScene.single,
    );
    final route = _route;
    final strategy = route == FeedDemoRoute.direct
        ? BrightonPlaybackStrategy.directOnly
        : BrightonPlaybackStrategy.proxyPreferred;
    final samples = {
      for (final sample in widget.samples)
        sample.toDemoSource().key.digest: sample,
    };
    _session = BrightonFeedSession(
      prefetch: _prefetch,
      controllerFactory: (source) {
        final sample = samples[source.key.digest]!;
        final player =
            widget.controllerFactory?.call(sample, strategy) ??
            BrightonVideoController(
              sourceUrl: source.uri.toString(),
              frameBinding: widget.frameSource == null
                  ? null
                  : BrightonFrameBinding(
                      source: widget.frameSource!,
                      resourceDigest: source.key.digest,
                    ),
              autoPlay: false,
              enableBackgroundCaching: false,
              playbackStrategy: strategy,
              cacheAdapter: route == FeedDemoRoute.rangeProxy
                  ? RangeVideoCacheAdapter(
                      source: source,
                      loader: widget.loader,
                      proxy: widget.proxy,
                    )
                  : null,
            );
        final run = _run;
        player.outputFrames.listen((frame) {
          if (!mounted || run != _run) return;
          _nativeFrames.add(frame.toJson());
          if (_nativeFrames.length > 128) {
            _nativeFrames.removeAt(0);
            ++_droppedFrames;
          }
        });
        return player;
      },
    );
    _report = FeedActivationReport(_session.events);
    final target = _session;
    _events = target.events.listen((_) {
      if (mounted && identical(_session, target)) setState(() {});
    });
    target.addListener(_onSessionChanged);
  }

  void _onSessionChanged() {
    if (mounted) setState(() {});
  }

  BrightonFeedActivation? _activate(
    int index, {
    bool force = false,
    bool fromChecks = false,
  }) {
    if (_switching ||
        _releaseFailed ||
        !_foreground ||
        (_checksBusy && !fromChecks)) {
      return null;
    }
    if (!force && index == _selected && _activation != null) return null;
    _activation?.cancel();
    _activation = null;
    if (index != _selected) _direction = index > _selected ? 1 : -1;
    _selected = index;
    _videoView = null;
    _viewController = null;
    _viewActivation = null;
    _error = null;
    final adjacent = index + _direction;
    final target = _session;
    try {
      final activation = target.activate(
        widget.samples[index].toDemoSource(),
        next: adjacent < 0 || adjacent >= widget.samples.length
            ? null
            : widget.samples[adjacent].toDemoSource(),
      );
      _activation = activation;
      unawaited(
        activation.ready.then<void>(
          (player) async {
            if (!_foreground && player != null) await player.pause();
            if (mounted &&
                identical(_session, target) &&
                identical(_activation, activation)) {
              setState(() {});
            }
          },
          onError: (Object _, StackTrace stack) {
            if (mounted &&
                identical(_session, target) &&
                identical(_activation, activation)) {
              setState(
                () => _error =
                    'Video could not start. Check the sample and connection.',
              );
            }
          },
        ),
      );
    } catch (_) {
      _error = 'Sample access or session is unavailable.';
    }
    if (mounted) setState(() {});
    return _activation;
  }

  void _go(int delta) {
    final index = _selected + delta;
    if (_switching || index < 0 || index >= widget.samples.length) return;
    _activate(index);
    _pages.jumpToPage(index);
  }

  Map<String, Object?> _snapshot() => {
    ..._report.snapshot(prefetch: _prefetch.stats),
    'run': _run,
    'requestedRoute': _route.name,
    'sampleCount': widget.samples.length,
    'backend': widget.controllerFactory == null
        ? 'video_player'
        : 'injected_controller_factory',
    'cacheTreatment': 'existing_cache_retained',
    'releaseStatus': _releaseStatus,
    'deviceChecks': _checkSnapshot,
    'rangeDiagnostics': _rangeDiagnostics.snapshot(),
    'nativeFrames': {
      'enabled': widget.frameSource != null,
      'scope': 'native_observations_after_arm_not_os_visibility',
      'retained': [
        for (final frame in _nativeFrames) Map<String, Object?>.of(frame),
      ],
      'dropped': _droppedFrames,
      'visibleFrameEvidence': 'unavailable',
    },
    'activePlayer': _session.controller == null
        ? null
        : {
            'initialized': _session.controller!.isInitialized,
            'playing': _session.controller!.isPlaying,
            'hasError': _session.controller!.hasError,
            'routeAtSnapshot': _session.controller!.resolvedPlaybackUri == null
                ? 'unknown'
                : _session.controller!.isUsingLocalProxy
                ? 'proxy'
                : 'direct',
          },
  };

  Future<bool> _closeRun({bool archive = false}) => _closingRun ??= () async {
    _releaseStatus = 'pending';
    _session.removeListener(_onSessionChanged);
    Object? failure;
    try {
      await _session.close().timeout(widget.releaseTimeout);
    } catch (error) {
      failure = error;
    }
    try {
      await _prefetch.close().timeout(widget.releaseTimeout);
    } catch (error) {
      failure ??= error;
    }
    await _session.eventsDone;
    _releaseStatus = failure == null ? 'released' : 'failed';
    if (archive) {
      _history.add(_snapshot());
      if (_history.length > 5) {
        _history.removeAt(0);
        _discardedRuns++;
      }
    }
    await _events.cancel();
    await _report.close();
    return failure == null;
  }();

  Future<void> _changeRoute(FeedDemoRoute route) async {
    if (_switching || _checksBusy || _releaseFailed || route == _route) return;
    setState(() => _switching = true);
    try {
      await WidgetsBinding.instance.endOfFrame;
      final released = await _closeRun(archive: true);
      if (!mounted) return;
      if (!released) {
        setState(() {
          _releaseFailed = true;
          _switching = false;
          _error =
              'Player release failed. Restart the demo before playing another video.';
        });
        return;
      }
      _route = route;
      _run++;
      _newRun();
      setState(() => _switching = false);
      if (!_foreground) _resumeNeedsActivation = true;
      _activate(_selected, force: true);
    } catch (_) {
      if (mounted) {
        setState(() {
          _releaseFailed = true;
          _switching = false;
          _error =
              'Player release failed. Restart the demo before playing another video.';
        });
      }
    }
  }

  Future<void> _exit() async {
    if (_switching) return;
    _checks?.cancel('exit');
    setState(() => _switching = true);
    var released = false;
    try {
      await WidgetsBinding.instance.endOfFrame;
      released = await _closeRun();
    } catch (_) {
      /* Parent must not resume another player after failed release. */
    }
    if (mounted) Navigator.of(context).pop(released);
  }

  Future<void> _copyReport() async {
    final data = {
      'schema': 1,
      'current': _snapshot(),
      'previousRuns': _history.toList(),
      'historyRetention': {
        'maxPreviousRuns': 5,
        'discardedRuns': _discardedRuns,
      },
    };
    try {
      if (widget.onReport != null) {
        widget.onReport!(data);
      } else {
        await Clipboard.setData(
          ClipboardData(text: const JsonEncoder.withIndent('  ').convert(data)),
        );
      }
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Report copied')));
      }
    } catch (_) {
      if (mounted) setState(() => _error = 'Report export failed.');
    }
  }

  Future<void> _seek(double fraction, {bool play = false}) async {
    final activation = _activation;
    final player = _session.controller;
    if (player == null || player.duration <= Duration.zero) return;
    await player.seekTo(
      Duration(
        microseconds: (player.duration.inMicroseconds * fraction).round(),
      ),
    );
    if (play &&
        mounted &&
        identical(activation, _activation) &&
        activation?.isCancelled == false) {
      await player.play();
    }
  }

  Future<void> _startChecks() async {
    if (_switching || _checksBusy || _releaseFailed || !_foreground) return;
    final nextRun = _run + 1;
    var attached = false;
    late final PlaybackChecks checks;
    checks = PlaybackChecks(
      resourceDigests: widget.samples
          .take(40)
          .map((s) => s.toDemoSource().key.digest)
          .toList(),
      activate: (index) {
        if (!mounted || !identical(_checks, checks) || _run != nextRun) {
          return null;
        }
        final activation = _activate(index, force: true, fromChecks: true);
        if (_pages.hasClients) _pages.jumpToPage(index);
        return activation;
      },
      readPosition: widget.checkPositionReader,
      observeOutputFrames: widget.frameSource != null,
      operationTimeout: widget.checkOperationTimeout,
      releaseTimeout: widget.releaseTimeout,
      onChanged: () {
        if (attached && mounted && identical(_checks, checks)) {
          setState(() => _checkSnapshot = checks.snapshot());
        }
      },
    );
    setState(() {
      _checks = checks;
      _checksBusy = true;
      _switching = true;
    });
    try {
      await WidgetsBinding.instance.endOfFrame;
      final released = await _closeRun(archive: true);
      if (!mounted) return;
      if (!released) {
        _releaseFailed = true;
        _error =
            'Player release failed. Restart the demo before running checks.';
        checks.cancel();
        return;
      }
      _run = nextRun;
      _selected = 0;
      _direction = 1;
      _newRun();
      attached = true;
      _switching = false;
      if (!_foreground) checks.cancel('background');
      setState(() => _checkSnapshot = checks.snapshot());
      await checks.run();
      if (!mounted) return;
      _checkSnapshot = checks.snapshot();
      if (_checkSnapshot!['releaseStatus'] == 'failed') {
        _releaseFailed = true;
        _error =
            'Player release failed. Restart the demo before playing another video.';
      }
    } catch (_) {
      checks.cancel();
      if (mounted) {
        _error =
            'Playback checks could not finish. Export the report for details.';
      }
    } finally {
      if (mounted) {
        setState(() {
          _checksBusy = false;
          _switching = false;
        });
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      if (!_foreground) return;
      _foreground = false;
      _checks?.cancel('background');
      _resumePlaying =
          !_checksBusy && (_session.controller?.isPlaying ?? false);
      _prefetch.cancel();
      final player = _session.controller;
      if (player != null) unawaited(player.pause());
      if (player == null && _activation?.outcome == null) {
        _activation?.cancel();
        _resumeNeedsActivation = !_checksBusy;
      }
      if (mounted) setState(() {});
    } else if (state == AppLifecycleState.resumed) {
      if (_foreground) return;
      _foreground = true;
      final player = _session.controller;
      if (_resumePlaying && player != null) unawaited(player.play());
      if (_resumeNeedsActivation) {
        _resumeNeedsActivation = false;
        _activate(_selected, force: true);
      }
      _resumePlaying = false;
      if (mounted) setState(() {});
    }
  }

  @override
  void dispose() {
    _checks?.cancel('disposed');
    WidgetsBinding.instance.removeObserver(this);
    _pages.dispose();
    _statsTimer?.cancel();
    unawaited(_rangeEvents?.cancel());
    unawaited(_closeRun().then<void>((_) {}).catchError((Object _) {}));
    unawaited(_rangeDiagnostics.close());
    super.dispose();
  }

  Widget _video(BrightonVideoController player, VideoSample sample) {
    if (!identical(player, _viewController) ||
        _viewActivation != _activation!.id) {
      _viewController = player;
      _viewActivation = _activation!.id;
      _videoView = BrightonVideoPlayer(
        key: ValueKey('feed-player-${_activation!.id}'),
        controller: player,
        restoreOrientations: const [DeviceOrientation.portraitUp],
        fullscreenOrientations: const [DeviceOrientation.portraitUp],
        posterUrl: sample.posterUrl,
        fit: BoxFit.contain,
        showDebugInfo: true,
      );
    }
    return _videoView!;
  }

  String _bytes(int value) => value < 1024
      ? '$value B'
      : value < 1024 * 1024
      ? '${(value / 1024).toStringAsFixed(1)} KB'
      : '${(value / (1024 * 1024)).toStringAsFixed(1)} MB';
  String _milliseconds(Object? value) => value is! num
      ? '—'
      : value < 1000
      ? '${value.toStringAsFixed(1)} ms'
      : '${(value / 1000).toStringAsFixed(2)} s';

  @override
  Widget build(BuildContext context) {
    final summary = _report.snapshot();
    final counts = summary['activations']! as Map<String, Object?>;
    final latency =
        summary['controllerReadyLatencyMs']! as Map<String, Object?>;
    final player = _session.controller;
    final canRender = !_switching && !_releaseFailed && _foreground;
    final enabled = canRender && !_checksBusy;
    return PopScope<bool>(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) unawaited(_exit());
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            key: const ValueKey('feed-back'),
            icon: const Icon(Icons.arrow_back),
            onPressed: _switching ? null : _exit,
          ),
          title: Text('Feed · ${_selected + 1}/${widget.samples.length}'),
          actions: [
            TextButton(
              key: const ValueKey('feed-checks'),
              onPressed: _checksBusy
                  ? () => _checks?.cancel()
                  : enabled
                  ? _startChecks
                  : null,
              child: Text(_checksBusy ? 'Stop checks' : 'Run checks'),
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: DropdownButtonFormField<FeedDemoRoute>(
                  key: ValueKey('feed-route-${_route.name}'),
                  initialValue: _route,
                  items: [
                    for (final route in FeedDemoRoute.values)
                      DropdownMenuItem(
                        value: route,
                        child: Text(switch (route) {
                          FeedDemoRoute.direct => 'Direct',
                          FeedDemoRoute.rangeProxy => 'Range proxy',
                        }),
                      ),
                  ],
                  onChanged: !enabled
                      ? null
                      : (route) {
                          if (route != null) unawaited(_changeRoute(route));
                        },
                ),
              ),
              Expanded(
                child: PageView.builder(
                  controller: _pages,
                  scrollDirection: Axis.vertical,
                  physics: enabled
                      ? const PageScrollPhysics()
                      : const NeverScrollableScrollPhysics(),
                  itemCount: widget.samples.length,
                  onPageChanged: (index) => _activate(index),
                  itemBuilder: (context, index) {
                    final sample = widget.samples[index];
                    return Stack(
                      fit: StackFit.expand,
                      children: [
                        if (index == _selected &&
                            canRender &&
                            player != null &&
                            _activation?.isCancelled == false)
                          _video(player, sample)
                        else
                          const ColoredBox(
                            color: Colors.black,
                            child: Center(
                              child: Icon(Icons.movie_outlined, size: 48),
                            ),
                          ),
                        Positioned(
                          left: 16,
                          right: 16,
                          top: 12,
                          child: IgnorePointer(
                            child: Text(
                              sample.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Colors.white),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
              if (_error != null)
                Padding(padding: const EdgeInsets.all(8), child: Text(_error!)),
              Wrap(
                spacing: 8,
                children: [
                  TextButton(
                    onPressed: enabled && _selected > 0 ? () => _go(-1) : null,
                    child: const Text('Previous'),
                  ),
                  TextButton(
                    onPressed: enabled && _selected + 1 < widget.samples.length
                        ? () => _go(1)
                        : null,
                    child: const Text('Next'),
                  ),
                  TextButton(
                    onPressed: enabled
                        ? () => _activate(_selected, force: true)
                        : null,
                    child: const Text('Reopen'),
                  ),
                  TextButton(
                    onPressed: enabled && player != null
                        ? () => unawaited(_seek(0, play: true))
                        : null,
                    child: const Text('Replay'),
                  ),
                  TextButton(
                    onPressed: enabled && player != null
                        ? () => unawaited(_seek(0.25))
                        : null,
                    child: const Text('Seek 25%'),
                  ),
                  TextButton(
                    onPressed: enabled && player != null
                        ? () => unawaited(_seek(0.75))
                        : null,
                    child: const Text('Seek 75%'),
                  ),
                  TextButton(
                    onPressed: _switching ? null : _copyReport,
                    child: const Text('Copy report'),
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 120),
                  child: SingleChildScrollView(
                    child: Text(
                      'Controller timing only. Visible-frame evidence unavailable.\n'
                      'Requests ${counts['requested']} · ready ${counts['ready']} · cancelled ${counts['cancelled']} · failed ${counts['failed']} · timeout ${counts['timedOut']}\n'
                      'Ready P50 ${_milliseconds(latency['p50'])} · P95 ${_milliseconds(latency['p95'])} (n=${latency['sampleCount']})\n'
                      'Prefetch body ${_bytes(_prefetch.stats.downloadedBytes)} · tracked cache reads ${_bytes(_prefetch.stats.consumedCacheBytes)}\n'
                      '${_checkSnapshot == null ? '' : 'Checks ${_checkSnapshot!['passed']}/${_checkSnapshot!['planned']} passed · ${_checkSnapshot!['runOutcome']}'}',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall,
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
