import 'dart:async';

import 'range_loader.dart';

/// Fixed-size aggregate counters. Includes all shared-loader events observed
/// while attached, including requests begun before attachment; not per-route
/// costs and not native frame or socket evidence.
class RangeLoadDiagnostics {
  RangeLoadDiagnostics(Stream<RangeLoadEvent> events) {
    _subscription = events.listen((event) {
      _counts.update(event.type, (count) => count + 1, ifAbsent: () => 1);
      final failure = event.failure;
      if (failure != null) {
        _failures.update(failure, (count) => count + 1, ifAbsent: () => 1);
      }
    });
  }
  late final StreamSubscription<RangeLoadEvent> _subscription;
  final _counts = <RangeLoadEventType, int>{};
  final _failures = <RangeLoadFailure, int>{};

  Map<String, Object?> snapshot() => {
    'scope': 'shared_loader_events_observed_during_feed_page_lifetime',
    'eventCounts': {
      for (final type in RangeLoadEventType.values)
        type.name: _counts[type] ?? 0,
    },
    'failureCounts': {
      for (final type in RangeLoadFailure.values)
        type.name: _failures[type] ?? 0,
    },
    'evidence': 'dart_loader_not_native_frames_or_socket_cost',
  };

  Future<void> close() => _subscription.cancel();
}
