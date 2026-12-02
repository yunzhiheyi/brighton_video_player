import 'dart:async';

import 'package:brighton_video_player/brighton_video_player.dart';

typedef PlaybackCheckActivator = BrightonFeedActivation? Function(int index);
typedef PlaybackPositionReader = Future<Duration?> Function(
  BrightonVideoController player,
);

/// Runs inside the demo on the actual player. Native position observations are
/// deliberately separate from decoded, submitted, or visible frame evidence.
class PlaybackChecks {
  PlaybackChecks({
    required List<String> resourceDigests,
    required this.activate,
    PlaybackPositionReader? readPosition,
    this.onChanged,
    this.observeOutputFrames = false,
    this.operationTimeout = const Duration(seconds: 12),
    this.releaseTimeout = const Duration(seconds: 10),
    this.pollInterval = const Duration(milliseconds: 100),
    this.minimumProgress = const Duration(milliseconds: 120),
    this.seekTolerance = const Duration(milliseconds: 200),
  }) : resourceDigests = List.unmodifiable(resourceDigests),
       readPosition = readPosition ?? _nativePosition,
       positionEvidence = readPosition == null
           ? 'native_position_query'
           : 'injected_position_reader' {
    if (resourceDigests.isEmpty ||
        resourceDigests.length > 40 ||
        resourceDigests.any(
          (value) => !RegExp(r'^[a-f0-9]{64}$').hasMatch(value),
        ) ||
        operationTimeout <= Duration.zero ||
        releaseTimeout <= Duration.zero ||
        pollInterval <= Duration.zero ||
        minimumProgress <= Duration.zero ||
        seekTolerance < Duration.zero) {
      throw ArgumentError('Invalid playback check budget');
    }
  }

  static const cases = ['open', 'replay', 'seek25', 'seek75', 'reopen'];
  final List<String> resourceDigests;
  final PlaybackCheckActivator activate;
  final PlaybackPositionReader readPosition;
  final String positionEvidence;
  final bool observeOutputFrames;
  final void Function()? onChanged;
  final Duration operationTimeout, releaseTimeout, pollInterval;
  final Duration minimumProgress, seekTolerance;
  final _cancelled = Completer<void>();
  final _records = <Map<String, Object?>>[];
  BrightonFeedActivation? _activation;
  BrightonVideoController? _player;
  Future<void>? _task;
  bool _finished = false;
  bool _started = false;
  String? _cancelReason;
  String _releaseStatus = 'not_requested';
  int? _sampleIndex;
  String? _currentCase;

  static Future<Duration?> _nativePosition(
    BrightonVideoController player,
  ) async => player.videoPlayerControllerOrNull?.position;

  bool get isCancelled => _cancelled.isCompleted;
  bool get isFinished => _finished;
  void cancel([String reason = 'user']) {
    if (_finished || isCancelled) return;
    // Only controlled reason codes enter exports.
    _cancelReason =
        const {
          'user',
          'background',
          'exit',
          'disposed',
          'operation_timeout',
        }.contains(reason)
        ? reason
        : 'user';
    _cancelled.complete();
    _activation?.cancel();
    onChanged?.call();
  }

  Future<void> run() {
    _started = true;
    return _task ??= _run();
  }

