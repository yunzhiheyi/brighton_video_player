import 'dart:async';

import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

const _channel = MethodChannel('brighton.dev/frame_evidence');
const _r = BrightonFrameRequest(
  ticket: 1,
  resourceDigest:
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  sessionId: 1,
  generation: 1,
  operationId: 0,
  surfaceGeneration: 1,
);
Map<String, Object?> _raw() => {
  ..._r.toJson(),
  'evidence': 'texture_buffer_provided',
  'ptsMs': 100.0,
  'nativeUptimeMs': 1234.0,
};
Future<void> _delay(int ms) => Future<void>.delayed(Duration(milliseconds: ms));
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null),
  );
  test(
    'native polling starts on arm and stops after one fresh frame',
    () async {
      var reads = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            if (call.method == 'arm') return true;
            if (call.method == 'read') {
              reads++;
              return _raw();
            }
            return null;
          });
      final source = BrightonAVFrameSource();
      final frames = <BrightonOutputFrame>[];
      final player = _Player(7);
      final sub = source.watch(player).listen(frames.add);
      await _delay(60);
      expect(reads, 0);
      await source.arm(player, _r);
      await _delay(100);
      expect(frames, hasLength(1));
      final count = reads;
      await _delay(100);
      expect(reads, count);
      await sub.cancel();
      await player.dispose();
    },
  );
  test('observation window bounds polling without output', () async {
    var reads = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          if (call.method == 'arm') return true;
          if (call.method == 'read') reads++;
          return null;
        });
    final source = BrightonAVFrameSource(
      observationWindow: const Duration(milliseconds: 100),
    );
    final player = _Player(8);
    final sub = source.watch(player).listen((_) => fail('no frame exists'));
    await source.arm(player, _r);
    await _delay(150);
    final count = reads;
    expect(count, greaterThan(0));
    await _delay(100);
    expect(reads, count);
    await sub.cancel();
    await player.dispose();
  });
  test('cancelled polling ignores a late native reply', () async {
    final gate = Completer<Object?>();
    var reads = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          if (call.method == 'arm') return true;
          if (call.method == 'read') {
            reads++;
            return gate.future;
          }
          return null;
        });
    final source = BrightonAVFrameSource();
    final frames = <BrightonOutputFrame>[];
    final player = _Player(9);
    final sub = source.watch(player).listen(frames.add);
    await source.arm(player, _r);
    await _delay(70);
    expect(reads, 1);
    await sub.cancel();
    gate.complete(_raw());
    await _delay(100);
    expect(frames, isEmpty);
    expect(reads, 1);
    await player.dispose();
  });
  test(
    'native frame push emits frame immediately with zero read polls',
    () async {
      var reads = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_channel, (call) async {
            if (call.method == 'arm') return true;
            if (call.method == 'read') reads++;
            return null;
          });
      final source = BrightonAVFrameSource();
      final frames = <BrightonOutputFrame>[];
      final player = _Player(10);
      final sub = source.watch(player).listen(frames.add);
      await source.arm(player, _r);
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            _channel.name,
            _channel.codec.encodeMethodCall(
              MethodCall('frame', {'playerId': 10, 'event': _raw()}),
            ),
            (_) {},
          );
      await _delay(120);
      expect(frames, hasLength(1));
      expect(
        frames.single.evidence,
        BrightonFrameEvidence.textureBufferProvided,
      );
      expect(reads, 0);
      await sub.cancel();
      await player.dispose();
    },
  );
}

class _Player extends VideoPlayerController {
  _Player(this.id) : super.networkUrl(Uri.parse('https://cdn.example/v.mp4'));
  final int id;
  @override
  int get playerId => id;
}
