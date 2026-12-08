import 'dart:async';

import 'package:brighton_native_android/frame_source.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

const _channel = MethodChannel('brighton.dev/android_frame_evidence');
const _request = BrightonFrameRequest(
  ticket: 1,
  resourceDigest:
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  sessionId: 1,
  generation: 1,
  operationId: 0,
  surfaceGeneration: 1,
);
Map<String, Object?> _raw(String evidence) => {
  ..._request.toJson(),
  'evidence': evidence,
  if (evidence != 'rendered_first_frame') 'ptsMs': 100.0,
  'nativeUptimeMs': 1234.0,
};
Future<void> _delay(int ms) => Future<void>.delayed(Duration(milliseconds: ms));
void _mock(Future<Object?> Function(MethodCall) handler) =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, handler);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null),
  );

  test('each native phase emits once and both stop polling', () async {
    var reads = 0;
    _mock((call) async {
      if (call.method == 'arm') return true;
      if (call.method != 'read') return null;
      reads++;
      return [
        _raw('video_frame_about_to_render'),
        if (reads > 1) _raw('rendered_first_frame'),
      ];
    });
    final source = BrightonAndroidFrameSource();
    final frames = <BrightonOutputFrame>[];
    final player = _Player(20);
    final sub = source.watch(player).listen(frames.add);
    await _delay(60);
    expect(reads, 0);
    await source.arm(player, _request);
    await _delay(180);
    expect(frames.map((f) => f.evidence), [
      BrightonFrameEvidence.aboutToRender,
      BrightonFrameEvidence.renderedFirstFrame,
    ]);
    expect(frames.last.pts, isNull);
    final count = reads;
    await _delay(100);
    expect(reads, count);
    await sub.cancel();
    await player.dispose();
  });

  test(
    'metadata alone expires without inventing a rendered callback',
    () async {
      var reads = 0;
      _mock((call) async {
        if (call.method == 'arm') return true;
        if (call.method != 'read') return null;
        reads++;
        return [_raw('video_frame_about_to_render')];
      });
      final source = BrightonAndroidFrameSource(
        observationWindow: const Duration(milliseconds: 140),
      );
      final frames = <BrightonOutputFrame>[];
      final player = _Player(21);
      final sub = source.watch(player).listen(frames.add);
      await source.arm(player, _request);
      await _delay(220);
      expect(frames.single.evidence, BrightonFrameEvidence.aboutToRender);
      final count = reads;
      expect(count, greaterThan(0));
      await _delay(100);
      expect(reads, count);
      await sub.cancel();
      await player.dispose();
    },
  );

  test(
    'Android adapter rejects texture evidence and invented renderer PTS',
    () async {
      _mock((call) async {
        if (call.method == 'arm') return true;
        if (call.method != 'read') return null;
        return [
          _raw('texture_buffer_provided'),
          {..._raw('rendered_first_frame'), 'ptsMs': 100},
        ];
      });
      final source = BrightonAndroidFrameSource(
        observationWindow: const Duration(milliseconds: 100),
      );
      final frames = <BrightonOutputFrame>[];
      final player = _Player(22);
      final sub = source.watch(player).listen(frames.add);
      await source.arm(player, _request);
      await _delay(160);
      expect(frames, isEmpty);
      await sub.cancel();
      await player.dispose();
    },
  );

  test('disarm discards an in-flight native reply and stops polling', () async {
    final reply = Completer<Object?>();
    var reads = 0;
    _mock((call) async {
      if (call.method == 'arm') return true;
      if (call.method != 'read') return null;
      reads++;
      return reply.future;
    });
    final source = BrightonAndroidFrameSource();
    final frames = <BrightonOutputFrame>[];
    final player = _Player(23);
    final sub = source.watch(player).listen(frames.add);
    await source.arm(player, _request);
    await _delay(80);
    expect(reads, 1);
    await source.disarm(player, _request.ticket);
    reply.complete([_raw('video_frame_about_to_render')]);
    await _delay(110);
    expect(frames, isEmpty);
    expect(reads, 1);
    await sub.cancel();
    await player.dispose();
  });

  test(
    'native frame push emits metadata and render events with zero read polls',
    () async {
      var reads = 0;
      _mock((call) async {
        if (call.method == 'arm') return true;
        if (call.method == 'read') reads++;
        return null;
      });
      final source = BrightonAndroidFrameSource();
      final frames = <BrightonOutputFrame>[];
      final player = _Player(24);
      final sub = source.watch(player).listen(frames.add);
      await source.arm(player, _request);

      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      await messenger.handlePlatformMessage(
        _channel.name,
        _channel.codec.encodeMethodCall(
          MethodCall('frame', {
            'playerId': 24,
            'event': _raw('video_frame_about_to_render'),
          }),
        ),
        (_) {},
      );
      await messenger.handlePlatformMessage(
        _channel.name,
        _channel.codec.encodeMethodCall(
          MethodCall('frame', {
            'playerId': 24,
            'event': _raw('rendered_first_frame'),
          }),
        ),
        (_) {},
      );
      await _delay(120);
      expect(frames.map((f) => f.evidence), [
        BrightonFrameEvidence.aboutToRender,
        BrightonFrameEvidence.renderedFirstFrame,
      ]);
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
