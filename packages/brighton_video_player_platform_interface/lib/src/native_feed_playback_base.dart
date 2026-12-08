import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:video_player/video_player.dart';

import 'feed_playback.dart';
import 'feed_supply_failure.dart';
import 'native_cache_base.dart';
import 'native_feed_session_base.dart';

/// Shared [BrightonFeedPlayback] adapter orchestrating lifecycle, polling,
/// selection timeout budgeting, LRU ID mapping, and bounded data prefetch over
/// a [BaseNativeFeedSession].
abstract class BaseNativeFeedPlayback<
  E extends NativeFeedEntry,
  S extends BaseNativeFeedSession<E, NativeCacheLeaseHandle>
>
    extends BrightonFeedPlayback {
  BaseNativeFeedPlayback({this.fit = BoxFit.contain});

  final BoxFit fit;

  S? _feed;
  Future<void>? _opening;
  Future<void>? _closing;
  Timer? _clock;
  bool _closed = false;
  bool _polling = false;
  bool _disposed = false;
  bool _playingIntent = true;
  final _dataHeads = <Map<String, Object?>>[];
  int _revision = 0;
  String? _selectedItem;
  final _ids = <(String, String?, int), String>{};

  @protected
  S? get session => _feed;

  @protected
  void ensurePlatformRegistered();

  @protected
  Future<S> openSession();

  @protected
  E createEntry(BrightonFeedMedia media);

  @protected
  Future<bool> checkPrefetchAllowed(S feed);

  @protected
  bool get monitorPrefetchWater => false;

  @protected
  Duration get prefetchWaterInterval => const Duration(milliseconds: 200);

  @protected
  Future<NativeCacheLeaseHandle> registerPrefetchLease(BrightonFeedMedia media);

  @protected
  NativePrefetchHandle startPrefetchTask(
    NativeCacheLeaseHandle lease,
    int length,
  );

  @protected
  Widget buildSessionVideo(
    BuildContext context,
    S feed,
    VideoPlayerController player,
  );

  (String, String?, int) _identity(E entry) =>
      (entry.source.key.digest, entry.source.expectedETag, entry.contentLength);

  @override
  String? get displayedItemId {
    final entry = _feed?.displayedEntry;
    return entry == null ? null : _ids[_identity(entry)];
  }

  @override
  String? get activeItemId {
    final entry = _feed?.activeEntry;
    return entry == null ? null : _ids[_identity(entry)];
  }

  @override
  bool get playingIntent => _feed?.playingIntent ?? _playingIntent;

  @override
  Future<void> open() {
    if (_closed) return Future.error(StateError('Feed playback is closed'));
    return _opening ??= _open();
  }

  Future<void> _open() async {
    ensurePlatformRegistered();
    final feed = await openSession();
    if (_closed) {
      await feed.close();
      return;
    }
    _feed = feed;
    feed.addListener(_changed);
    _clock = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => unawaited(_poll()),
    );
    _changed();
  }

  void _changed() {
    _playingIntent = _feed?.playingIntent ?? _playingIntent;
    if (!_closed && !_disposed) notifyListeners();
  }

  Future<void> _poll() async {
    final feed = _feed;
    final player = feed?.player;
    final id = activeItemId;
    if (_closed ||
        _polling ||
        player == null ||
        id == null ||
        displayedItemId != id) {
      return;
    }
    if (player.value.hasError) {
      if (progress.value.itemId != id || progress.value.error == null) {
        progress.value = BrightonFeedProgress(
          itemId: id,
          playing: playingIntent,
          error: StateError('Video playback failed'),
        );
      }
      return;
    }
    if (!player.value.isInitialized) return;
    _polling = true;
    final revision = _revision;
    try {
      final position = await player.position.timeout(
        const Duration(milliseconds: 700),
      );
      if (!_closed &&
          !_disposed &&
          revision == _revision &&
          identical(player, _feed?.player) &&
          position != null) {
        final previous = progress.value;
        progress.value = BrightonFeedProgress(
          itemId: id,
          position: position,
          duration: player.value.duration,
          playing: playingIntent,
          // A native keep-up hint can remain false while video advances.
          buffering:
              player.value.isBuffering &&
              playingIntent &&
              previous.itemId == id &&
              previous.position == position,
        );
      }
    } catch (_) {
      /* A delayed position query must not replace the selected source. */
    } finally {
      _polling = false;
    }
  }

  @override
  Future<void> reset() async {
    ++_revision;
    _clock?.cancel();
    _clock = null;
    await _opening;
    if (_closed) return;
    final wasPlaying = playingIntent;
    final old = _feed;
    _feed = null;
    old?.removeListener(_changed);
    progress.value = const BrightonFeedProgress();
    _changed();
    await old?.close();
    if (_closed) return;
    _ids.clear();
    _opening = null;
    await open();
    if (!wasPlaying && !_closed) await _feed?.setPlaying(false);
  }

  @override
  Future<bool> select(String itemId, BrightonFeedMedia media) =>
      _select(itemId, media);

  // Preserve the separate first-entry startup policy across native platforms.
  @override
  Duration? get selectionTimeout =>
      _selectedItem == null ? null : const Duration(seconds: 16);

  @override
  Future<bool> selectWithin(
    String itemId,
    BrightonFeedMedia media,
    Duration timeout,
  ) => _select(itemId, media, timeout: timeout);

  Future<bool> _select(
    String itemId,
    BrightonFeedMedia media, {
    Duration? timeout,
  }) async {
    final clock = Stopwatch()..start();
    await open();
    final remaining = timeout == null ? null : timeout - clock.elapsed;
    if (remaining != null && remaining <= Duration.zero) {
      throw const FeedSupplyFailure();
    }
    final revision = ++_revision;
    _selectedItem = itemId;
    final feed = _feed!;
    final entry = createEntry(media);
    final identity = _identity(entry);
    _ids.remove(identity);
    _ids[identity] = itemId;
    while (_ids.length > 8) {
      final stale = _ids.keys.firstWhere(
        (key) =>
            key != identity &&
            _ids[key] != activeItemId &&
            _ids[key] != displayedItemId,
        orElse: () => _ids.keys.first,
      );
      if (stale == identity) break;
      _ids.remove(stale);
    }
    final result = await feed.activate(
      entry,
      holdPrevious: true,
      selectionTimeout: remaining,
    );
    if (_closed || revision != _revision || !identical(feed, _feed)) {
      return false;
    }
    if (result?['outcome'] != 'committed') return false;
    await feed.player?.setLooping(true);
    if (_closed || revision != _revision) return false;
    // A cached take can finish before the 250ms clock poll. Publish the new
    // item's real duration now so an immediate pause/scrub is not disabled by
    // the previous item's (or empty) progress metadata.
    progress.value = BrightonFeedProgress(
      itemId: itemId,
      duration: feed.player!.value.duration,
      playing: playingIntent,
    );
    unawaited(_poll());
    _changed();
    return true;
  }

  @override
  Future<void> warm(BrightonFeedMedia media) async {
    if (!_closed) await _feed?.warm(createEntry(media));
  }

  @override
  Future<bool> prefetchData(
    BrightonFeedMedia media,
    Future<void> cancelled,
  ) async {
    final watch = Stopwatch()..start();
    final feed = _feed;
    if (_closed || feed == null || !playingIntent) return false;
    final revision = _revision;
    var stale = false;
    NativePrefetchHandle? task;
    Timer? waterMonitor;
    var checkingWater = false;
    var waterStopped = false;
    cancelled.then<void>((_) async {
      stale = true;
      await task?.cancel();
    }).ignore();
    final allowed = await checkPrefetchAllowed(feed);
    if (stale || _closed || revision != _revision || !allowed) {
      return false;
    }
    final lease = await registerPrefetchLease(media);
    try {
      if (stale || _closed || revision != _revision) return false;
      task = startPrefetchTask(
        lease,
        math.min(256 * 1024, media.contentLength),
      );
      if (monitorPrefetchWater) {
        waterMonitor = Timer.periodic(prefetchWaterInterval, (_) async {
          if (checkingWater || stale || _closed) return;
          checkingWater = true;
          try {
            final stillAllowed = await checkPrefetchAllowed(feed);
            if (stale || _closed || revision != _revision || !stillAllowed) {
              waterStopped = true;
              await task?.cancel();
            }
          } catch (_) {
            waterStopped = true;
            await task?.cancel();
          } finally {
            checkingWater = false;
          }
        });
      }
      try {
        await task.done;
      } catch (_) {
        if (waterStopped || stale) return false;
        rethrow;
      }
      waterMonitor?.cancel();
      try {
        final stats = (await lease.stats().timeout(
          const Duration(milliseconds: 500),
        )).toJson();
        if (_dataHeads.length == 16) _dataHeads.removeAt(0);
        _dataHeads.add({
          'resourceDigest': media.source.key.digest,
          'elapsedMs': watch.elapsedMilliseconds,
          for (final key in [
            'prefetchHttpRequests',
            'prefetchUpstreamBytes',
            'prefetchCachedBytes',
          ])
            if (stats.containsKey(key)) key: stats[key],
        });
      } catch (_) {
        /* Optional metrics never turn cached bytes into a load failure. */
      }
      return !stale && !_closed && !waterStopped;
    } finally {
      waterMonitor?.cancel();
      task = null;
      await lease.release();
    }
  }

  @override
  bool get usesDecodedPreload => _feed?.allowL3 == true;

  @override
  bool isReady(BrightonFeedMedia media) =>
      _feed?.isReady(createEntry(media)) == true;

  @override
  bool waitsForCurrentBuffer(BrightonFeedMedia media) =>
      _feed?.history
          .where((row) => row['resourceDigest'] == media.source.key.digest)
          .lastOrNull?['type'] ==
      'warm_deferred_current';

  @override
  Widget buildVideo(BuildContext context) {
    final feed = _feed;
    final player = feed?.player;
    if (feed == null || player == null || !player.value.isInitialized) {
      return const SizedBox();
    }
    return buildSessionVideo(context, feed, player);
  }

  @override
  Future<void> setPlaying(bool playing) async {
    _playingIntent = playing;
    ++_revision;
    await _feed?.setPlaying(
      playing,
      holdPrevious: playing && activeItemId != _selectedItem,
    );
    unawaited(_poll());
    _changed();
  }

  @override
  Future<bool> seek(Duration target) async {
    ++_revision;
    final feed = _feed;
    final player = feed?.player;
    if (_closed || player == null) return false;
    final ok = await feed!.seek(target);
    if (ok && identical(player, _feed?.player)) {
      await _poll();
    }
    return ok;
  }

  @override
  Future<void> suspend() async {
    _playingIntent = false;
    ++_revision;
    await _feed?.suspend();
    _changed();
  }

  @override
  Future<void> foreground() async {
    if (!_closed) await _feed?.foreground();
    _changed();
  }

  Future<void> snapshot({bool includeRanges = false}) async {
    await _feed?.snapshot(includeRanges: includeRanges);
  }

  Future<void> disableL3() async {
    await _feed?.disableL3();
    _changed();
  }

  @override
  Map<String, Object?> get diagnostics => {
    ...?_feed?.toJson(),
    'dataHeads': List<Map<String, Object?>>.unmodifiable(_dataHeads),
  };

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    ++_revision;
    _clock?.cancel();
    final feed = _feed;
    _feed = null;
    feed?.removeListener(_changed);
    await feed?.close();
    await _opening;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    close().ignore();
    progress.dispose();
    super.dispose();
  }
}
