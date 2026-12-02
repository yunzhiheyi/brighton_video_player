import 'dart:async';
import 'dart:convert';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import 'memory_transport.dart';

void main() {
  final failures = <Object, RangeLoadFailure>{
    TimeoutException('private URL and token'): RangeLoadFailure.timeout,
    MediaAccessExpired(): RangeLoadFailure.accessExpired,
    MediaRequestExpired(): RangeLoadFailure.requestExpired,
    RepresentationChanged(): RangeLoadFailure.representationChanged,
    RangeNotSupported(): RangeLoadFailure.rangeNotSupported,
    RangeNotSatisfiable(12): RangeLoadFailure.rangeNotSatisfiable,
    RangeProtocolException('private URL and token'): RangeLoadFailure.protocol,
    StateError('private URL and token'): RangeLoadFailure.transport,
  };
  for (final entry in failures.entries) {
    test('loader emits safe ${entry.value.name} category', () async {
      final loader = Mp4RangeLoader(
        transport: MemoryTransport(handler: (_) => throw entry.key),
      );
      final diagnostics = RangeLoadDiagnostics(loader.events);
      final lease = loader.read(memorySource(), ByteRange(0, 4));
      await expectLater(
        Future.wait([
          lease.headers.then<void>((_) {}),
          lease.stream.drain<void>(),
        ]),
        throwsA(
          predicate((error) => error.runtimeType == entry.key.runtimeType),
        ),
      );
      await lease.settled;
      await Future<void>.delayed(Duration.zero);
      final snapshot = diagnostics.snapshot();
      expect((snapshot['failureCounts'] as Map)[entry.value.name], 1);
      expect((snapshot['eventCounts'] as Map)['failed'], 1);
      expect(jsonEncode(snapshot), isNot(contains('private')));
      lease.cancel();
      await diagnostics.close();
      await loader.close();
    });
  }
  test(
    'diagnostics retains only aggregate enums and stops after close',
    () async {
      final events = StreamController<RangeLoadEvent>(sync: true);
      final diagnostics = RangeLoadDiagnostics(events.stream);
      final event = RangeLoadEvent(
        type: RangeLoadEventType.cancelled,
        elapsed: Duration.zero,
        resourceDigest: 'private-token',
        range: ByteRange(0, 4),
        failure: RangeLoadFailure.cancelled,
      );
      for (var i = 0; i < 10000; i++) {
        events.add(event);
      }
      final snapshot = diagnostics.snapshot();
      expect((snapshot['failureCounts'] as Map)['cancelled'], 10000);
      expect(
        (snapshot['eventCounts'] as Map).length,
        RangeLoadEventType.values.length,
      );
      expect(jsonEncode(snapshot), isNot(contains('private-token')));
      await diagnostics.close();
      events.add(event);
      expect(diagnostics.snapshot(), snapshot);
      await events.close();
    },
  );
}
