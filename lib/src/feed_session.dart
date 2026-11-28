import 'dart:async';

import 'package:flutter/foundation.dart';

import 'controller.dart';
import 'diagnostics.dart';
import 'engine/feed_prefetch.dart';
import 'engine/feed_telemetry.dart';
import 'engine/resource.dart';

/// Returned synchronously so quick swipes can revoke preparation immediately.
class BrightonFeedActivation {
  BrightonFeedActivation._(this.owner, this.id, this.source) {
    _started = owner._clock.elapsed;
    _ready.future.ignore();
  }
  final BrightonFeedSession owner;
  final int id;
  final MediaSource source;
  final _ready = Completer<BrightonVideoController?>();
  BrightonVideoController? _controller;
  bool _cancelled = false;
  late final Duration _started;
  FeedActivationEventType? _outcome;
  bool get isCancelled => _cancelled;
  FeedActivationEventType? get outcome => _outcome;
  Future<BrightonVideoController?> get ready => _ready.future;
  void cancel() => owner._cancel(this, FeedCancellationReason.explicit);

  /// Revoke immediately, then wait for the session's native release barrier.
  /// A pending initialization can outlive cancellation; readiness alone does
  /// not prove its player has stopped. Release failures remain observable.
  Future<void> cancelAndWait() {
    cancel();
    return owner._releaseBarrier;
  }
}

/// One current native player plus the coordinator's optional adjacent L2 data.
/// A new player waits for the old player's awaitable release; failed release
/// blocks handoff rather than risking two audio owners.
class BrightonFeedSession extends ChangeNotifier {
  BrightonFeedSession({
    required this.prefetch,
    required this.controllerFactory,
    this.activationTimeout = const Duration(seconds: 15),
  }) {
    if (activationTimeout <= Duration.zero) {
      throw ArgumentError('Invalid activation timeout');
    }
  }
  final FeedPrefetchCoordinator prefetch;
  final BrightonVideoController Function(MediaSource) controllerFactory;
  final Duration activationTimeout;
  BrightonFeedActivation? _current;
  BrightonVideoController? _active;
  Future<void> _releaseBarrier = Future.value();
  final _tasks = <Future<void>>{};
  int _sequence = 0;
  bool _disposed = false;
  final _clock = Stopwatch()..start();
  final _events = StreamController<FeedActivationEvent>.broadcast();
  BrightonVideoController? get controller => _active;
  Stream<FeedActivationEvent> get events => _events.stream;
  Future<void> get eventsDone => _events.done;

  void _emit(
    BrightonFeedActivation activation,
    FeedActivationEventType type, {
    FeedActivationPhase? phase,
    FeedCancellationReason? reason,
  }) {
    if (_events.isClosed) return;
    final elapsed = _clock.elapsed;
    _events.add(
      FeedActivationEvent(
        activationId: activation.id,
        resourceDigest: activation.source.key.digest,
        type: type,
        elapsed: elapsed,
        activationElapsed: elapsed - activation._started,
        phase: phase,
        cancellationReason: reason,
        routeAtReady:
            type != FeedActivationEventType.ready ||
                activation._controller?.resolvedPlaybackUri == null
            ? null
            : activation._controller!.isUsingLocalProxy
            ? BrightonPlaybackRoute.proxy
            : BrightonPlaybackRoute.direct,
      ),
    );
  }

  void _finish(
    BrightonFeedActivation activation,
    FeedActivationEventType outcome, {
    FeedActivationPhase? phase,
    FeedCancellationReason? reason,
  }) {
    if (activation._outcome != null) return;
    activation._outcome = outcome;
    _emit(activation, outcome, phase: phase, reason: reason);
  }

