import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import 'feed_supply_failure.dart';
import 'feed_work_queue.dart';
import 'native_cache_base.dart';
import 'resource.dart';

/// One monotonic budget for source setup, prepare and texture take together.
/// Native control/release still finishes before the next item owns a slot.
class NativeFeedSelectionBudget {
  NativeFeedSelectionBudget(this.timeout);

  final Duration? timeout;
  final _clock = Stopwatch()..start();

  Duration limit(Duration fallback) {
    final total = timeout;
    if (total == null) return fallback;
    final left = total - _clock.elapsed;
    if (left <= Duration.zero) throw TimeoutException('Feed selection expired');
    return left < fallback ? left : fallback;
  }

  Future<T> wait<T>(Future<T> pending) {
    if (timeout == null) return pending;
    try {
      return pending.timeout(limit(timeout!));
    } catch (error, stack) {
      pending.ignore();
      return Future.error(error, stack);
    }
  }
}

/// Fixed default tracks, original MP4 rendition, and one explicit start target.
/// Changing any of these requires a new preparation. URLs are not slot identity.
class NativeFeedEntry {
  NativeFeedEntry({
    required this.source,
    required this.contentLength,
    this.target = Duration.zero,
  }) {
    if (contentLength <= 0 || target < Duration.zero) {
      throw ArgumentError('Invalid Feed descriptor');
    }
  }

  final MediaSource source;
  final int contentLength;
  final Duration target;

  bool matches(NativeFeedEntry other) =>
      source.key == other.source.key &&
      source.expectedETag == other.source.expectedETag &&
      contentLength == other.contentLength &&
      target == other.target;
}

/// Shared native player slot pairing an authorized descriptor, cache lease,
/// and [VideoPlayerController].
class NativeFeedSlot<
  E extends NativeFeedEntry,
  L extends NativeCacheLeaseHandle
> {
  NativeFeedSlot(this.entry, this.lease, this.player);

  final E entry;
  final L lease;
  final VideoPlayerController player;
  bool prepared = false;
  bool decoded = false;
  Map<String, Object?>? preparation;

  // Pinned video_player 2.14.1 identifier, confined to the optional adapter.
  // ignore: invalid_use_of_visible_for_testing_member
  int get id => player.playerId;
}

/// Shared state machine and slot pool coordinator for native Feed sessions
/// on Android and Apple AVFoundation.
abstract class BaseNativeFeedSession<
  E extends NativeFeedEntry,
  L extends NativeCacheLeaseHandle