  Map<String, Object?> snapshot() {
    final counts = <String, int>{
      for (final state in [
        'passed',
        'failed',
        'timedOut',
        'cancelled',
        'skipped',
      ])
        state: _records.where((r) => r['outcome'] == state).length,
    };
    final planned = resourceDigests.length * cases.length;
    final outcome = !_finished
        ? 'pending'
        : counts['timedOut']! > 0
        ? 'timedOut'
        : isCancelled
        ? 'cancelled'
        : counts['passed'] == planned && _releaseStatus == 'released'
        ? 'passed'
        : 'failed';
    return {
      'schema': 1,
      'state': _finished
          ? 'finished'
          : !_started
          ? 'idle'
          : 'running',
      'sampleCount': resourceDigests.length,
      'planned': planned,
      ...counts,
      'notRun': planned - _records.length,
      'allChecksPassed': outcome == 'passed',
      'runOutcome': outcome,
      'cancelReason': _cancelReason,
      'releaseStatus': _releaseStatus,
      'currentSample': _sampleIndex,
      'currentCase': _currentCase,
      'positionEvidence': positionEvidence,
      'outputFrameObservationEnabled': observeOutputFrames,
      'frameObservationWindowMs': observeOutputFrames ? 2000 : 0,
      'timingEvidence':
          'check_duration_including_polling_not_first_frame_latency',
      'visibleFrameEvidence': 'unavailable',
      'seekEvidence': observeOutputFrames
          ? 'queried_position_plus_per_record_texture_pts_when_observed'
          : 'queried_position_only_not_target_frame',
      'cacheTreatment': 'existing_cache_retained_not_a_cold_start',
      'seekToleranceMs': seekTolerance.inMicroseconds / 1000,
      'minimumProgressMs': minimumProgress.inMicroseconds / 1000,
      'records': [for (final r in _records) Map<String, Object?>.of(r)],
    };
  }

  void _check() {
    if (isCancelled) throw const _CheckCancelled();
  }

  Future<T> _interruptible<T>(Future<T> future) => Future.any([
    future,
    _cancelled.future.then<T>((_) => throw const _CheckCancelled()),
  ]);

  Future<Duration> _position() async {
    _check();
    final player = _player!;
    if (player.isDisposed || player.hasError) {
      throw StateError('playback_failed');
    }
    final value = await _interruptible(readPosition(player));
    _check();
    if (player.isDisposed || player.hasError) {
      throw StateError('playback_failed');
    }
    if (value == null || value < Duration.zero) {
      throw StateError('position_unavailable');
    }
    return value;
  }

  Future<void> _delay() async {
    final done = Completer<void>();
    final timer = Timer(pollInterval, done.complete);
    try {
      await _interruptible(done.future);
    } finally {
      timer.cancel();
    }
  }

  Future<Map<String, Object?>> _progress() async {
    final first = await _position();
    final remaining = _player!.duration - first;
    if (remaining < minimumProgress) {
      throw StateError('insufficient_playable_duration');
    }
    while (true) {
      await _delay();
      final current = await _position();
      if (current - first >= minimumProgress) {
        return {
          'queriedStartPositionMs': first.inMicroseconds / 1000,
          'queriedEndPositionMs': current.inMicroseconds / 1000,
        };
      }
      if (_player!.hasError) throw StateError('playback_failed');
    }
  }

  Future<Map<String, Object?>> _open(
    int index, {
    BrightonVideoController? previous,
  }) async {
    _check();
    _activation = activate(index);
    if (_activation == null) throw StateError('activation_rejected');
    _player = await _interruptible(_activation!.ready);
    _check();
    if (_player == null || identical(_player, previous)) {
      throw StateError('fresh_player_unavailable');
    }
    if (_player!.hasError || !_player!.isInitialized) {
      throw StateError('initialization_failed');
    }
    return _progress();
  }

  Future<Map<String, Object?>> _replay() async {
    _check();
    await _interruptible(_player!.pause());
    _check();
    await _interruptible(_player!.seekTo(Duration.zero));
    _check();
    await _waitPosition(Duration.zero);
    _check();
    await _interruptible(_player!.play());
    _check();
    return _progress();
  }

  Future<Map<String, Object?>> _seek(double fraction) async {
    _check();
    final duration = _player!.duration;
    if (duration <= Duration.zero) throw StateError('duration_unavailable');
    final target = Duration(
      microseconds: (duration.inMicroseconds * fraction).round(),
    );
    await _interruptible(_player!.pause());
    _check();
    await _interruptible(_player!.seekTo(target));
    _check();
    // VideoPlayerController.value.position is updated optimistically after the
    // method call. Query the backend instead; it still does not prove a frame.
    final actual = await _waitPosition(target);
    return {
      'requestedPositionMs': target.inMicroseconds / 1000,
      'queriedPositionMs': actual.inMicroseconds / 1000,
      'positionErrorMs': (actual - target).inMicroseconds / 1000,
    };
  }

  Future<Duration> _waitPosition(Duration target) async {
    var actual = await _position();
    while ((actual - target).abs() > seekTolerance) {
      await _delay();
      actual = await _position();
    }
    return actual;
  }

