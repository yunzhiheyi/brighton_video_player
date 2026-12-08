import 'dart:async';
import 'dart:math';

import 'package:brighton_video_player_platform_interface/brighton_video_player_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import 'range_cache.dart';

const _feedChannel = MethodChannel('brighton.dev/ios_feed');

/// Fixed default tracks, original MP4 rendition, and one explicit start target.
/// Changing any of these requires a new preparation. URLs are not slot identity.
class BrightonIOSFeedEntry extends NativeFeedEntry {
  BrightonIOSFeedEntry({
    required super.source,
    required super.contentLength,
    super.target = Duration.zero,
  });
}

/// Opt-in iOS native Feed. A negotiated two/three session budget, with a single native
/// audio grant. Its retained decoded texture is a prototype L3 capability;
/// raster consumption is not a proof that the OS displayed the target image.
/// Open only after releasing the previous route's players. Close before leaving.
class BrightonIOSFeedSession
    extends BaseNativeFeedSession<BrightonIOSFeedEntry, BrightonIOSRangeLease> {
  BrightonIOSFeedSession._(super.token, super.allowL3, super.maxPlayers);

  static Future<BrightonIOSFeedSession> open({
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
        raw?['backend'] != 'ios_avfoundation' ||
        raw?['output'] != 'texture') {
      throw StateError('Native Feed backend unavailable');
    }
    final session = BrightonIOSFeedSession._(
      raw!['feedToken'] as String,
      allowL3,
      maxPlayers,
    );
    if (!allowL3) await session.disableL3();
    return session;
  }

  @override
  MethodChannel get feedChannel => _feedChannel;

  @override
  String get routeName => 'ios_native_feed';

  @override
  String get cacheScope => 'memory_and_disk';

  @override
  List<String> get snapshotTopLevelKeys => const [
    'generation',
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
    'mayPrefetchData',
  ];

  @override
  bool isSlotL3Ready(
    NativeFeedSlot<BrightonIOSFeedEntry, BrightonIOSRangeLease> slot,
  ) => slot.prepared && slot.decoded;

  /// Lightweight buffer-waterline query replacing full 200ms `snapshot()` polls.
  Future<bool> queryMayPrefetchData() async {
    try {
      final raw = await callChannel('dataWater', {});
      return raw['mayPrefetchData'] == true;
    } on MissingPluginException {
      final state = await snapshot();
      return state['mayPrefetchData'] == true;
    }
  }

  @override
  Future<void> prefetchFallbackData(
    BrightonIOSFeedEntry entry,
    FeedWorkToken work,
  ) async {
    final lease = await BrightonIOSRangeCache().register(
      entry.source,
      contentLength: entry.contentLength,
    );
    try {
      work.check();
      await work.wait(
        lease
            .prefetch(
              length: min(256 * 1024, entry.contentLength),
              includeMetadata: true,
            )
            .done,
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
  Future<NativeFeedSlot<BrightonIOSFeedEntry, BrightonIOSRangeLease>>
  createSlot(
    BrightonIOSFeedEntry entry,
    FeedWorkToken work, {
    required bool selected,
    NativeFeedSelectionBudget? budget,
  }) async {
    entry.source.checkAccess(DateTime.now());
    final creation = Stopwatch()..start();
    final lease = await BrightonIOSRangeCache().register(
      entry.source,
      contentLength: entry.contentLength,
      selectedStartup: selected && entry.target == Duration.zero,
    );
    if (work.isCancelled) {
      await lease.release();
      work.check();
    }
    final registerMs = creation.elapsedMilliseconds;
    final player = VideoPlayerController.networkUrl(
      lease.playbackUri,
      viewType: VideoViewType.textureView,
      videoPlayerOptions: VideoPlayerOptions(allowBackgroundPlayback: true),
    );
    final slot = NativeFeedSlot<BrightonIOSFeedEntry, BrightonIOSRangeLease>(
      entry,
      lease,
      player,
    );
    slots.add(slot);
    BrightonIOSRangePrefetch? startupTail;
    try {
      // Overlap a bounded MP4 tail with the initial head request. Waiting for
      // AVFoundation to discover a tail moov costs another public-network RTT.
      // A three-slot decoded prediction can overlap the same bounded tail.
      // Its optional reader is cancelled as soon as initialization settles.
      if ((selected || maxPlayers == 3) &&
          entry.target == Duration.zero &&
          entry.contentLength > 1024 * 1024) {
        final offset = ((entry.contentLength - 1) ~/ 65536 - 3) * 65536;
        startupTail = lease.prefetch(
          offset: offset,
          length: entry.contentLength - offset,
        );
        record({
          'type': 'startup_tail_started',
          'resourceDigest': entry.source.key.digest,
          'bytes': entry.contentLength - offset,
        });
      }
      final initializeLimit =
          budget?.limit(const Duration(seconds: 12)) ??
          const Duration(seconds: 12);
      await work.wait(player.initialize()).timeout(initializeLimit);
      work.check();
      record({
        'type': 'source_initialized',
        'resourceDigest': entry.source.key.digest,
        'registerMs': registerMs,
        'initializeMs': creation.elapsedMilliseconds - registerMs,
      });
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
      var recoverable = error is TimeoutException;
      try {
        final stats =
            (await work
                    .wait(lease.stats())
                    .timeout(const Duration(milliseconds: 500)))
                .toJson();
        final failures = (stats['rangeRecords'] as List)
            .whereType<Map>()
            .where((row) => row['status'] == 'failed')
            .toList();
        if (failures.isNotEmpty) {
          recoverable = failures.every(
            (row) => [
              'range_incomplete',
              'transport_failed',
            ].contains(row['failureReason']),
          );
        }
        record({
          'type': 'initialization_failed',
          'resourceDigest': entry.source.key.digest,
          'ranges': stats,
        });
      } on FeedWorkCancelled {
        await retireSlot(slot);
        rethrow;
      } catch (_) {
        // Disposal below must still run when the source has been revoked.
      }
      await retireSlot(slot);
      if (recoverable) throw const FeedSupplyFailure();
      rethrow;
    } finally {
      // A faststart item may initialize without needing its tail. Free the
      // optional reader before preroll; active AV readers retain their share.
      if (startupTail != null) unawaited(startupTail.cancel());
    }
  }

  @override
  Future<bool> prepareSlot(
    NativeFeedSlot<BrightonIOSFeedEntry, BrightonIOSRangeLease> slot, {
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
    if (raw['outcome'] != 'ready') {
      record({'type': 'preparation_unavailable', ...sanitizeReceipt(raw)});
      if ([
        'preroll_interrupted',
        'preroll_timed_out',
        'cold_decode_timed_out',
      ].contains(raw['reason'])) {
        throw const FeedSupplyFailure();
      }
      return false;
    }
    if (raw['generation'] != gen ||
        raw['playerId'] != slot.id ||
        raw['resourceDigest'] != slot.entry.source.key.digest ||
        raw['targetMs'] != slot.entry.target.inMilliseconds ||
        raw['textureId'] is! int ||
        (deep &&
            (raw['ptsMs'] is! num ||
                !(raw['ptsMs'] as num).isFinite ||
                ((raw['ptsMs'] as num) - slot.entry.target.inMilliseconds)
                        .abs() >
                    200)) ||
        (!deep &&
            (raw['evidence'] != 'source_ready_not_output' ||
                raw.containsKey('ptsMs'))) ||
        raw['rate'] != 0 ||
        raw['muted'] != true ||
        raw['level'] != (deep ? 'l3_decoded_texture' : 'cold')) {
      throw StateError('Prepared Feed slot identity mismatch');
    }
    slot.entry.source.checkAccess(DateTime.now());
    slot.prepared = true;
    slot.decoded = deep;
    record({'type': 'prepared', ...sanitizeReceipt(raw)});
    return true;
  }

  @override
  bool isValidTakeReceipt(
    Map<String, Object?> raw, {
    required int gen,
    required NativeFeedSlot<BrightonIOSFeedEntry, BrightonIOSRangeLease>
    candidate,
    required BrightonIOSFeedEntry entry,
    required bool hit,
  }) =>
      raw['generation'] == gen &&
      raw['playerId'] == candidate.id &&
      raw['resourceDigest'] == entry.source.key.digest &&
      raw['targetMs'] == entry.target.inMilliseconds &&
      raw['oldStopped'] == true &&
      raw['evidence'] ==
          (hit
              ? 'prepared_texture_buffer_provided'
              : 'cold_texture_buffer_provided') &&
      raw['ptsMs'] is num &&
      (raw['ptsMs'] as num).isFinite &&
      ((raw['ptsMs'] as num) - entry.target.inMilliseconds).abs() <= 200 &&
      raw['capturedUptimeMs'] is num &&
      raw['providedUptimeMs'] is num &&
      (raw['providedUptimeMs'] as num) >= (raw['capturedUptimeMs'] as num);

  @override
  Future<void> enrichSnapshot(
    Map<String, Object?> raw,
    Map<String, Object?> clean, {
    required bool includeRanges,
  }) async {
    if (!includeRanges) return;
    final active = activeSlot;
    if (active != null && clean['activePlayerId'] == active.id) {
      try {
        final ranges = await active.lease.stats().timeout(
          const Duration(milliseconds: 500),
        );
        if (identical(active, activeSlot)) {
          clean['activeRanges'] = ranges.toJson();
        }
      } catch (_) {
        /* Optional diagnostics never block release/recovery. */
      }
    }
  }

  @override
  Map<String, Object?> sanitizeReceipt(Map<String, Object?> raw) => {
    for (final key in [
      'initListenerMs',
      'initMetadataMs',
      'initItemReadyMs',
      'initOutputMs',
      'initCompleteMs',
      'type',
      'outcome',
      'generation',
      'playerId',
      'textureId',
      'resourceDigest',
      'targetMs',
      'ptsMs',
      'rate',
      'muted',
      'disposed',
      'positionMs',
      'coldSampleCount',
      'coldFirstPTS',
      'timeControlStatus',
      'bufferedAheadMs',
      'waitingToMinimizeStalls',
      'bufferEmpty',
      'bufferGateClosed',
      'supplyEnabled',
      'level',
      'oldStopped',
      'playingIntent',
      'audioOwnerPlayerId',
      'activePlayerId',
      'evidence',
      'capturedUptimeMs',
      'providedUptimeMs',
      'nativeUptimeMs',
      'reason',
    ])
      if (raw.containsKey(key)) key: raw[key],
  };
}
