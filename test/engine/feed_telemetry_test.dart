import 'dart:async';
import 'dart:convert';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late StreamController<FeedActivationEvent> events;
  late FeedActivationReport report;
  setUp(() {
    events = StreamController<FeedActivationEvent>.broadcast(sync: true);
    report = FeedActivationReport(events.stream);
  });
  tearDown(() async {
    await report.close();
    await events.close();
  });
  void emit(int id, FeedActivationEventType type, {int milliseconds = 0}) =>
      events.add(
        FeedActivationEvent(
          activationId: id,
          resourceDigest: 'f' * 64,
          type: type,
          elapsed: Duration(milliseconds: id * 1000 + milliseconds),
          activationElapsed: Duration(milliseconds: milliseconds),
          routeAtReady: type == FeedActivationEventType.ready
              ? BrightonPlaybackRoute.direct
              : null,
        ),
      );
  Map<String, Object?> counts() =>
      report.snapshot()['activations']! as Map<String, Object?>;

  test('empty reports have no invented latency or success rate', () {
    expect(counts()['requested'], 0);
    expect(counts()['readyRateAllRequests'], isNull);
    final latency = report.snapshot()['controllerReadyLatencyMs']! as Map;
    expect(latency['p50'], isNull);
    expect(latency['p95'], isNull);
  });
  test(
    'all terminal outcomes and pending activations stay in the denominator',
    () {
      final terminal = [
        FeedActivationEventType.cancelled,
        FeedActivationEventType.failed,
        FeedActivationEventType.timedOut,
        FeedActivationEventType.ready,
      ];
      for (var i = 0; i < terminal.length; i++) {
        emit(i + 1, FeedActivationEventType.requested);
        emit(i + 1, terminal[i], milliseconds: 10);
      }
      emit(5, FeedActivationEventType.requested);
      expect(counts(), containsPair('requested', 5));
      for (final outcome in [
        'ready',
        'failed',
        'cancelled',
        'timedOut',
        'pending',
      ]) {
        expect(counts()[outcome], 1);
      }
      expect(counts()['readyRateAllRequests'], 0.2);
    },
  );
  test('deactivation after ready is not a second terminal outcome', () {
    emit(1, FeedActivationEventType.requested);
    emit(1, FeedActivationEventType.ready);
    emit(1, FeedActivationEventType.deactivated);
    emit(1, FeedActivationEventType.deactivated);
    emit(1, FeedActivationEventType.cancelled);
    expect(counts()['ready'], 1);
    expect(counts()['cancelled'], 0);
    expect(counts()['deactivatedAfterReady'], 1);
    expect(counts()['pending'], 0);
  });
  test(
    'nearest-rank quantiles use ready samples and disclose their evidence',
    () {
      final durations = [100, 10, 50, 200];
      for (var i = 0; i < durations.length; i++) {
        emit(i + 1, FeedActivationEventType.requested);
        emit(i + 1, FeedActivationEventType.ready, milliseconds: durations[i]);
      }
      final data = report.snapshot();
      final latency = data['controllerReadyLatencyMs']! as Map;
      expect(latency['p50'], 50);
      expect(latency['p95'], 200);
      expect(latency['sampleCount'], 4);
      expect(data['visibleFrameEvidence'], 'unavailable');
      expect(
        (data['retainedRecords']! as List).first['routeAtReady'],
        'direct',
      );
    },
  );
  test(
    'long sessions retain bounded details while totals cover every request',
    () async {
      await report.close();
      report = FeedActivationReport(events.stream, maxSamples: 2);
      for (var id = 1; id <= 500; id++) {
        emit(id, FeedActivationEventType.requested);
        emit(id, FeedActivationEventType.ready, milliseconds: id);
      }
      final data = report.snapshot();
      expect(counts()['requested'], 500);
      expect(counts()['ready'], 500);
      expect(data['retainedRecords'], hasLength(2));
      final latency = data['controllerReadyLatencyMs']! as Map;
      expect(latency['scope'], 'rolling_ready_samples');
      expect(latency['sampleCount'], 2);
      expect(latency['p50'], 499);
    },
  );
  test(
    'export is detached from internal state and includes partial-byte cost',
    () {
      emit(1, FeedActivationEventType.requested);
      emit(1, FeedActivationEventType.ready);
      final data = report.snapshot(
        prefetch: const FeedPrefetchStats(
          activations: 2,
          completed: 1,
          cancelled: 1,
          failed: 0,
          downloadedBytes: 6,
          consumedCacheBytes: 4,
        ),
      );
      (data['retainedRecords']! as List).first['outcome'] =
          'changed externally';
      expect(
        (report.snapshot()['retainedRecords']! as List).first['outcome'],
        'ready',
      );
      expect((data['prefetch']! as Map)['observedBodyBytes'], 6);
      expect(jsonDecode(jsonEncode(data))['schema'], 1);
      expect(jsonEncode(data), isNot(contains('https://')));
    },
  );
  test('invalid report retention budgets fail immediately', () {
    expect(
      () => FeedActivationReport(events.stream, maxSamples: 0),
      throwsArgumentError,
    );
    expect(
      () => FeedActivationReport(events.stream, maxSamples: 4097),
      throwsArgumentError,
    );
  });
}
