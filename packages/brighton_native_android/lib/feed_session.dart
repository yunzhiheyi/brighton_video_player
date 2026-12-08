import 'dart:async';
import 'dart:math';

import 'package:brighton_video_player_platform_interface/brighton_video_player_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:video_player/video_player.dart';

import 'shared_cache.dart';

const _feedChannel = MethodChannel('brighton.dev/android_feed');

/// Fixed default tracks, original MP4 rendition, and one explicit start target.
/// Changing any of these requires a new preparation. URLs are not slot identity.
class BrightonAndroidFeedEntry extends NativeFeedEntry {
  BrightonAndroidFeedEntry({
    required super.source,
    required super.contentLength,
    super.target = Duration.zero,
  });
}

/// Opt-in Android native Feed. A negotiated two/three session budget, with a single native
/// audio grant. Its retained decoder/Surface is a prototype L3 capability.
/// Renderer evidence and Flutter attachment are not proof of OS visibility.
/// Open only after releasing the previous route's players. Close before leaving.
class BrightonAndroidFeedSession
    extends
        BaseNativeFeedSession<
          BrightonAndroidFeedEntry,
          BrightonNativeCacheLease
        > {
  BrightonAndroidFeedSession._(super.token, super.allowL3, super.maxPlayers);

  static Future<BrightonAndroidFeedSession> open({
    bool allowL3 = true,
    int maxPlayers = 2,
  }) async {
    if (maxPlayers != 2 && maxPlayers != 3) {
      throw ArgumentError('Feed needs two or three slots');
    }
    final raw = await _feedChannel
        .invokeMapMethod<String, Object?>('open', {'maxPlayers': maxPlayers})
        .timeout(const Duration(seconds: 5));
    if (raw?['feedToken'] is! String ||
        raw?['maxPlayers'] != maxPlayers ||
        raw?['backend'] != 'android_media3' ||
        raw?['output'] != 'surface_texture') {
      throw StateError('Native Feed backend unavailable');
    }
    final session = BrightonAndroidFeedSession._(
      raw!['feedToken'] as String,
      allowL3,
      maxPlayers,
    );
    _owner = session;
    _feedChannel.setMethodCallHandler((call) async {
      final args = call.arguments;
      final owner = _owner;
      if (call.method == 'stateChanged' &&
          owner != null &&
          args is Map &&
          args['feedToken'] == owner.token &&
          args['state'] is Map) {
        owner._nativeControl(Map<String, Object?>.from(args['state'] as Map));
      }
    });
    await session.snapshot();
    if (!allowL3) await session.disableL3();
    return session;
  }

  static BrightonAndroidFeedSession? _owner;
  int _controlRevision = 0;
  Map<String, Object?>? _attachment;
  int? _attachmentScheduled;

  @override
  MethodChannel get feedChannel => _feedChannel;

  @override
  String get routeName => 'android_native_feed';

  @override
  String get cacheScope => 'process_shared_disk_cache';

  @override
  List<String> get snapshotTopLevelKeys => const [
    'generation',
    'controlRevision',
    'activePlayerId',
    'audioOwnerPlayerId',
    'playingIntent',
    'foreground',
    'allowL3',
    'droppedEvents',
    'pendingPlayerId',
    'preparingPlayerId',
    'preparedPlayerId',
    'preparedTargetMs',
    'preparedReady',
    'maxPlayers',
    'mayWarmDeep',
    'focusHeld',
  ];

  @override
  bool isSlotL3Ready(
    NativeFeedSlot<BrightonAndroidFeedEntry, BrightonNativeCacheLease> slot,
  ) => slot.prepared && slot.preparation?['level'] == 'l3_renderer_surface';

  void _nativeControl(Map<String, Object?> state) {
    if (isClosed ||
        state['generation'] is! int ||
        state['controlRevision'] is! int ||
        state['playingIntent'] is! bool ||
        state['foreground'] is! bool ||
        state['allowL3'] is! bool) {
      return;
    }
    final revision = state['controlRevision'] as int;
    final gen = state['generation'] as int;
    if (revision < _controlRevision ||
        (revision == _controlRevision && gen < generation)) {
      return;
    }
    final revoked = revision > _controlRevision;
    _controlRevision = revision;
    setGeneration(max(generation, gen));
    final cancelled =
        revoked ||
        (isPlayingField && state['playingIntent'] == false) ||
        (isForegroundField && state['foreground'] == false) ||
        (isAllowL3Field && state['allowL3'] == false);
    isPlayingField = state['playingIntent'] == true;
    isForegroundField = state['foreground'] == true;
    isAllowL3Field = isAllowL3Field && state['allowL3'] == true;
    if (cancelled) {
      bumpEpoch();
      workQueue.cancel();
      _attachment = null;
      record({
        'type': 'native_control_revoked',
        'generation': state['generation'],
      });
      enqueue(() async {
        await retireIdle();
        setDisplayedSlot(activeSlot);
        notify();
      }).ignore();
    }
    notify();
  }

  @override
  Future<Map<String, Object?>> callChannel(
    String method,
    Map<String, Object?> args,
  ) async {
    final raw = await super.callChannel(method, {
      'controlRevision': _controlRevision,
      ...args,
    });
    if (raw['controlRevision'] is int &&
        (raw['controlRevision'] as int) > _controlRevision) {
      _nativeControl(raw);
    }
    return raw;
  }

  @override
  Future<void> prefetchFallbackData(
    BrightonAndroidFeedEntry entry,
    FeedWorkToken work,
  ) async {
    final lease = await BrightonAndroidSharedCache().register(
      entry.source,
      contentLength: entry.contentLength,
    );
    try {
      work.check();
      await work.wait(
        lease.prefetch(length: min(256 * 1024, entry.contentLength)).done,
      );
      record({
        'type': 'data_window',
        'resourceDigest': entry.source.key.digest,
      });
    } finally {
      await lease.release();
    }
  }

  @override
  Future<NativeFeedSlot<BrightonAndroidFeedEntry, BrightonNativeCacheLease>>
  createSlot(
    BrightonAndroidFeedEntry entry,
    FeedWorkToken work, {
    required bool selected,
    NativeFeedSelectionBudget? budget,
  }) async {
    try {
      budget?.limit(const Duration(seconds: 12));
    } on TimeoutException {
      throw const FeedSupplyFailure();
    }
    entry.source.checkAccess(DateTime.now());
    final lease = await BrightonAndroidSharedCache().register(
      entry.source,
      contentLength: entry.contentLength,
    );
    if (work.isCancelled) {
      await lease.release();
      work.check();
    }
    final player = VideoPlayerController.networkUrl(
      lease.playbackUri,
      viewType: VideoViewType.textureView,
      videoPlayerOptions: VideoPlayerOptions(allowBackgroundPlayback: true),
    );
    final slot =
        NativeFeedSlot<BrightonAndroidFeedEntry, BrightonNativeCacheLease>(
          entry,
          lease,
          player,
        );
    slots.add(slot);
    try {
      final initializeLimit =
          budget?.limit(const Duration(seconds: 12)) ??
          const Duration(seconds: 12);
      await work.wait(player.initialize()).timeout(initializeLimit);
      work.check();
      return slot;
    } on FeedWorkCancelled {
      await retireSlot(slot);
      record({
        'type': 'initialization_cancelled',
        'resourceDigest': entry.source.key.digest,
        'cancelToReleaseMs': work.cancellationAgeMs,
      });
      rethrow;
    } catch (error) {
      await retireSlot(slot);
      if (error is TimeoutException ||
          (error is PlatformException &&
              error.details is Map &&
              (error.details as Map)['retryableSupply'] == true)) {
        throw const FeedSupplyFailure();
      }
      rethrow;
    }
  }

  @override
  Future<bool> prepareSlot(
    NativeFeedSlot<BrightonAndroidFeedEntry, BrightonNativeCacheLease> slot, {
    required bool deep,
    required FeedWorkToken work,
  }) async {
    slot.entry.source.checkAccess(DateTime.now());
    final gen = nextGeneration();
    final raw = await work.wait(
      callChannel('prepare', {
        'generation': gen,
        'playerId': slot.id,
        'resourceDigest': slot.entry.source.key.digest,
        'targetMs': slot.entry.target.inMilliseconds,
        'deep': deep,
      }),
    );
    work.check();
    if (isClosed || !slots.contains(slot) || gen != generation) return false;
    if (raw['outcome'] != 'ready') return false;
    if (raw['generation'] != gen ||
        raw['playerId'] != slot.id ||
        raw['resourceDigest'] != slot.entry.source.key.digest ||
        raw['targetMs'] != slot.entry.target.inMilliseconds ||
        raw['textureId'] is! int ||
        (raw['textureId'] as int) < 0 ||
        raw['surfaceGeneration'] is! int ||
        (raw['surfaceGeneration'] as int) <= 0 ||
        raw['outputEpoch'] is! int ||
        (raw['outputEpoch'] as int) <= 0 ||
        raw['surfaceAvailable'] != true ||
        raw['playWhenReady'] != false ||
        raw['volume'] != 0 ||
        raw['level'] != (deep ? 'l3_renderer_surface' : 'cold') ||
        raw.containsKey('ptsMs') ||
        (deep && !_outputMatches(raw, slot.entry.target))) {
      throw StateError('Prepared Feed slot identity mismatch');
    }
    slot.preparation = sanitizeReceipt(raw);
    slot.entry.source.checkAccess(DateTime.now());
    slot.prepared = true;
    record({'type': 'prepared', ...sanitizeReceipt(raw)});
    return true;
  }

  @override
  Map<String, Object?> extraTakeArgs(
    NativeFeedSlot<BrightonAndroidFeedEntry, BrightonNativeCacheLease>
    candidate,
  ) => {'surfaceGeneration': candidate.preparation!['surfaceGeneration']};

  @override
  void beforeTake(
    int gen,
    NativeFeedSlot<BrightonAndroidFeedEntry, BrightonNativeCacheLease>
    candidate,
  ) {
    _attachment = {
      'generation': gen,
      'playerId': candidate.id,
      'textureId': candidate.preparation!['textureId'],
      'surfaceGeneration': candidate.preparation!['surfaceGeneration'],
    };
  }

  @override
  void onTakeError() => _attachment = null;

  @override
  void afterTakeFinished() => _attachment = null;

  @override
  bool isValidTakeReceipt(
    Map<String, Object?> raw, {
    required int gen,
    required NativeFeedSlot<BrightonAndroidFeedEntry, BrightonNativeCacheLease>
    candidate,
    required BrightonAndroidFeedEntry entry,
    required bool hit,
  }) {
    final attachment = raw['attachment'];
    return raw['generation'] == gen &&
        raw['playerId'] == candidate.id &&
        raw['textureId'] == candidate.preparation!['textureId'] &&
        raw['surfaceGeneration'] ==
            candidate.preparation!['surfaceGeneration'] &&
        raw['outputEpoch'] == candidate.preparation!['outputEpoch'] &&
        raw['resourceDigest'] == entry.source.key.digest &&
        raw['targetMs'] == entry.target.inMilliseconds &&
        raw['oldStopped'] == true &&
        raw['evidence'] == 'renderer_surface_and_flutter_attachment' &&
        raw['level'] == (hit ? 'l3_renderer_surface' : 'cold') &&
        _outputMatches(raw, entry.target) &&
        !raw.containsKey('ptsMs') &&
        attachment is Map &&
        attachment['evidence'] == 'flutter_texture_attachment_ack' &&
        attachment['generation'] == gen &&
        attachment['textureId'] == raw['textureId'] &&
        attachment['surfaceGeneration'] == raw['surfaceGeneration'] &&
        BaseNativeFeedSession.isFiniteTimestamp(attachment['nativeUptimeMs']) &&
        raw['playingIntent'] is bool &&
        raw['audioOwnerPlayerId'] ==
            (raw['playingIntent'] == true ? candidate.id : null) &&
        (raw['playingIntent'] != true || raw['focusHeld'] == true);
  }

  @override
  void onSetPlayingStart() => _attachment = null;

  @override
  void onSetPlayingState(Map<String, Object?> state) {
    if (state['generation'] == generation) {
      isPlayingField = state['playingIntent'] == true;
      isForegroundField = state['foreground'] == true;
    }
  }

  @override
  void afterSnapshot(Map<String, Object?> raw) => _nativeControl(raw);

  @override
  void onBeforeClose() => _attachment = null;

  @override
  void onAfterChannelClose() {
    if (identical(_owner, this)) {
      _owner = null;
      _feedChannel.setMethodCallHandler(null);
    }
  }

  static bool _outputMatches(Map<String, Object?> raw, Duration target) {
    final metadata = raw['metadata'];
    final renderer = raw['renderer'];
    if (metadata is! Map ||
        renderer is! Map ||
        metadata['evidence'] != 'video_frame_about_to_render' ||
        renderer['evidence'] != 'rendered_first_frame' ||
        renderer.containsKey('ptsMs') ||
        !BaseNativeFeedSession.isFiniteTimestamp(metadata['ptsMs']) ||
        ((metadata['ptsMs'] as num) - target.inMilliseconds).abs() > 200 ||
        !BaseNativeFeedSession.isFiniteTimestamp(metadata['nativeUptimeMs']) ||
        !BaseNativeFeedSession.isFiniteTimestamp(renderer['nativeUptimeMs'])) {
      return false;
    }
    return metadata['outputEpoch'] == raw['outputEpoch'] &&
        renderer['outputEpoch'] == raw['outputEpoch'] &&
        metadata['surfaceGeneration'] == raw['surfaceGeneration'] &&
        renderer['surfaceGeneration'] == raw['surfaceGeneration'];
  }

  @override
  Map<String, Object?> sanitizeReceipt(Map<String, Object?> raw) => {
    for (final key in [
      'type',
      'outcome',
      'generation',
      'controlRevision',
      'playerId',
      'textureId',
      'resourceDigest',
      'targetMs',
      'playWhenReady',
      'isPlaying',
      'playbackState',
      'bufferRole',
      'bufferedPositionMs',
      'bufferedDurationMs',
      'volume',
      'disposed',
      'positionMs',
      'level',
      'oldStopped',
      'playingIntent',
      'audioOwnerPlayerId',
      'activePlayerId',
      'focusHeld',
      'evidence',
      'nativeUptimeMs',
      'reason',
      'surfaceGeneration',
      'outputEpoch',
      'surfaceAvailable',
      'playing',
    ])
      if (raw.containsKey(key)) key: raw[key],
    for (final key in ['metadata', 'renderer', 'attachment'])
      if (raw[key] is Map)
        key: {
          for (final name in [
            'evidence',
            'ptsMs',
            'nativeUptimeMs',
            'outputEpoch',
            'surfaceGeneration',
            'generation',
            'textureId',
          ])
            if ((raw[key] as Map).containsKey(name))
              name: (raw[key] as Map)[name],
        },
  };

  /// Used only by the companion widget after this exact Texture was mounted.
  /// This is a binding declaration, not native texture consumption/visibility.
  void _scheduleAttachment(BuildContext context, VideoPlayerController player) {
    final request = _attachment;
    if (isClosed ||
        request == null ||
        _attachmentScheduled == request['generation']) {
      return;
    }
    _attachmentScheduled = request['generation'] as int;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!context.mounted ||
          isClosed ||
          !identical(_attachment, request) ||
          !identical(this.player, player)) {
        if (identical(_attachment, request)) _attachmentScheduled = null;
        return;
      }
      _feedChannel
          .invokeMethod<bool>('attached', {'feedToken': token, ...request})
          .timeout(const Duration(seconds: 2))
          .ignore();
    });
  }
}

/// Renders the selected native texture and acknowledges this binding after a
/// Flutter frame. Use this view for takeover; mounting VideoPlayer alone cannot
/// acknowledge a Feed output lease. It never claims compositor visibility.
class BrightonAndroidFeedView extends StatelessWidget {
  const BrightonAndroidFeedView({
    super.key,
    required this.session,
    this.fit = BoxFit.contain,
  });

  final BrightonAndroidFeedSession session;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: session,
    builder: (context, _) {
      final player = session.player;
      if (player == null || !player.value.isInitialized) {
        return const SizedBox.expand();
      }
      session._scheduleAttachment(context, player);
      return BrightonFeedVideoLayout(
        aspectRatio: player.value.aspectRatio,
        fit: fit,
        child: VideoPlayer(player, key: ValueKey(player)),
      );
    },
  );
}