  BrightonFeedActivation activate(MediaSource source, {MediaSource? next}) {
    if (_disposed) throw StateError('Feed session disposed');
    source.checkAccess(prefetch.loader.now());
    final previous = _current;
    if (previous != null) _cancel(previous, FeedCancellationReason.superseded);
    final activation = BrightonFeedActivation._(this, ++_sequence, source);
    _current = activation;
    _emit(activation, FeedActivationEventType.requested);
    scheduleMicrotask(() {
      if (_valid(activation)) notifyListeners();
    });
    try {
      prefetch.activate(source, next: next);
    } catch (error, stack) {
      _finish(
        activation,
        FeedActivationEventType.failed,
        phase: FeedActivationPhase.prefetch,
      );
      activation._ready.completeError(error, stack);
      return activation;
    }
    late final Future<void> task;
    task = _prepare(activation).whenComplete(() => _tasks.remove(task));
    _tasks.add(task);
    return activation;
  }

  bool _valid(BrightonFeedActivation activation) =>
      !_disposed && !activation._cancelled && identical(_current, activation);

  void _retire(BrightonFeedActivation activation) {
    final player = activation._controller;
    if (player == null) return;
    activation._controller = null;
    _releaseBarrier = Future.wait([
      _releaseBarrier,
      Future<void>.sync(player.close),
    ]).then<void>((_) {});
    _releaseBarrier.ignore();
  }

  void _cancel(
    BrightonFeedActivation activation,
    FeedCancellationReason reason,
  ) {
    if (activation._cancelled) return;
    activation._cancelled = true;
    if (activation._outcome == FeedActivationEventType.ready) {
      _emit(activation, FeedActivationEventType.deactivated, reason: reason);
    } else {
      _finish(activation, FeedActivationEventType.cancelled, reason: reason);
    }
    if (!activation._ready.isCompleted) activation._ready.complete(null);
    if (identical(_current, activation)) {
      _active = null;
      prefetch.cancel();
      scheduleMicrotask(() {
        if (!_disposed && identical(_current, activation)) notifyListeners();
      });
    }
    _retire(activation);
  }

  Future<void> _prepare(BrightonFeedActivation activation) async {
    var phase = FeedActivationPhase.release;
    try {
      await _releaseBarrier.timeout(activationTimeout);
      if (!_valid(activation)) return;
      activation.source.checkAccess(prefetch.loader.now());
      phase = FeedActivationPhase.factory;
      final player = controllerFactory(activation.source);
      activation._controller = player;
      if (!_valid(activation)) {
        _retire(activation);
        return;
      }
      if (player.autoPlay ||
          player.sourceUrl != activation.source.uri.toString()) {
        throw ArgumentError(
          'Feed factory must create the requested source with autoPlay=false',
        );
      }
      phase = FeedActivationPhase.initialization;
      await player.initialize().timeout(activationTimeout);
      if (!_valid(activation)) return;
      if (player.hasError || !player.isInitialized) {
        throw StateError('Feed player initialization failed');
      }
      activation.source.checkAccess(prefetch.loader.now());
      phase = FeedActivationPhase.playback;
      await player.play().timeout(activationTimeout);
      if (!_valid(activation)) return;
      if (player.isRecovering) {
        await player.initialize().timeout(activationTimeout);
        if (!_valid(activation)) return;
      }
      activation.source.checkAccess(prefetch.loader.now());
      if (player.hasError || !player.isInitialized) {
        throw StateError('Feed play failed');
      }
      _active = player;
      _finish(activation, FeedActivationEventType.ready);
      activation._ready.complete(player);
      notifyListeners();
    } catch (error, stack) {
      _retire(activation);
      if (!activation._ready.isCompleted) {
        _finish(
          activation,
          error is TimeoutException
              ? FeedActivationEventType.timedOut
              : FeedActivationEventType.failed,
          phase: error is MediaAccessExpired
              ? FeedActivationPhase.access
              : phase,
        );
        activation._ready.completeError(error, stack);
      }
    }
  }

  Future<void> close() async {
    dispose();
    await Future.wait(_tasks.toList());
    await _releaseBarrier;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    final activation = _current;
    if (activation != null) {
      _cancel(activation, FeedCancellationReason.disposed);
    }
    unawaited(_events.close());
    super.dispose();
  }
}
