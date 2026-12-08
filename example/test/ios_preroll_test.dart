import 'dart:async';

import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

const _channel = MethodChannel('brighton.dev/ios_ranges');
final _source = MediaSource(
  key: ResourceKey(
    tenant: 'test',
    permissionScope: 'user',
    contentId: 'v',
    assetVersion: '1',
  ),
  uri: Uri.parse('https://cdn.example/a.mp4'),
  expectedETag: '"v1"',
);
Map<String, Object?> _ready(Map args) => {
  ...args.map((k, v) => MapEntry(k as String, v)),
  'outcome': 'ready',
  'revision': 1,
  'evidence': 'preroll_prepared_not_output',
  'positionMs': args['targetMs'],
  'rate': 0,
};
void _mock(Future<Object?> Function(MethodCall) handler) =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, handler);
Future<BrightonIOSRangeLease> _lease() =>
    BrightonIOSRangeCache().register(_source, contentLength: 1000000);
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null),
  );
  test(
    'ready preparation keeps its own level and omits unrelated native fields',
    () async {
      _mock((call) async {
        if (call.method == 'register') {
          return 'brighton-ios-range://${'a' * 48}/media.mp4';
        }
        if (call.method == 'preroll') {
          return {
            ..._ready(call.arguments as Map),
            'privateDebug': 'credential',
          };
        }
        return null;
      });
      final lease = await _lease();
      final player = _Player();
      final result = await BrightonIOSPreroll()
          .prepare(player, lease: lease, target: const Duration(seconds: 2))
          .done;
      expect(result['outcome'], 'ready');
      expect(result['evidence'], 'preroll_prepared_not_output');
      expect(result.containsKey('ptsMs'), isFalse);
      expect(result.toString(), isNot(contains('credential')));
      await lease.release();
      await player.dispose();
    },
  );
  test(
    'cancel carries only its own ticket and cannot cancel a newer request',
    () async {
      final gates = <int, Completer<Object?>>{};
      final argsByTicket = <int, Map>{};
      final cancelled = <int>[];
      _mock((call) async {
        final args = call.arguments as Map;
        if (call.method == 'register') {
          return 'brighton-ios-range://${'b' * 48}/media.mp4';
        }
        if (call.method == 'preroll') {
          final ticket = args['ticket'] as int;
          argsByTicket[ticket] = args;
          return (gates[ticket] = Completer<Object?>()).future;
        }
        if (call.method == 'cancelPreroll') {
          final ticket = args['ticket'] as int;
          cancelled.add(ticket);
          gates[ticket]!.complete({'outcome': 'cancelled'});
        }
        return null;
      });
      final lease = await _lease();
      final player = _Player();
      final preroll = BrightonIOSPreroll();
      final old = preroll.prepare(
        player,
        lease: lease,
        target: const Duration(seconds: 2),
      );
      final current = preroll.prepare(
        player,
        lease: lease,
        target: const Duration(seconds: 6),
      );
      await Future<void>.delayed(Duration.zero);
      await old.cancel();
      expect((await old.done)['outcome'], 'cancelled');
      expect(cancelled, [old.ticket]);
      expect(current.ticket, greaterThan(old.ticket));
      gates[current.ticket]!.complete(_ready(argsByTicket[current.ticket]!));
      expect((await current.done)['targetMs'], 6000);
      await lease.release();
      await player.dispose();
    },
  );
  test(
    'mismatched target identity rate and invented PTS cannot become ready',
    () async {
      Map<String, Object?> change = {};
      _mock((call) async {
        if (call.method == 'register') {
          return 'brighton-ios-range://${'c' * 48}/media.mp4';
        }
        if (call.method == 'preroll') {
          return {..._ready(call.arguments as Map), ...change};
        }
        return null;
      });
      final lease = await _lease();
      final player = _Player();
      for (final invalid in [
        {'ticket': -1},
        {'resourceDigest': 'b' * 64},
        {'rate': 1},
        {'ptsMs': 2000},
        {'positionMs': 3000},
        {'evidence': 'texture_buffer_provided'},
      ]) {
        change = invalid;
        await expectLater(
          BrightonIOSPreroll()
              .prepare(player, lease: lease, target: const Duration(seconds: 2))
              .done,
          throwsStateError,
        );
      }
      await lease.release();
      await player.dispose();
    },
  );
  test(
    'late ready after lease release is rejected and current receipt is validated',
    () async {
      final gate = Completer<Object?>();
      Map? args;
      Map<String, Object?>? current;
      _mock((call) async {
        if (call.method == 'register') {
          return 'brighton-ios-range://${'d' * 48}/media.mp4';
        }
        if (call.method == 'preroll') {
          args = call.arguments as Map;
          return gate.future;
        }
        if (call.method == 'readPreroll') return current;
        return null;
      });
      final lease = await _lease();
      final player = _Player();
      final api = BrightonIOSPreroll();
      final task = api.prepare(
        player,
        lease: lease,
        target: const Duration(seconds: 2),
      );
      await Future<void>.delayed(Duration.zero);
      await lease.release();
      final denied = expectLater(task.done, throwsStateError);
      gate.complete(_ready(args!));
      await denied;
      current = {..._ready(args!), 'playerId': 99};
      await expectLater(api.current(player), throwsStateError);
      current = null;
      expect(await api.current(player), isNull);
      await player.dispose();
    },
  );
}

class _Player extends VideoPlayerController {
  _Player() : super.networkUrl(Uri.parse('https://cdn.example/a.mp4'));
  @override
  int get playerId => 42;
}
