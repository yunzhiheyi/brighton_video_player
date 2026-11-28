import 'dart:async';

import '../diagnostics.dart';
import 'feed_prefetch.dart';

enum FeedActivationEventType {
  requested,
  ready,
  cancelled,
  failed,
  timedOut,
  deactivated,
}

enum FeedActivationPhase {
  release,
  factory,
  initialization,
  playback,
  access,
  prefetch,
}

enum FeedCancellationReason { superseded, explicit, disposed }

/// Controller/session operations only. Contains no URL, credentials, error text
/// or claim that a decoded frame was submitted or became visible.
class FeedActivationEvent {
  const FeedActivationEvent({
    required this.activationId,
    required this.resourceDigest,
    required this.type,
    required this.elapsed,
    required this.activationElapsed,
    this.phase,
    this.cancellationReason,
    this.routeAtReady,
  });
  final int activationId;
  final String resourceDigest;
  final FeedActivationEventType type;
  final Duration elapsed;
  final Duration activationElapsed;
  final FeedActivationPhase? phase;
  final FeedCancellationReason? cancellationReason;
  final BrightonPlaybackRoute? routeAtReady;
}

/// Collects one session's ordered event stream. Totals cover every requested
/// activation; retained records and latency quantiles use an explicit bounded
/// rolling window. Deactivation of a ready player is not a cancelled attempt.
class FeedActivationReport {
  FeedActivationReport(
    Stream<FeedActivationEvent> events, {
    this.maxSamples = 256,
  }) {
    if (maxSamples <= 0 || maxSamples > 4096) {
      throw ArgumentError('Invalid report window');
    }
    _subscription = events.listen(_record);
  }
  final int maxSamples;
  late final StreamSubscription<FeedActivationEvent> _subscription;
  final _records = <int, Map<String, Object?>>{};
  final _latencies = <int>[];
  int _lastRequested = 0, _lastTerminal = 0, _lastDeactivated = 0;
  int _requested = 0,
      _ready = 0,
      _cancelled = 0,
      _failed = 0,
      _timedOut = 0,
      _deactivated = 0;

  void _record(FeedActivationEvent event) {
    if (event.type == FeedActivationEventType.requested) {
      if (event.activationId <= _lastRequested) return;
      _lastRequested = event.activationId;
      _requested++;
      _records[event.activationId] = {
        'activationId': event.activationId,
        'resourceDigest': event.resourceDigest,
        'outcome': 'pending',
      };
      while (_records.length > maxSamples) {
        _records.remove(_records.keys.first);
      }
      return;
    }
    if (event.type == FeedActivationEventType.deactivated) {
      if (event.activationId > _lastDeactivated &&
          event.activationId <= _lastTerminal) {
        _lastDeactivated = event.activationId;
        _deactivated++;
      }
      return;
    }
    if (event.activationId <= _lastTerminal ||
        event.activationId > _lastRequested) {
      return;
    }
    _lastTerminal = event.activationId;
    switch (event.type) {
      case FeedActivationEventType.ready:
        _ready++;
        _latencies.add(event.activationElapsed.inMicroseconds);
        if (_latencies.length > maxSamples) _latencies.removeAt(0);
      case FeedActivationEventType.cancelled:
        _cancelled++;
      case FeedActivationEventType.failed:
        _failed++;
      case FeedActivationEventType.timedOut:
        _timedOut++;
      case FeedActivationEventType.requested:
      case FeedActivationEventType.deactivated:
        return;
    }
    _records[event.activationId]?.addAll({
      'outcome': event.type.name,
      'elapsedMs': event.activationElapsed.inMicroseconds / 1000,
      if (event.phase != null) 'phase': event.phase!.name,
      if (event.type == FeedActivationEventType.ready)
        'routeAtReady': event.routeAtReady?.name ?? 'unknown',
      if (event.cancellationReason != null)
        'cancellationReason': event.cancellationReason!.name,
    });
  }

  Map<String, Object?> snapshot({FeedPrefetchStats? prefetch}) {
    final sorted = _latencies.toList()..sort();
    double? percentile(double fraction) => sorted.isEmpty
        ? null
        : sorted[(sorted.length * fraction).ceil() - 1] / 1000;
    return {
      'schema': 1,
      'evidence': 'controller_ready_not_visible_frame',
      'activations': {
        'requested': _requested,
        'ready': _ready,
        'cancelled': _cancelled,
        'failed': _failed,
        'timedOut': _timedOut,
        'pending': _requested - _ready - _cancelled - _failed - _timedOut,
        'deactivatedAfterReady': _deactivated,
        'readyRateAllRequests': _requested == 0 ? null : _ready / _requested,
      },
      'controllerReadyLatencyMs': {
        'scope': 'rolling_ready_samples',
        'sampleCount': sorted.length,
        'maxSamples': maxSamples,
        'p50': percentile(0.5),
        'p95': percentile(0.95),
        'max': sorted.isEmpty ? null : sorted.last / 1000,
      },
      'retainedRecords': [
        for (final record in _records.values) Map<String, Object?>.of(record),
      ],
      if (prefetch != null) 'prefetch': prefetch.toJson(),
      'visibleFrameEvidence': 'unavailable',
      'cacheState': 'not_reset_by_report',
    };
  }

  Future<void> close() => _subscription.cancel();
}
