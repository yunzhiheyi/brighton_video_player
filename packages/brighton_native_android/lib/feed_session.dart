import 'dart:async';
import 'dart:math';

import 'package:brighton_video_player/brighton_feed.dart'
    show BrightonFeedVideoLayout;
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import 'shared_cache.dart';

const _feedChannel = MethodChannel('brighton.dev/android_feed');

/// One monotonic budget for source setup, prepare and texture take together.
/// Native control/release still finishes before the next item owns a slot.
class _SelectionBudget {
  _SelectionBudget(this.timeout);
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
class BrightonAndroidFeedEntry {
  BrightonAndroidFeedEntry({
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
  bool matches(BrightonAndroidFeedEntry other) =>
      source.key == other.source.key &&
      source.expectedETag == other.source.expectedETag &&
      contentLength == other.contentLength &&
      target == other.target;
}

class _Slot {
  _Slot(this.entry, this.lease, this.player);
  final BrightonAndroidFeedEntry entry;
  final BrightonNativeCacheLease lease;
  final VideoPlayerController player;
  bool prepared = false;
  Map<String, Object?>? preparation;
  // Pinned video_player 2.14.1 identifier, confined to the optional adapter.
  // ignore: invalid_use_of_visible_for_testing_member
  int get id => player.playerId;
}

/// Opt-in Android native Feed. A negotiated two/three session budget, with a single native
/// audio grant. Its retained decoder/Surface is a prototype L3 capability.
/// Renderer evidence and Flutter attachment are not proof of OS visibility.
/// Open only after releasing the previous route's players. Close before leaving.
class BrightonAndroidFeedSession extends ChangeNotifier {
  BrightonAndroidFeedSession._(this._token, this._allowL3, this.maxPlayers);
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
          args['feedToken'] == owner._token &&
          args['state'] is Map) {
        owner._nativeControl(Map<String, Object?>.from(args['state'] as Map));
      }
    });
    await session.snapshot();
    if (!allowL3) await session.disableL3();
    return session;
  }

  static BrightonAndroidFeedSession? _owner;
  final String _token;
  final int maxPlayers;
  bool _allowL3;
  bool _playing = true, _closed = false, _foreground = true;
  bool _notifierDisposed = false;
  int _generation = 0, _epoch = 0, _controlRevision = 0;
  _Slot? _active, _standby, _reserve, _displayed;
  Map<String, Object?>? _attachment;
  int? _attachmentScheduled;
  final _slots = <_Slot>{};
  Future<void> _tail = Future.value();
  late final FeedWorkQueue _work = FeedWorkQueue(enqueue: _enqueue);
  Future<void>? _closeFuture;
  Object? _releaseFailure;
  final _history = <Map<String, Object?>>[];
  int _dropped = 0;
  Map<String, Object?>? _lastNative;
  VideoPlayerController? get player => _displayed?.player;

  /// Entry for the texture currently offered to the view, including a pending take.
  BrightonAndroidFeedEntry? get displayedEntry => _displayed?.entry;
  BrightonAndroidFeedEntry? get activeEntry => _active?.entry;
  bool _holdingSelection = false;
  bool get playingIntent => _playing;
  bool get allowL3 => _allowL3;
  bool get standbyReady =>
      _standby?.prepared == true &&
      !identical(_standby, _displayed) &&
      _standby?.preparation?['level'] == 'l3_renderer_surface';
  List<Map<String, Object?>> get history => List.unmodifiable(_history);

  void _record(Map<String, Object?> event) {
    if (_history.length == 128) {
      _history.removeAt(0);
      _dropped++;
    }
    _history.add(Map.unmodifiable(event));
  }

  void _nativeControl(Map<String, Object?> state) {
    if (_closed ||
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
        (revision == _controlRevision && gen < _generation)) {
      return;
    }
    final revoked = revision > _controlRevision;
    _controlRevision = revision;
    _generation = max(_generation, gen);
    final cancelled =
        revoked ||
        (_playing && state['playingIntent'] == false) ||
        (_foreground && state['foreground'] == false) ||
        (_allowL3 && state['allowL3'] == false);
    _playing = state['playingIntent'] == true;
    _foreground = state['foreground'] == true;
    _allowL3 = _allowL3 && state['allowL3'] == true;
    if (cancelled) {
      ++_epoch;
      _work.cancel();
      _attachment = null;
      _record({
        'type': 'native_control_revoked',
        'generation': state['generation'],
      });
      _enqueue(() async {
        await _retireIdle();
        _displayed = _active;
        _notify();
      }).ignore();
    }
    _notify();
  }

  void _notify() {
    if (!_closed) notifyListeners();
  }

  bool _valid(int epoch) => !_closed && _foreground && epoch == _epoch;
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

  Future<Map<String, Object?>> _call(
    String method,
    Map<String, Object?> args,
  ) async {
    final raw = await _feedChannel
        .invokeMapMethod<String, Object?>(method, {
          'feedToken': _token,
          'controlRevision': _controlRevision,
          ...args,
        })
        .timeout(const Duration(seconds: 13));
    if (raw == null) throw StateError('Missing native Feed reply');
    if (raw['controlRevision'] is int &&
        (raw['controlRevision'] as int) > _controlRevision) {
      _nativeControl(raw);
    }
    return raw;
  }

  Future<Map<String, Object?>> _interrupt({bool suspended = false}) {
    final future = _call('intent', {
      'generation': ++_generation,
      'playing': _playing,
      'suspended': suspended,
      'holdActive': _holdingSelection,
    });
    future.ignore();
    return future;
  }

  Future<_Slot> _create(
    BrightonAndroidFeedEntry entry,
    FeedWorkToken work, {
    _SelectionBudget? budget,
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
    final slot = _Slot(entry, lease, player);
    _slots.add(slot);
    try {
      final initializeLimit =
          budget?.limit(const Duration(seconds: 12)) ??
          const Duration(seconds: 12);
      await work.wait(player.initialize()).timeout(initializeLimit);
      work.check();
      return slot;
    } on FeedWorkCancelled {
      await _retire(slot);
      _record({
        'type': 'initialization_cancelled',
        'resourceDigest': entry.source.key.digest,
        'cancelToReleaseMs': work.cancellationAgeMs,
      });
      rethrow;
    } catch (error) {
      await _retire(slot);
      if (error is TimeoutException ||
          (error is PlatformException &&
              error.details is Map &&
              (error.details as Map)['retryableSupply'] == true)) {
        throw const FeedSupplyFailure();
      }
      rethrow;
    }
  }

  Future<void> _retire(_Slot? slot) async {
    if (slot == null || !_slots.contains(slot)) return;
    final wasDisplayed = identical(_displayed, slot);
    if (identical(_standby, slot)) _standby = null;
    if (identical(_reserve, slot)) _reserve = null;
    if (identical(_active, slot)) _active = null;
    if (wasDisplayed) {
      _displayed = null;
      _notify();
    }
    try {
      await slot.player.dispose().timeout(const Duration(seconds: 5));
      await slot.lease.release();
      _slots.remove(slot);
    } catch (error) {
      _releaseFailure = error;
      _playing = false;
      await _interrupt();
      rethrow;
    }
  }

  _Slot? _idleMatch(BrightonAndroidFeedEntry entry) => _slots
      .where((slot) => !identical(slot, _active) && slot.entry.matches(entry))
      .firstOrNull;

  bool isReady(BrightonAndroidFeedEntry entry) => _slots.any(
    (slot) =>
        !identical(slot, _active) &&
        slot.entry.matches(entry) &&
        slot.prepared &&
        slot.preparation?['level'] == 'l3_renderer_surface',
  );

  bool _readyIn(Map<String, Object?> state, _Slot slot) {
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

  void _offer(_Slot slot) {
    _standby = slot;
    _reserve = _slots
        .where((other) => !identical(other, _active) && !identical(other, slot))
        .firstOrNull;
  }

  Future<void> _retireIdle() async {
    for (final slot
        in _slots.where((slot) => !identical(slot, _active)).toList()) {
      await _retire(slot);
    }
  }

  Future<void> _makeRoom() async {
    final limit = _allowL3 ? maxPlayers : 1;
    while (_slots.length >= limit) {
      // Preserve the latest prediction when replacing the older idle slot.
      final victim = _reserve ?? _standby;
      if (victim == null) throw StateError('No idle Feed slot');
      await _retire(victim);
    }
  }

  Future<bool> _prepare(
    _Slot slot, {
    required bool deep,
    required FeedWorkToken work,
  }) async {
    slot.entry.source.checkAccess(DateTime.now());
    final gen = ++_generation;
    final raw = await work.wait(
      _call('prepare', {
        'generation': gen,
        'playerId': slot.id,
        'resourceDigest': slot.entry.source.key.digest,
        'targetMs': slot.entry.target.inMilliseconds,
        'deep': deep,
      }),
    );
    work.check();
    if (_closed || !_slots.contains(slot) || gen != _generation) return false;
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
    slot.preparation = _receipt(raw);
    slot.entry.source.checkAccess(DateTime.now());
    slot.prepared = true;
    _record({'type': 'prepared', ..._receipt(raw)});
    return true;
  }

  /// Stable prediction only: no playback, audio grant or user progress update.
  /// Call again when direction changes. A cancelled build is fully retired
  /// before another player is created, including slow initialization.
  Future<void> warm(BrightonAndroidFeedEntry entry) {
    if (_closed) throw StateError('Feed closed');
    if (_work.hasSelection) return Future.value();
    final epoch = ++_epoch;
    final interrupt = _interrupt();
    return _work.submit<void>(
      FeedWorkKind.prediction,
      (work) async {
        await interrupt;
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
          _record({
            'type': 'warm_deferred_current',
            'resourceDigest': entry.source.key.digest,
          });
          return;
        }
        if (!_allowL3) {
          await _retireIdle();
          final lease = await BrightonAndroidSharedCache().register(
            entry.source,
            contentLength: entry.contentLength,
          );
          try {
            work.check();
            await work.wait(
              lease.prefetch(length: min(256 * 1024, entry.contentLength)).done,
            );
            _record({
              'type': 'data_window',
              'resourceDigest': entry.source.key.digest,
            });
          } finally {
            await lease.release();
          }
          return;
        }
        _Slot? slot;
        try {
          if (existing == null) await _makeRoom();
          if (!_valid(epoch)) return;
          slot = existing ?? await _create(entry, work);
          _offer(slot);
          if (!_valid(epoch) ||
              !await _prepare(slot, deep: true, work: work) ||
              !_valid(epoch)) {
            await _retire(slot);
          }
        } on FeedWorkCancelled {
          await _retire(slot);
          rethrow;
        } catch (_) {
          await _retire(slot);
          _record({
            'type': 'warm_unavailable',
            'resourceDigest': entry.source.key.digest,
          });
        }
        _notify();
      },
      onSkipped: () {
        _record({
          'type': 'work_superseded',
          'resourceDigest': entry.source.key.digest,
        });
      },
    );
  }

  /// Commits the selected slot. The view must mount [player] when notified;
  /// without this view's attachment ack native rolls back the old intent.
  Future<Map<String, Object?>?> activate(
    BrightonAndroidFeedEntry entry, {
    bool holdPrevious = false,
    Duration? selectionTimeout,
  }) {
    if (selectionTimeout != null && selectionTimeout <= Duration.zero) {
      throw ArgumentError('Selection budget must be positive');
    }
    final budget = _SelectionBudget(selectionTimeout);
    final timing = Stopwatch()..start();
    if (_closed) throw StateError('Feed closed');
    entry.source.checkAccess(DateTime.now());
    _holdingSelection = holdPrevious;
    final epoch = ++_epoch;
    final interrupt = _interrupt();
    return _work.submit<Map<String, Object?>?>(
      FeedWorkKind.selection,
      (work) async {
        final queuedMs = timing.elapsedMilliseconds;
        var sourceMs = queuedMs;
        await interrupt;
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
            await _retire(slot);
            slot = null;
          }
          if (!_allowL3) {
            await _retireIdle();
            await _retire(_active);
            slot = null;
            _notify();
          }
          if (!_valid(epoch)) return null;
          if (slot == null) await _makeRoom();
          if (!_valid(epoch)) return null;
          slot ??= await _create(entry, work, budget: budget);
          _offer(slot);
          sourceMs = timing.elapsedMilliseconds;
          try {
            budget.limit(const Duration(seconds: 13));
            if (!_valid(epoch) ||
                !await budget.wait(_prepare(slot, deep: false, work: work)) ||
                !_valid(epoch)) {
              await _retire(slot);
              return null;
            }
          } catch (error) {
            await _interrupt();
            await _retire(slot);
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
          await _interrupt();
          await _retire(candidate);
          throw const FeedSupplyFailure();
        }
        final gen = ++_generation;
        final pending = _call('take', {
          'generation': gen,
          'playerId': candidate.id,
          'oldPlayerId': previous?.id,
          'resourceDigest': entry.source.key.digest,
          'targetMs': entry.target.inMilliseconds,
          'surfaceGeneration': candidate.preparation!['surfaceGeneration'],
        });
        _attachment = {
          'generation': gen,
          'playerId': candidate.id,
          'textureId': candidate.preparation!['textureId'],
          'surfaceGeneration': candidate.preparation!['surfaceGeneration'],
        };
        _displayed = candidate;
        _notify();
        Map<String, Object?> raw;
        try {
          raw = await budget.wait(work.wait(pending));
        } catch (error) {
          // A channel timeout must cancel the native transaction before any
          // candidate is disposed or previous output is restored.
          final interrupted = await _interrupt();
          // Take may have committed just before the Dart budget expired.
          // Reconcile ownership before disposal and the next oldPlayerId.
          if (interrupted['activePlayerId'] == candidate.id) {
            _active = candidate;
          } else if (interrupted['activePlayerId'] == null) {
            _active = null;
          }
          _displayed = _active;
          _attachment = null;
          await _retire(candidate);
          _notify();
          if (error is TimeoutException) throw const FeedSupplyFailure();
          rethrow;
        }
        final handoffMs = timing.elapsedMilliseconds;
        if (raw['outcome'] == 'committed') {
          final attachment = raw['attachment'];
          if (raw['generation'] != gen ||
              raw['playerId'] != candidate.id ||
              raw['textureId'] != candidate.preparation!['textureId'] ||
              raw['surfaceGeneration'] !=
                  candidate.preparation!['surfaceGeneration'] ||
              raw['outputEpoch'] != candidate.preparation!['outputEpoch'] ||
              raw['resourceDigest'] != entry.source.key.digest ||
              raw['targetMs'] != entry.target.inMilliseconds ||
              raw['oldStopped'] != true ||
              raw['evidence'] != 'renderer_surface_and_flutter_attachment' ||
              raw['level'] != (hit ? 'l3_renderer_surface' : 'cold') ||
              !_outputMatches(raw, entry.target) ||
              raw.containsKey('ptsMs') ||
              attachment is! Map ||
              attachment['evidence'] != 'flutter_texture_attachment_ack' ||
              attachment['generation'] != gen ||
              attachment['textureId'] != raw['textureId'] ||
              attachment['surfaceGeneration'] != raw['surfaceGeneration'] ||
              !_finite(attachment['nativeUptimeMs']) ||
              raw['playingIntent'] is! bool ||
              raw['audioOwnerPlayerId'] !=
                  (raw['playingIntent'] == true ? candidate.id : null) ||
              (raw['playingIntent'] == true && raw['focusHeld'] != true)) {
            _playing = false;
            _foreground = false;
            ++_epoch;
            _work.cancel();
            await _interrupt(suspended: true);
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
            previous.preparation = null;
            _reserve = previous;
          } else {
            await _retire(previous);
          }
        } else {
          _displayed = _active;
          await _retire(candidate);
        }
        _attachment = null;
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
          ..._receipt(raw),
        };
        _record(event);
        _notify();
        return Map.unmodifiable(event);
      },
      onSkipped: () {
        _record({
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
    final interrupt = _interrupt();
    return _work.submit<bool>(FeedWorkKind.selection, (work) async {
      await interrupt;
      if (!_valid(epoch) || !identical(slot, _active)) return false;
      await work
          .wait(slot.player.seekTo(Duration(milliseconds: position)))
          .timeout(const Duration(seconds: 3));
      if (!_valid(epoch) || !identical(slot, _active)) return false;
      slot.entry.source.checkAccess(DateTime.now());
      // VideoPlayerController.seekTo applies its cached play/pause value.
      // The native Feed owns intent; reapply only under the same selection.
      await _interrupt();
      if (!_valid(epoch) || !identical(slot, _active)) return false;
      _record({
        'type': 'seek',
        'resourceDigest': slot.entry.source.key.digest,
        'targetMs': position,
      });
      _notify();
      return true;
    }, onSkipped: () => false);
  }

  Future<void> setPlaying(bool playing, {bool holdPrevious = false}) {
    if (_closed) return Future.value();
    ++_epoch;
    _work.cancel();
    _playing = playing;
    _holdingSelection = holdPrevious;
    _attachment = null;
    final pending = _interrupt();
    return _enqueue(() async {
      final state = await pending;
      if (state['generation'] == _generation) {
        _playing = state['playingIntent'] == true;
        _foreground = state['foreground'] == true;
      }
      final id = state['activePlayerId'];
      _active = _slots.where((slot) => slot.id == id).firstOrNull;
      _displayed = _active;
      await _retireIdle();
      _notify();
    });
  }

  Future<void> suspend() {
    if (_closed) return Future.value();
    ++_epoch;
    _work.cancel();
    _foreground = false;
    _playing = false;
    final pending = _interrupt(suspended: true);
    return _enqueue(() async {
      await pending;
      await _retireIdle();
      _displayed = _active;
      _notify();
    });
  }

  Future<void> foreground() async {
    if (_closed) return;
    final state = await _call('resume', {'generation': ++_generation});
    _foreground = state['foreground'] == true;
  }

  Future<void> disableL3() {
    if (_closed) return Future.value();
    ++_epoch;
    _work.cancel();
    _allowL3 = false;
    final pending = _call('budget', {
      'generation': ++_generation,
      'allowL3': false,
    });
    pending.ignore();
    return _enqueue(() async {
      await pending;
      await _retireIdle();
      _notify();
    });
  }

  Future<Map<String, Object?>> snapshot() async {
    final raw = await _call('snapshot', {});
    final players = raw['players'];
    if (players is! List ||
        players.length > maxPlayers ||
        raw['events'] is! List ||
        (raw['events'] as List).length > 128 ||
        raw['droppedEvents'] is! int) {
      throw StateError('Invalid native Feed state');
    }
    final clean = <String, Object?>{
      for (final key in [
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
        'mayWarmDeep',
      ])
        key: raw[key],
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
          _receipt(Map<String, Object?>.from(row as Map)),
      ],
      'events': [
        for (final row in raw['events'] as List)
          _receipt(Map<String, Object?>.from(row as Map)),
      ],
    };
    _lastNative = clean;
    _nativeControl(raw);
    return clean;
  }

  Map<String, Object?> toJson() => {
    'schema': 1,
    'route': 'android_native_feed',
    'events': history,
    'pendingWorkCount': _work.pendingCount,
    'maxPlayers': maxPlayers,
    'droppedEvents': _dropped,
    'native': _lastNative,
    'visibleFrameAcceptance': 'not_evaluated',
    'physicalDeviceAcceptance': false,
    'cacheScope': 'process_shared_disk_cache',
  };
  static bool _finite(Object? value) =>
      value is num && value.isFinite && value >= 0 && value <= 9e12;
  static bool _outputMatches(Map<String, Object?> raw, Duration target) {
    final metadata = raw['metadata'], renderer = raw['renderer'];
    if (metadata is! Map ||
        renderer is! Map ||
        metadata['evidence'] != 'video_frame_about_to_render' ||
        renderer['evidence'] != 'rendered_first_frame' ||
        renderer.containsKey('ptsMs') ||
        !_finite(metadata['ptsMs']) ||
        ((metadata['ptsMs'] as num) - target.inMilliseconds).abs() > 200 ||
        !_finite(metadata['nativeUptimeMs']) ||
        !_finite(renderer['nativeUptimeMs'])) {
      return false;
    }
    return metadata['outputEpoch'] == raw['outputEpoch'] &&
        renderer['outputEpoch'] == raw['outputEpoch'] &&
        metadata['surfaceGeneration'] == raw['surfaceGeneration'] &&
        renderer['surfaceGeneration'] == raw['surfaceGeneration'];
  }

  static Map<String, Object?> _receipt(Map<String, Object?> raw) => {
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
    if (_closed ||
        request == null ||
        _attachmentScheduled == request['generation']) {
      return;
    }
    _attachmentScheduled = request['generation'] as int;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!context.mounted ||
          _closed ||
          !identical(_attachment, request) ||
          !identical(this.player, player)) {
        if (identical(_attachment, request)) _attachmentScheduled = null;
        return;
      }
      _feedChannel
          .invokeMethod<bool>('attached', {'feedToken': _token, ...request})
          .timeout(const Duration(seconds: 2))
          .ignore();
    });
  }

  Future<void> close() => _closeFuture ??= _close();
  Future<void> _close() async {
    _closed = true;
    _attachment = null;
    ++_epoch;
    _work.cancel();
    _playing = false;
    await _interrupt(suspended: true);
    await _tail;
    for (final slot in _slots.toList()) {
      await _retire(slot);
    }
    await _feedChannel
        .invokeMethod<void>('close', {'feedToken': _token})
        .timeout(const Duration(seconds: 5));
    if (identical(_owner, this)) {
      _owner = null;
      _feedChannel.setMethodCallHandler(null);
    }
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