  Future<bool> _case(
    int index,
    String name,
    Future<Map<String, Object?>> Function() body,
  ) async {
    _currentCase = name;
    onChanged?.call();
    final clock = Stopwatch()..start();
    var outcome = 'passed';
    String? reason;
    Map<String, Object?> extra = const {};
    try {
      _check();
      extra = await (() async {
        final result = await body();
        if (!observeOutputFrames) return result;
        final double? targetMs = name == 'replay'
            ? 0
            : (result['requestedPositionMs'] as num?)?.toDouble();
        final clock = Stopwatch()..start();
        BrightonOutputFrame? frame;
        while (clock.elapsed < const Duration(seconds: 2)) {
          _check();
          frame = _player?.lastOutputFrame;
          if (frame != null &&
              (targetMs == null ||
                  frame.target?.inMicroseconds == (targetMs * 1000).round())) {
            break;
          }
          frame = null;
          await _delay();
        }
        return <String, Object?>{
          ...result,
          'frameObservation': frame == null
              ? 'unavailable'
              : frame.evidence.wireName,
          if (frame != null) 'outputFrame': frame.toJson(),
        };
      })().timeout(operationTimeout);
      _check();
    } on _CheckCancelled {
      outcome = 'cancelled';
      reason = 'cancelled';
    } on TimeoutException {
      outcome = 'timedOut';
      reason = 'operation_timeout';
      // A timeout revokes this activation before later work can play it.
      cancel('operation_timeout');
    } catch (error) {
      outcome = 'failed';
      const codes = {
        'position_unavailable',
        'insufficient_playable_duration',
        'playback_failed',
        'activation_rejected',
        'fresh_player_unavailable',
        'initialization_failed',
        'duration_unavailable',
        'release_failed',
      };
      reason = error is StateError && codes.contains(error.message)
          ? error.message
          : 'operation_failed';
      _activation?.cancel();
    }
    _records.add({
      'sampleIndex': index,
      'resourceDigest': resourceDigests[index],
      'case': name,
      'outcome': outcome,
      'elapsedMs': clock.elapsedMicroseconds / 1000,
      'routeAtResult': _player?.resolvedPlaybackUri == null
          ? 'unknown'
          : _player!.isUsingLocalProxy
          ? 'proxy'
          : 'direct',
      'reason': ?reason,
      ...extra,
    });
    onChanged?.call();
    return outcome == 'passed';
  }

  Future<bool> _release() async {
    if (_releaseStatus == 'failed') return false;
    _releaseStatus = 'pending';
    final player = _player;
    final released = _activation?.cancelAndWait() ?? player?.close();
    _activation = null;
    _player = null;
    try {
      await released?.timeout(releaseTimeout);
      _releaseStatus = 'released';
      return true;
    } catch (_) {
      _releaseStatus = 'failed';
      return false;
    }
  }

  Future<void> _run() async {
    try {
      for (var index = 0; index < resourceDigests.length; index++) {
        if (isCancelled || _releaseStatus == 'failed') break;
        _sampleIndex = index;
        var usable = true;
        for (final name in cases) {
          if (isCancelled) break;
          if (!usable) {
            _records.add({
              'sampleIndex': index,
              'resourceDigest': resourceDigests[index],
              'case': name,
              'outcome': 'skipped',
              'reason': 'prerequisite_failed',
            });
            continue;
          }
          usable = await _case(index, name, () async {
            switch (name) {
              case 'open':
                return _open(index);
              case 'replay':
                return _replay();
              case 'seek25':
                return _seek(0.25);
              case 'seek75':
                return _seek(0.75);
              case 'reopen':
                final previous = _player;
                if (!await _release()) throw StateError('release_failed');
                return _open(index, previous: previous);
              default:
                throw StateError('unknown_case');
            }
          });
        }
        if (!await _release()) break;
      }
    } finally {
      if (_activation != null || _player != null) await _release();
      _finished = true;
      _currentCase = null;
      onChanged?.call();
    }
  }
}

class _CheckCancelled implements Exception {
  const _CheckCancelled();
}
