import 'dart:async';
import 'dart:io';

import 'package:brighton_native_android/brighton_native_android.dart'
    as android_native;
import 'package:brighton_native_android/frame_source.dart';
import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart'
    as native;
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'android_feed_demo_page.dart';
import 'demo_control_sections.dart';
import 'demo_l10n.dart';
import 'demo_stage_section.dart';
import 'douyin_feed_demo_page.dart';
import 'feed_route_observer.dart';
import 'ios_feed_demo_page.dart';
import 'ios_range_demo_page.dart';
import 'native_cache_demo_page.dart';
import 'system_bridge_example.dart';
import 'video_samples.dart';

@visibleForTesting
void registerDefaultBrightonVideoBackend({bool? isAndroid, bool? isIOS}) {
  if (isAndroid ?? Platform.isAndroid) {
    // Register Brighton's Media3 backend on Android by default so normal
    // release builds (including Short-Video Feed) use native start-position
    // preparation and frame evidence without requiring diagnostic dart-defines.
    android_native.AndroidVideoPlayer.registerWith();
  }
  if (isIOS ?? Platform.isIOS) {
    // Register Brighton's AVFoundation backend on iOS by default so normal
    // builds (including Short-Video Feed) render orthogonal display-matrix
    // rotations via Flutter rotationCorrection instead of AVMutableVideoComposition.
    native.AVFoundationVideoPlayer.registerWith();
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  registerDefaultBrightonVideoBackend();
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    const surfaceBg = Color(0xFF0B0D12);
    const cardBg = Color(0xFF141821);
    const accent = Color(0xFF38BDF8);

    return MaterialApp(
      title: 'Brighton Video Player',
      debugShowCheckedModeBanner: false,
      navigatorObservers: [feedRouteObserver],
      theme: ThemeData(
        brightness: Brightness.dark,
        useMaterial3: true,
        scaffoldBackgroundColor: surfaceBg,
        colorScheme: ColorScheme.fromSeed(
          seedColor: accent,
          brightness: Brightness.dark,
          surface: cardBg,
          primary: accent,
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: surfaceBg,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
        ),
      ),
      home: const DemoPage(),
    );
  }
}

class DemoPage extends StatefulWidget {
  const DemoPage({
    super.key,
    this.samples,
    this.controllerFactory,
    this.releaseTimeout = const Duration(seconds: 15),
    this.initialLanguage = DemoLanguage.en,
  });

  final List<VideoSample>? samples;
  final BrightonVideoController Function(VideoSample, BrightonPlaybackStrategy)?
  controllerFactory;
  final Duration releaseTimeout;
  final DemoLanguage initialLanguage;

  @override
  State<DemoPage> createState() => _DemoPageState();
}

class _DemoPageState extends State<DemoPage> {
  static const _videoUrl = String.fromEnvironment('VIDEO_URL');
  static const _initialStrategy = String.fromEnvironment(
    'PLAYBACK_STRATEGY',
    defaultValue: 'auto',
  );

  late DemoLanguage _language = widget.initialLanguage;
  DemoL10n get _l10n => DemoL10n(_language);

  late BrightonVideoController controller;
  late StreamSubscription<BrightonPlaybackEvent> _eventSubscription;
  late List<VideoSample> _samples;
  late BrightonPlaybackStrategy _strategy;
  int _sampleIndex = 0;
  int _session = 0;
  bool _rangeMode = false;
  DemoPlayerSkin _skin = DemoPlayerSkin.liquidGlass;
  bool _portraitPreview = false;
  bool _showDiagnostics = false;
  bool _showSubtitles = false;
  List<BrightonQualityTrack> _nativeQualityTracks = const [];
  BrightonNetworkStatus _networkStatus = BrightonNetworkStatus.normal;

  final _historyStore = MemoryPlaybackHistoryStore();
  late final _historyBinder = BrightonPlaybackHistoryBinder(
    store: _historyStore,
  );
  late final _systemBridge = DemoSystemBridge();

  late BrightonVideoUiDelegate _uiDelegate;
  Mp4RangeLoader? _rangeLoader;
  Mp4LoopbackProxy? _rangeProxy;
  String? _configurationError;
  final _events = <BrightonPlaybackEvent>[];
  bool _busy = false;
  bool _feedOpen = false;
  bool _replacing = false;
  bool _releaseFailed = false;