>
    extends ChangeNotifier {
  BaseNativeFeedSession(this.token, this._allowL3, this.maxPlayers);

  final String token;
  final int maxPlayers;

  bool _allowL3;
  bool _playing = true;
  bool _closed = false;
  bool _foreground = true;
  bool _notifierDisposed = false;
  bool _holdingSelection = false;
  int _generation = 0;
  int _epoch = 0;

  NativeFeedSlot<E, L>? _active;
  NativeFeedSlot<E, L>? _standby;
  NativeFeedSlot<E, L>? _reserve;
  NativeFeedSlot<E, L>? _displayed;
  final _slots = <NativeFeedSlot<E, L>>{};

  Future<void> _tail = Future.value();
  late final FeedWorkQueue _work = FeedWorkQueue(enqueue: _enqueue);
  Future<void>? _closeFuture;
  Object? _releaseFailure;
  final _history = <Map<String, Object?>>[];
  int _dropped = 0;
  Map<String, Object?>? _lastNative;

  @protected
  MethodChannel get feedChannel;

  @protected
  String get routeName;

  @protected
  String get cacheScope;

  @protected
  List<String> get snapshotTopLevelKeys;

  @protected
  bool isSlotL3Ready(NativeFeedSlot<E, L> slot);

  @protected
  Map<String, Object?> sanitizeReceipt(Map<String, Object?> raw);

  @protected
  Future<void> prefetchFallbackData(E entry, FeedWorkToken work);

  @protected
  Future<NativeFeedSlot<E, L>> createSlot(
    E entry,
    FeedWorkToken work, {
    required bool selected,
    NativeFeedSelectionBudget? budget,
  });

  @protected
  Future<bool> prepareSlot(
    NativeFeedSlot<E, L> slot, {
    required bool deep,
    required FeedWorkToken work,
  });

  @protected
  bool isValidTakeReceipt(
    Map<String, Object?> raw, {
    required int gen,
    required NativeFeedSlot<E, L> candidate,
    required E entry,
    required bool hit,
  });

  @protected
  Map<String, Object?> extraTakeArgs(NativeFeedSlot<E, L> candidate) =>
      const {};

  @protected
  void beforeTake(int gen, NativeFeedSlot<E, L> candidate) {}

  @protected
  void onTakeError() {}

  @protected
  void afterTakeFinished() {}

  @protected
  void onSetPlayingStart() {}

  @protected
  void onSetPlayingState(Map<String, Object?> state) {}

  @protected
  Future<void> enrichSnapshot(
    Map<String, Object?> raw,
    Map<String, Object?> clean, {
    required bool includeRanges,
  }) async {}

  @protected
  void afterSnapshot(Map<String, Object?> raw) {}

  @protected
  void onBeforeClose() {}

  @protected
  void onAfterChannelClose() {}

  @protected
  bool get isClosed => _closed;

  @protected
  bool get isPlayingField => _playing;

  @protected
  set isPlayingField(bool value) => _playing = value;

  @protected
  bool get isForegroundField => _foreground;

  @protected
  set isForegroundField(bool value) => _foreground = value;

  @protected
  bool get isAllowL3Field => _allowL3;

  @protected
  set isAllowL3Field(bool value) => _allowL3 = value;

  @protected
  int get generation => _generation;

  @protected
  void setGeneration(int value) => _generation = value;

  @protected
  int nextGeneration() => ++_generation;

  @protected
  void bumpEpoch() => ++_epoch;

  @protected
  FeedWorkQueue get workQueue => _work;

  @protected
  NativeFeedSlot<E, L>? get activeSlot => _active;

  @protected
  NativeFeedSlot<E, L>? get displayedSlot => _displayed;

  @protected
  void setDisplayedSlot(NativeFeedSlot<E, L>? slot) => _displayed = slot;

  @protected
  Set<NativeFeedSlot<E, L>> get slots => _slots;

  VideoPlayerController? get player => _displayed?.player;

  /// Entry for the texture currently offered to the view, including a pending take.
  E? get displayedEntry => _displayed?.entry;

  E? get activeEntry => _active?.entry;

  bool get playingIntent => _playing;

  bool get allowL3 => _allowL3;

  bool get standbyReady =>
      _standby != null &&
      isSlotL3Ready(_standby!) &&
      !identical(_standby, _displayed);

  List<Map<String, Object?>> get history => List.unmodifiable(_history);

  static bool isFiniteTimestamp(Object? value) =>
      value is num && value.isFinite && value >= 0 && value <= 9e12;

  @protected
  void record(Map<String, Object?> event) {
    if (_history.length == 128) {
      _history.removeAt(0);
      _dropped++;
    }
    _history.add(Map.unmodifiable(event));
  }

  @protected
  void notify() {
    if (!_closed) notifyListeners();
  }

  bool _valid(int epoch) => !_closed && _foreground && epoch == _epoch;

  @protected
  Future<T> enqueue<T>(Future<T> Function() action) => _enqueue(action);

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final result = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        if (_releaseFailure != null) throw StateError('Native release failed');
        result.complete(await action());
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    result.future.ignore();
    return result.future;
  }

  @protected
  Future<Map<String, Object?>> callChannel(
    String method,
    Map<String, Object?> args,
  ) async {
    final raw = await feedChannel
        .invokeMapMethod<String, Object?>(method, {'feedToken': token, ...args})
        .timeout(const Duration(seconds: 13));
    if (raw == null) throw StateError('Missing native Feed reply');
    return raw;
  }

  @protected
  Future<Map<String, Object?>> interrupt({bool suspended = false}) {
    final future = callChannel('intent', {
      'generation': ++_generation,
      'playing': _playing,
      'suspended': suspended,
      'holdActive': _holdingSelection,
    });
    future.ignore();
    return future;
  }

  @protected
  Future<void> retireSlot(NativeFeedSlot<E, L>? slot) async {
    if (slot == null || !_slots.contains(slot)) return;
    final wasDisplayed = identical(_displayed, slot);
    if (identical(_standby, slot)) _standby = null;
    if (identical(_reserve, slot)) _reserve = null;
    if (identical(_active, slot)) _active = null;
    if (wasDisplayed) {
      _displayed = null;
      notify();
    }
    try {
      await slot.player.dispose().timeout(const Duration(seconds: 5));
      await slot.lease.release();
      _slots.remove(slot);
    } catch (error) {
      _releaseFailure = error;
      _playing = false;
      await interrupt();
      rethrow;
    }
  }

  NativeFeedSlot<E, L>? _idleMatch(E entry) => _slots
      .where((slot) => !identical(slot, _active) && slot.entry.matches(entry))
      .firstOrNull;

  bool isReady(E entry) => _slots.any(
    (slot) =>
        !identical(slot, _active) &&
        slot.entry.matches(entry) &&
        isSlotL3Ready(slot),
  );

  bool _readyIn(Map<String, Object?> state, NativeFeedSlot<E, L> slot) {
    final ready = state['preparedSlots'];
    if (ready is List) {
      return ready.any(
        (row) =>
            row is Map &&
            row['playerId'] == slot.id &&
            row['targetMs'] == slot.entry.target.inMilliseconds &&
            row['ready'] == true,
      );
    }
    return state['preparedPlayerId'] == slot.id &&
        state['preparedReady'] == true &&
        state['preparedTargetMs'] == slot.entry.target.inMilliseconds;
  }

  void _offer(NativeFeedSlot<E, L> slot) {
    _standby = slot;
    _reserve = _slots
        .where((other) => !identical(other, _active) && !identical(other, slot))
        .firstOrNull;
  }

  @protected
  Future<void> retireIdle() async {
    for (final slot
        in _slots.where((slot) => !identical(slot, _active)).toList()) {
      await retireSlot(slot);
    }
  }

  Future<void> _makeRoom() async {
    final limit = _allowL3 ? maxPlayers : 1;
    while (_slots.length >= limit) {
      // Preserve the latest prediction when replacing the older idle slot.
      final victim = _reserve ?? _standby;
      if (victim == null) throw StateError('No idle Feed slot');
      await retireSlot(victim);
    }
  }

  /// Stable prediction only: no playback, audio grant or user progress update.
  /// Call again when direction changes. A cancelled build is fully retired
  /// before another player is created, including slow initialization.
  Future<void> warm(E entry) {
    if (_closed) throw StateError('Feed closed');
    if (_work.hasSelection) return Future.value();
    final epoch = ++_epoch;
    final interruptFuture = interrupt();
    return _work.submit<void>(
      FeedWorkKind.prediction,
      (work) async {
        await interruptFuture;
        if (!_valid(epoch)) return;
        final existing = _idleMatch(entry);
        final state = await snapshot();
        if (existing?.prepared == true && _readyIn(state, existing!)) {
          _offer(existing);
          return;
        }
        if (!_valid(epoch)) return;
        _allowL3 = _allowL3 && state['allowL3'] == true;
        if (_allowL3 && state['mayWarmDeep'] == false) {
          record({
            'type': 'warm_deferred_current',
            'resourceDigest': entry.source.key.digest,
          });
          return;
        }
        if (!_allowL3) {
          await retireIdle();
          await prefetchFallbackData(entry, work);
          return;
        }
        NativeFeedSlot<E, L>? slot;
        try {
          if (existing == null) await _makeRoom();
          if (!_valid(epoch)) return;
          slot = existing ?? await createSlot(entry, work, selected: false);
          _offer(slot);
          if (!_valid(epoch) ||
              !await prepareSlot(slot, deep: true, work: work) ||
              !_valid(epoch)) {
            await retireSlot(slot);
          }
        } on FeedWorkCancelled {
          await retireSlot(slot);
          rethrow;
        } catch (_) {
          await retireSlot(slot);
          record({
            'type': 'warm_unavailable',
            'resourceDigest': entry.source.key.digest,
          });
        }
        notify();
      },
      onSkipped: () {
        record({
          'type': 'work_superseded',
          'resourceDigest': entry.source.key.digest,
        });
      },
    );
  }

  /// Commits the selected slot. The view must mount [player] when notified;
  /// without this view's attachment/consumption native rolls back the old intent.
  Future<Map<String, Object?>?> activate(
    E entry, {
    bool holdPrevious = false,
    Duration? selectionTimeout,
  }) {
    if (selectionTimeout != null && selectionTimeout <= Duration.zero) {
      throw ArgumentError('Selection budget must be positive');
    }
    final budget = NativeFeedSelectionBudget(selectionTimeout);
    final timing = Stopwatch()..start();
    if (_closed) throw StateError('Feed closed');
    entry.source.checkAccess(DateTime.now());
    _holdingSelection = holdPrevious;
    final epoch = ++_epoch;
    final interruptFuture = interrupt();
    return _work.submit<Map<String, Object?>?>(
      FeedWorkKind.selection,
      (work) async {
        final queuedMs = timing.elapsedMilliseconds;
        var sourceMs = queuedMs;
        await interruptFuture;
        if (!_valid(epoch)) return null;
        final Map<String, Object?> state;
        try {
          state = await budget.wait(snapshot());
        } on TimeoutException {
          throw const FeedSupplyFailure();
        }
        if (!_valid(epoch)) return null;
        _allowL3 = _allowL3 && state['allowL3'] == true;
        var slot = _idleMatch(entry);
        final hit =
            _allowL3 &&
            slot?.prepared == true &&
            slot!.entry.matches(entry) &&
            _readyIn(state, slot);
        if (!hit) {
          if (slot != null && (slot.prepared || maxPlayers == 2)) {
            await retireSlot(slot);
            slot = null;
          }
          if (!_allowL3) {
            await retireIdle();
            await retireSlot(_active);
            slot = null;
            notify();
          }
          if (!_valid(epoch)) return null;
          if (slot == null) await _makeRoom();
          if (!_valid(epoch)) return null;
          slot ??= await createSlot(
            entry,
            work,
            selected: true,
            budget: budget,
          );
          _offer(slot);
          sourceMs = timing.elapsedMilliseconds;
          try {
            budget.limit(const Duration(seconds: 13));
            if (!_valid(epoch) ||
                !await budget.wait(
                  prepareSlot(slot, deep: false, work: work),
                ) ||
                !_valid(epoch)) {
              await retireSlot(slot);
              return null;
            }
          } catch (error) {
            await interrupt();
            await retireSlot(slot);
            if (error is TimeoutException) throw const FeedSupplyFailure();
            rethrow;
          }
        }
        final preparedMs = timing.elapsedMilliseconds;
        if (hit) sourceMs = preparedMs;
        work.check();
        final candidate = slot;
        entry.source.checkAccess(DateTime.now());
        final previous = _active;
        try {
          budget.limit(const Duration(seconds: 13));
        } on TimeoutException {
          await interrupt();
          await retireSlot(candidate);
          throw const FeedSupplyFailure();
        }
        final gen = ++_generation;
        final pending = callChannel('take', {
          'generation': gen,
          'playerId': candidate.id,
          'oldPlayerId': previous?.id,
          'resourceDigest': entry.source.key.digest,
          'targetMs': entry.target.inMilliseconds,
          ...extraTakeArgs(candidate),
        });
        beforeTake(gen, candidate);
        _displayed = candidate;
        notify();
        Map<String, Object?> raw;
        try {
          raw = await budget.wait(work.wait(pending));
        } catch (error) {
          // A channel timeout must cancel the native transaction before any
          // candidate is disposed or previous output is restored.
          final interrupted = await interrupt();
          // Take may have committed just before the Dart budget expired.
          // Reconcile ownership before disposal and the next oldPlayerId.
          if (interrupted['activePlayerId'] == candidate.id) {
            _active = candidate;
          } else if (interrupted['activePlayerId'] == null) {
            _active = null;
          }
          _displayed = _active;
          onTakeError();
          await retireSlot(candidate);
          notify();
          if (error is TimeoutException) throw const FeedSupplyFailure();
          rethrow;
        }
        final handoffMs = timing.elapsedMilliseconds;
        if (raw['outcome'] == 'committed') {
          if (!isValidTakeReceipt(
            raw,
            gen: gen,
            candidate: candidate,
            entry: entry,
            hit: hit,
          )) {
            _playing = false;
            _foreground = false;
            ++_epoch;
            _work.cancel();
            await interrupt(suspended: true);
            throw StateError('Invalid native Feed handoff receipt');
          }
          _holdingSelection = false;
          _active = candidate;
          _standby = _slots
              .where(
                (other) =>
                    !identical(other, candidate) && !identical(other, previous),
              )
              .firstOrNull;
          _displayed = candidate;
          if (maxPlayers == 3 && _allowL3 && previous != null) {
            previous.prepared = false;
            previous.decoded = false;
            previous.preparation = null;
            _reserve = previous;
          } else {
            await retireSlot(previous);
          }
        } else {
          _displayed = _active;
          await retireSlot(candidate);
        }
        afterTakeFinished();
        final event = <String, Object?>{
          'type': 'activation',
          'timingMs': {
            'queueWait': queuedMs,
            'sourceSetup': sourceMs - queuedMs,
            'prepare': preparedMs - sourceMs,
            'handoff': handoffMs - preparedMs,
            'cleanup': timing.elapsedMilliseconds - handoffMs,
            'total': timing.elapsedMilliseconds,
          },
          'path': hit
              ? 'l3_reuse'
              : _allowL3
              ? 'cold'
              : 'data_only_reprepare',
          ...sanitizeReceipt(raw),
        };
        record(event);
        notify();
        return Map.unmodifiable(event);
      },
      onSkipped: () {
        record({
          'type': 'work_superseded',
          'resourceDigest': entry.source.key.digest,
        });
        return null;
      },
    );
  }

  Future<bool> seek(Duration target) {
    final slot = _active;
    if (_closed ||
        !_foreground ||
        slot == null ||
        !identical(slot, _displayed)) {
      return Future.value(false);
    }
    slot.entry.source.checkAccess(DateTime.now());
    final duration = slot.player.value.duration.inMilliseconds;
    if (duration <= 0) return Future.value(false);
    final position = target.inMilliseconds
        .clamp(0, max(0, duration - 50))
        .toInt();
    final epoch = ++_epoch;
    final interruptFuture = interrupt();
    return _work.submit<bool>(FeedWorkKind.selection, (work) async {
      await interruptFuture;
      if (!_valid(epoch) || !identical(slot, _active)) return false;
      await work
          .wait(slot.player.seekTo(Duration(milliseconds: position)))
          .timeout(const Duration(seconds: 3));
      if (!_valid(epoch) || !identical(slot, _active)) return false;
      slot.entry.source.checkAccess(DateTime.now());
      // VideoPlayerController.seekTo applies its cached play/pause value.
      // The native Feed owns intent; reapply only under the same selection.
      await interrupt();
      if (!_valid(epoch) || !identical(slot, _active)) return false;
      record({
        'type': 'seek',
        'resourceDigest': slot.entry.source.key.digest,
        'targetMs': position,
      });
      notify();
      return true;
    }, onSkipped: () => false);
  }

  Future<void> setPlaying(bool playing, {bool holdPrevious = false}) {
    if (_closed) return Future.value();
    ++_epoch;
    _work.cancel();
    _playing = playing;
    _holdingSelection = holdPrevious;
    onSetPlayingStart();
    final pending = interrupt();
    return _enqueue(() async {
      final state = await pending;
      onSetPlayingState(state);
      final id = state['activePlayerId'];
      _active = _slots.where((slot) => slot.id == id).firstOrNull;
      _displayed = _active;
      await retireIdle();
      notify();
    });
  }

  Future<void> suspend() {
    if (_closed) return Future.value();
    ++_epoch;
    _work.cancel();
    _foreground = false;
    _playing = false;
    final pending = interrupt(suspended: true);
    return _enqueue(() async {
      await pending;
      await retireIdle();
      _displayed = _active;
      notify();
    });
  }

  Future<void> foreground() async {
    if (_closed) return;
    final state = await callChannel('resume', {'generation': ++_generation});
    _foreground = state['foreground'] == true;
  }

  Future<void> disableL3() {
    if (_closed) return Future.value();
    ++_epoch;
    _work.cancel();
    _allowL3 = false;
    final pending = callChannel('budget', {
      'generation': ++_generation,
      'allowL3': false,
    });
    pending.ignore();
    return _enqueue(() async {
      await pending;
      await retireIdle();
      notify();
    });
  }

  Future<Map<String, Object?>> snapshot({bool includeRanges = false}) async {
    final raw = await callChannel('snapshot', {});
    final players = raw['players'];
    if (players is! List ||
        players.length > maxPlayers ||
        raw['events'] is! List ||
        (raw['events'] as List).length > 128 ||
        raw['droppedEvents'] is! int) {
      throw StateError('Invalid native Feed state');
    }
    final clean = <String, Object?>{
      for (final key in snapshotTopLevelKeys) key: raw[key],
      if (raw['dataBuffer'] is Map)
        'dataBuffer': {
          for (final key in ['allowed', 'bufferedAheadMs', 'highMs', 'lowMs'])
            key: (raw['dataBuffer'] as Map)[key],
        },
      if (raw['preparedSlots'] is List)
        'preparedSlots': [
          for (final row in (raw['preparedSlots'] as List).take(maxPlayers))
            if (row is Map)
              {
                for (final key in ['playerId', 'targetMs', 'ready'])
                  key: row[key],
              },
        ],
      'players': [
        for (final row in players)
          sanitizeReceipt(Map<String, Object?>.from(row as Map)),
      ],
      'events': [
        for (final row in raw['events'] as List)
          sanitizeReceipt(Map<String, Object?>.from(row as Map)),
      ],
    };
    await enrichSnapshot(raw, clean, includeRanges: includeRanges);
    _lastNative = clean;
    afterSnapshot(raw);
    return clean;
  }

  Map<String, Object?> toJson() => {
    'schema': 1,
    'route': routeName,
    'events': history,
    'pendingWorkCount': _work.pendingCount,
    'maxPlayers': maxPlayers,
    'droppedEvents': _dropped,
    'native': _lastNative,
    'visibleFrameAcceptance': 'not_evaluated',
    'physicalDeviceAcceptance': false,
    'cacheScope': cacheScope,
  };

  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    _closed = true;
    onBeforeClose();
    ++_epoch;
    _work.cancel();
    _playing = false;
    await interrupt(suspended: true);
    await _tail;
    for (final slot in _slots.toList()) {
      await retireSlot(slot);
    }
    await feedChannel
        .invokeMethod<void>('close', {'feedToken': token})
        .timeout(const Duration(seconds: 5));
    onAfterChannelClose();
    if (!_notifierDisposed) {
      _notifierDisposed = true;
      super.dispose();
    }
  }

  @override
  void dispose() {
    if (_notifierDisposed) return;
    close().ignore();
    _notifierDisposed = true;
    super.dispose();
  }
}
