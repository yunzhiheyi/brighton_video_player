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

/// Bounded, privacy-safe trace log of [RangeLoadEvent] milestones for
/// diagnostics mode (works in release builds when explicitly attached).
/// Never logs full URLs, localhost route tokens, or HTTP headers.
class RangeLoadTraceLog {
  RangeLoadTraceLog(
    Stream<RangeLoadEvent> events, {
    this.maxEntries = 64,
    this._labelForDigest,
    this._onLine,
  }) {
    _subscription = events.listen(_onEvent);
  }

  final int maxEntries;
  final String Function(String digest)? _labelForDigest;
  final void Function(String line)? _onLine;
  late final StreamSubscription<RangeLoadEvent> _subscription;
  final List<String> _entries = <String>[];

  List<String> get entries => List.unmodifiable(_entries);

  void _onEvent(RangeLoadEvent event) {
    if (event.type == RangeLoadEventType.upstreamBytes) return;
    final rawDigest = event.resourceDigest;
    final label =
        _labelForDigest?.call(rawDigest) ??
        (rawDigest.length > 8 ? rawDigest.substring(0, 8) : rawDigest);
    final req = event.requestId ?? -1;
    final fail = event.failure?.name ?? '-';
    final bytes = event.bytes > 0 ? ' bytes=${event.bytes}' : '';
    final line =
        '[BrightonRange] +${event.elapsed.inMilliseconds}ms '
        'req=$req item=$label ${event.priority.name} ${event.type.name} '
        '${event.range.start}..${event.range.endExclusive - 1}$bytes fail=$fail';
    _entries.add(line);
    if (_entries.length > maxEntries) {
      _entries.removeAt(0);
    }
    _onLine?.call(line);
  }

  Future<void> close() => _subscription.cancel();
}