  final BrightonFrameSource? _frameSource =
      !const bool.fromEnvironment('NATIVE_FRAME_EVIDENCE')
      ? null
      : Platform.isIOS
      ? BrightonAVFrameSource()
      : Platform.isAndroid
      ? BrightonAndroidFrameSource()
      : null;

  BrightonSubtitleTrack get _demoSubtitleTrack => BrightonSubtitleTrack.parse(
    id: 'demo-${_language.name}',
    label: _l10n.subtitleTooltip,
    content: _l10n.demoSubtitleVtt,
  );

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
      _samples = _videoUrl.isEmpty
          ? defaultNetworkDemoSamples
          : const [
              VideoSample(
                id: 'custom',
                title: 'Configured MP4',
                url: _videoUrl,
              ),
            ];
    }
    _uiDelegate = _buildUiDelegate();
    const startInFeed = bool.fromEnvironment('DEMO_START_FEED');
    _createController(autoPlay: !startInFeed);
    if (startInFeed) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(
          _openFeed(
            androidFeed:
                Platform.isAndroid &&
                const bool.fromEnvironment('ANDROID_NATIVE_FEED'),
            nativeFeed:
                Platform.isIOS && const bool.fromEnvironment('IOS_NATIVE_FEED'),
          ),
        );
      });
    }
  }

  void _toggleLanguage() {
    setState(() {
      _language = _language == DemoLanguage.en
          ? DemoLanguage.zh
          : DemoLanguage.en;
      _uiDelegate = _buildUiDelegate();
    });
  }

  void _showDemoToast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          backgroundColor: const Color(0xFF1F2633),
          content: Text(message, style: const TextStyle(color: Colors.white)),
          duration: const Duration(milliseconds: 1200),
        ),
      );
  }

  Future<void> _refreshNativeQualityTracks(
    BrightonVideoController target,
  ) async {
    final tracks = await target.getNativeQualityTracks(
      autoLabel: _l10n.isZh ? '自动' : 'Auto',
    );
    if (!mounted || !identical(target, controller)) return;
    // Only expose quality selection when the stream actually has >1 rendition
    // (auto + at least 2 concrete tracks). Never fabricate fake renditions.
    final realTracks = tracks.length > 2
        ? tracks
        : const <BrightonQualityTrack>[];
    if (realTracks.length == _nativeQualityTracks.length) return;
    setState(() {
      _nativeQualityTracks = realTracks;
      _uiDelegate = _buildUiDelegate();
    });
  }

  Future<void> _openQualityPicker() async {
    if (_nativeQualityTracks.isEmpty) return;
    final current = controller.activeQualityTrack ?? _nativeQualityTracks.first;
    final chosen = await showBrightonQualitySheet(
      context,
      tracks: _nativeQualityTracks,
      selected: current,
      title: _l10n.isZh ? '清晰度' : 'Quality',
    );
    if (chosen == null || !mounted) return;
    await controller.switchQuality(chosen);
    if (!mounted) return;
    setState(() => _uiDelegate = _buildUiDelegate());
    _showDemoToast(_l10n.qualitySwitchedToast(chosen.label));
  }

  Future<void> _openPlayerSettings() async {
    const speeds = [0.75, 1.0, 1.25, 1.5, 2.0];
    const fits = [BoxFit.contain, BoxFit.cover, BoxFit.fill];
    final isZh = _l10n.isZh;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF141821),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheetState) => SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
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
                const SizedBox(height: 12),
                Text(
                  isZh ? '播放设置' : 'Playback Settings',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  isZh ? '播放倍速' : 'Playback Speed',
                  style: const TextStyle(color: Colors.white60, fontSize: 12),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final s in speeds)
                      ChoiceChip(
                        label: Text(formatPlaybackSpeed(s)),
                        selected: (controller.playbackSpeed - s).abs() < 0.01,
                        onSelected: (_) async {
                          await controller.setPlaybackSpeed(s);
                          if (sheetContext.mounted) setSheetState(() {});
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                Text(
                  isZh ? '画面填充' : 'Aspect Fit',
                  style: const TextStyle(color: Colors.white60, fontSize: 12),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final fit in fits)
                      ChoiceChip(
                        label: Text(switch (fit) {
                          BoxFit.cover => isZh ? '裁剪铺满 (Cover)' : 'Cover',
                          BoxFit.fill => isZh ? '拉伸铺满 (Fill)' : 'Fill',
                          _ => isZh ? '自适应 (Contain)' : 'Contain',
                        }),
                        selected: controller.videoFit == fit,
                        onSelected: (_) {
                          controller.setVideoFit(fit);
                          setSheetState(() {});
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text(
                    isZh ? '开发者诊断浮层' : 'Diagnostics HUD',
                    style: const TextStyle(color: Colors.white, fontSize: 13.5),
                  ),
                  value: _showDiagnostics,
                  onChanged: (value) {
                    setState(() => _showDiagnostics = value);
                    setSheetState(() {});
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text(
                    _l10n.subtitleTooltip,
                    style: const TextStyle(color: Colors.white, fontSize: 13.5),
                  ),
                  trailing: Text(
                    _showSubtitles ? _l10n.onLabel : _l10n.offLabel,
                    style: const TextStyle(
                      color: Colors.white60,
                      fontSize: 12.5,
                    ),
                  ),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    unawaited(_openSubtitlePicker());
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openSubtitlePicker() async {
    final tracks = [
      BrightonSubtitleTrack.parse(
        id: 'demo-en',
        label: 'English (WebVTT)',
        language: 'en',
        content: DemoL10n.en.demoSubtitleVtt,
      ),
      BrightonSubtitleTrack.parse(
        id: 'demo-zh',
        label: '简体中文 (WebVTT)',
        language: 'zh',
        content: DemoL10n.zh.demoSubtitleVtt,
      ),
    ];
    final active = _showSubtitles
        ? tracks.firstWhere(
            (t) => t.id == 'demo-${_language.name}',
            orElse: () => tracks.first,
          )
        : null;
    final selection = await showBrightonSubtitleSheet(
      context,
      tracks: tracks,
      selected: active,
      title: _l10n.subtitleTooltip,
      offLabel: _l10n.isZh ? '关闭字幕' : 'Off',
    );
    if (selection == null || !mounted) return;
    setState(() {
      _showSubtitles = !selection.isOff;
      if (selection.track != null) {
        _language = selection.track!.language == 'zh'
            ? DemoLanguage.zh
            : DemoLanguage.en;
        _uiDelegate = _buildUiDelegate();
      }
    });
  }

  BrightonVideoUiDelegate _buildUiDelegate() {
    final sample = _samples[_sampleIndex];
    final hasRealQualities = _nativeQualityTracks.isNotEmpty;
    return switch (_skin) {
      DemoPlayerSkin.modern => ModernUIDelegate(),
      DemoPlayerSkin.liquidGlass => LiquidGlassUIDelegate(title: sample.title),
      DemoPlayerSkin.streamingPro => StreamingProUIDelegate(
        title: sample.title,
        qualityLabel: hasRealQualities
            ? (controller.activeQualityTrack?.label ??
                  _nativeQualityTracks.first.label)
            : null,
        onQualityTap: hasRealQualities
            ? () => unawaited(_openQualityPicker())
            : null,
        onNextVideo: _samples.length > 1
            ? () => _replaceSession(index: (_sampleIndex + 1) % _samples.length)
            : null,
        onSettings: () => unawaited(_openPlayerSettings()),
      ),
    };
  }

  void _selectSkin(DemoPlayerSkin skin) {
    if (_skin == skin) return;
    setState(() {
      _skin = skin;
      _uiDelegate = _buildUiDelegate();
    });
  }

  void _createController({bool autoPlay = true}) {
    final sample = _samples[_sampleIndex];
    _nativeQualityTracks = const [];
    controller =
        widget.controllerFactory?.call(sample, _strategy) ??
        BrightonVideoController(
          sourceUrl: sample.url,
          frameBinding: _frameSource == null
              ? null
              : BrightonFrameBinding(
                  source: _frameSource,
                  resourceDigest: sample.toDemoSource().key.digest,
                ),
          autoPlay: autoPlay,
          enableBackgroundCaching: false,
          loop: false,
          playbackStrategy: _strategy,
          cacheAdapter: _rangeMode ? _rangeAdapter(sample) : null,
        );
    final target = controller;
    unawaited(_historyBinder.attach(target, mediaKey: sample.id));
    _eventSubscription = target.events.listen((event) {
      if (!mounted || !identical(target, controller)) return;
      if (event.type == BrightonPlaybackEventType.nativeReady) {
        unawaited(_refreshNativeQualityTracks(target));
      }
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
      maxRangeBytes: 1024 * 1024,
    );
    _rangeProxy ??= Mp4LoopbackProxy(loader);
  }

  Future<void> _openFeed({
    bool douyinFeed = false,
    bool nativeCache = false,
    bool iosRanges = false,
    bool nativeFeed = false,
    bool androidFeed = false,
  }) async {
    if (_busy || _releaseFailed) return;
    final sample = _samples[_sampleIndex];
    final nativeRoute = nativeCache || iosRanges || nativeFeed || androidFeed;
    if (nativeRoute && !sample.isNetworkSource) {
      _showDemoToast(_l10n.nativeDemoNeedsNetwork);
      return;
    }
    final networkSamples = _samples
        .where((item) => item.isNetworkSource)
        .toList(growable: false);
    final feedSamples = networkSamples.isEmpty
        ? defaultNetworkDemoSamples
        : networkSamples;
    final selectedIndex = feedSamples.indexOf(sample);
    final feedIndex = selectedIndex < 0 ? 0 : selectedIndex;
    final wasPlaying = controller.isPlaying;
    setState(() {
      _busy = true;
      _feedOpen = true;
    });
    try {
      await WidgetsBinding.instance.endOfFrame;
      await _eventSubscription.cancel();
      await controller.close().timeout(widget.releaseTimeout);
      if (!mounted) return;
      _ensureRangeRuntime();
      final released = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => androidFeed
              ? AndroidFeedDemoPage(
                  samples: feedSamples,
                  initialIndex: feedIndex,
                )
              : nativeFeed
              ? IOSFeedDemoPage(samples: feedSamples, initialIndex: feedIndex)
              : iosRanges
              ? IOSRangeDemoPage(sample: sample)
              : nativeCache
              ? NativeCacheDemoPage(sample: sample)
              : DouyinFeedDemoPage(
                  loader: _rangeLoader!,
                  proxy: _rangeProxy!,
                  useRangeProxy: _rangeMode,
                  l10n: _l10n,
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
          _releaseFailed = true;
          _configurationError = _l10n.releaseFailedError;
        });
        _showDemoToast(_l10n.releaseStoppedSnack);
      }
    }
  }

  Future<void> _replaceSession({
    int? index,
    BrightonPlaybackStrategy? strategy,
    bool? rangeMode,
  }) async {
    if (_busy || _releaseFailed) return;
    final previous = controller;
    setState(() {
      _busy = true;
      _replacing = true;
    });
    try {
      await WidgetsBinding.instance.endOfFrame;
      await _historyBinder.detach();
      await _eventSubscription.cancel();
      await previous.close().timeout(widget.releaseTimeout);
      if (!mounted) return;
      setState(() {
        _sampleIndex = index ?? _sampleIndex;
        _strategy = strategy ?? _strategy;
        _rangeMode = rangeMode ?? _rangeMode;
        _uiDelegate = _buildUiDelegate();
        _session++;
        _events.clear();
        _createController();
        _replacing = false;
        _busy = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _releaseFailed = true;
        _configurationError = _l10n.releaseFailedError;
      });
    }
  }

  Future<void> _runCacheAction(Future<void> Function() action) async {
    setState(() => _busy = true);
    try {
      await action();
      await controller.refreshCacheState();
    } catch (_) {
      _showDemoToast(_l10n.cacheActionFailed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _systemBridge.dispose();
    unawaited(_historyBinder.dispose());
    unawaited(_eventSubscription.cancel());
    controller.dispose();
    unawaited(() async {
      await _rangeProxy?.close();
      await _rangeLoader?.close();
    }());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = _l10n;
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 16,
        title: Row(
          children: [
            Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                gradient: const LinearGradient(
                  colors: [Color(0xFF38BDF8), Color(0xFF6366F1)],
                ),
              ),
              child: const Icon(
                Icons.play_arrow_rounded,
                color: Colors.white,
                size: 18,
              ),
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                l10n.appTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.2,
                ),
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: l10n.subtitleTooltip,
            visualDensity: VisualDensity.compact,
            onPressed: () => unawaited(_openSubtitlePicker()),
            icon: Icon(
              _showSubtitles
                  ? Icons.closed_caption_rounded
                  : Icons.closed_caption_off_rounded,
              size: 20,
              color: _showSubtitles ? const Color(0xFF38BDF8) : Colors.white70,
            ),
          ),
          IconButton(
            tooltip: l10n.diagnosticsTooltip,
            visualDensity: VisualDensity.compact,
            onPressed: () =>
                setState(() => _showDiagnostics = !_showDiagnostics),
            icon: Icon(
              Icons.analytics_outlined,
              size: 20,
              color: _showDiagnostics
                  ? const Color(0xFF38BDF8)
                  : Colors.white70,
            ),
          ),
          IconButton(
            tooltip: l10n.toggleAspectTooltip,
            visualDensity: VisualDensity.compact,
            onPressed: () =>
                setState(() => _portraitPreview = !_portraitPreview),
            icon: Icon(
              _portraitPreview
                  ? Icons.stay_current_landscape_rounded
                  : Icons.stay_current_portrait_rounded,
              size: 20,
              color: _portraitPreview
                  ? const Color(0xFF38BDF8)
                  : Colors.white70,
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 12, left: 4),
            child: InkWell(
              onTap: _toggleLanguage,
              borderRadius: BorderRadius.circular(999),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xFF1A202C),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: const Color(0x26FFFFFF)),
                ),
                child: Text(
                  l10n.languageToggleLabel,
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
      body: AnimatedBuilder(
        animation: controller,
        builder: (context, _) {
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
            children: [
              if (_configurationError != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0x26EF4444),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0x66EF4444)),
                    ),
                    child: Text(
                      _configurationError!,
                      style: const TextStyle(
                        color: Color(0xFFFCA5A5),
                        fontSize: 12.5,
                      ),
                    ),
                  ),
                ),
              DemoHeroPlayerStage(
                session: _session,
                controller: controller,
                uiDelegate: _uiDelegate,
                systemBridge: _systemBridge,
                portraitPreview: _portraitPreview,
                hiddenForTransition: _feedOpen || _replacing,
                posterUrl: _samples[_sampleIndex].posterUrl,
                networkStatus: _networkStatus,
                onRetryNetwork: () {
                  setState(() => _networkStatus = BrightonNetworkStatus.normal);
                  unawaited(controller.initialize());
                },
                subtitleTrack: _demoSubtitleTrack,
                showSubtitles: _showSubtitles,
                showDiagnostics: _showDiagnostics,
                cacheStatsLoader: _rangeLoader?.cache is FileSpanCache
                    ? (_rangeLoader!.cache as FileSpanCache).stats
                    : null,
              ),
              const SizedBox(height: 16),
              DemoMediaFeedSection(
                l10n: l10n,
                samples: _samples,
                sampleIndex: _sampleIndex,
                busy: _busy,
                onSelectSample: (index) => _replaceSession(index: index),
                onOpenFeed: _openFeed,
              ),
              const SizedBox(height: 12),
              DemoAppearanceRouteSection(
                l10n: l10n,
                skin: _skin,
                strategy: _strategy,
                rangeMode: _rangeMode,
                busy: _busy,
                onSelectSkin: _selectSkin,
                onSelectStrategy: (strategy) => _replaceSession(
                  strategy: strategy,
                  rangeMode:
                      strategy == BrightonPlaybackStrategy.proxyPreferred &&
                      _rangeMode,
                ),
                onToggleRangeMode: (enabled) => _replaceSession(
                  rangeMode: enabled,
                  strategy: enabled
                      ? BrightonPlaybackStrategy.proxyPreferred
                      : BrightonPlaybackStrategy.directOnly,
                ),
              ),
              const SizedBox(height: 12),
              DemoCacheNetworkSection(
                l10n: l10n,
                busy: _busy,
                networkStatus: _networkStatus,
                onReopenResume: _replaceSession,
                onClearResume: () async {
                  await _historyStore.clear();
                  _showDemoToast(l10n.resumeClearedToast);
                },
                onPreCache: () => _runCacheAction(
                  () => controller.preCache(downloadNow: true),
                ),
                onDownloadInBackground: () =>
                    _runCacheAction(controller.downloadInBackground),
                onRemoveCache: () => _runCacheAction(controller.removeCache),
                onSelectNetworkStatus: (status) =>
                    setState(() => _networkStatus = status),
              ),
              const SizedBox(height: 12),
              DemoTelemetrySection(
                l10n: l10n,
                controller: controller,
                systemBridge: _systemBridge,
                events: _events,
              ),
            ],
          );
        },
      ),
    );
  }
}
