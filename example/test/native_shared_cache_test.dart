import 'dart:async';

import 'package:brighton_native_android/shared_cache.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const channel = MethodChannel('brighton.dev/android_shared_cache');
MediaSource source({
  String scope = 'user-a',
  DateTime? access,
  DateTime? request,
  String? etag = '"version-1"',
}) => MediaSource(
  key: ResourceKey(
    tenant: 'test',
    permissionScope: scope,
    contentId: 'v',
    assetVersion: 'v1',
  ),
  uri: Uri.parse('https://cdn.example/v.mp4?signature=private'),
  expectedETag: etag,
  accessExpiresAt: access,
  requestExpiresAt: request,
  headers: const {'Authorization': 'Bearer private'},
);
Map<String, Object?> stats(MediaSource source) => {
  'resourceDigest': source.key.digest,
  'totalBytes': 1000000,
  'cachedBytes': 65536,
  'playbackUpstreamBytes': 0,
  'prefetchUpstreamBytes': 65536,
  'playbackCachedBytes': 32768,
  'prefetchCachedBytes': 0,
};
void mock(Future<Object?> Function(MethodCall) handler) =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, handler);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'shared cache configuration validates budgets and forwards native failure',
    () async {
      final calls = <MethodCall>[];
      mock((call) async {
        calls.add(call);
        if ((call.arguments as Map)['maxStorageBytes'] == 256 * 1024 * 1024) {
          throw PlatformException(code: 'cache_already_initialized');
        }
        return null;
      });
      final cache = BrightonAndroidSharedCache();
      for (final bytes in [0, 1024 * 1024 - 1, 2 * 1024 * 1024 * 1024 + 1]) {
        await expectLater(
          cache.configure(maxStorageBytes: bytes),
          throwsArgumentError,
        );
      }
      expect(calls, isEmpty);
      await cache.configure();
      expect(calls.single.method, 'configure');
      expect(
        (calls.single.arguments as Map)['maxStorageBytes'],
        128 * 1024 * 1024,
      );
      await expectLater(
        cache.configure(maxStorageBytes: 256 * 1024 * 1024),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'cache_already_initialized',
          ),
        ),
      );
    },
  );

  test(
    'controller adapter reports coverage without initializing a legacy proxy',
    () async {
      final media = source();
      mock((call) async {
        if (call.method == 'register') return 'brighton-cache://${'f' * 48}';
        if (call.method == 'stats') return stats(media);
        if (call.method == 'prefetch') return {'outcome': 'completed'};
        return null;
      });
      final lease = await BrightonAndroidSharedCache().register(
        media,
        contentLength: 1000000,
      );
      final adapter = BrightonNativeVideoCacheAdapter(lease);
      final uri = lease.playbackUri;
      expect(await adapter.resolvePlayableUri(uri.toString()), uri);
      expect(adapter.playbackHeaders(uri, const {}), isEmpty);
      expect(await adapter.isCached(uri.toString()), isTrue);
      expect(await adapter.isCached(uri.toString(), checkFull: true), isFalse);
      expect(() => adapter.validatePlaybackUri(media.uri), throwsArgumentError);
      await adapter.preCache(uri.toString());
      await lease.release();
    },
  );
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );
  test(
    'authorized descriptor preserves signature and produces credential-free stats',
    () async {
      final media = source();
      Map? registered;
      mock((call) async {
        if (call.method == 'register') {
          registered = call.arguments as Map;
          return 'brighton-cache://${'a' * 48}';
        }
        if (call.method == 'stats') {
          return {...stats(media), 'ignoredPrivateField': 'private'};
        }
        return null;
      });
      final lease = await BrightonAndroidSharedCache().register(
        media,
        contentLength: 1000000,
      );
      expect(registered!['url'], media.uri.toString());
      expect(registered!['headers'], media.headers);
      final snapshot = await lease.stats();
      expect(snapshot.playbackCachedBytes, 32768);
      expect(snapshot.toJson().toString(), isNot(contains('private')));
      await lease.release();
    },
  );
  test(
    'unversioned or expired access and invalid budgets never reach native IO',
    () async {
      var calls = 0;
      mock((_) async {
        calls++;
        return null;
      });
      for (final media in [
        source(etag: null),
        source(access: DateTime(2000)),
      ]) {
        await expectLater(
          BrightonAndroidSharedCache().register(media, contentLength: 1000000),
          throwsA(anything),
        );
      }
      await expectLater(
        BrightonAndroidSharedCache().register(source(), contentLength: 0),
        throwsArgumentError,
      );
      expect(calls, 0);
    },
  );
  test(
    'expired request URL remains distinct from authorized cached access',
    () async {
      Map? registered;
      mock((call) async {
        if (call.method == 'register') {
          registered = call.arguments as Map;
          return 'brighton-cache://${'b' * 48}';
        }
        return null;
      });
      final expiry = DateTime(2000);
      final lease = await BrightonAndroidSharedCache().register(
        source(request: expiry),
        contentLength: 1000000,
      );
      expect(registered!['requestExpiresAtMs'], expiry.millisecondsSinceEpoch);
      await lease.release();
    },
  );
  test('cancelling one task does not cancel a sibling task', () async {
    final replies = <String, Completer<Object?>>{};
    final cancelled = <String>[];
    mock((call) async {
      final args = call.arguments as Map;
      if (call.method == 'register') return 'brighton-cache://${'c' * 48}';
      if (call.method == 'prefetch') {
        final reply = Completer<Object?>();
        replies[args['jobId'] as String] = reply;
        return reply.future;
      }
      if (call.method == 'cancel') {
        final id = args['jobId'] as String;
        cancelled.add(id);
        replies[id]!.complete({'outcome': 'cancelled'});
      }
      return null;
    });
    final lease = await BrightonAndroidSharedCache().register(
      source(),
      contentLength: 1000000,
    );
    final first = lease.prefetch(length: 65536);
    final second = lease.prefetch(length: 65536);
    await Future<void>.delayed(Duration.zero);
    final failed = expectLater(first.done, throwsStateError);
    await first.cancel();
    await failed;
    expect(cancelled, hasLength(1));
    replies.entries.firstWhere((e) => !e.value.isCompleted).value.complete({
      'outcome': 'completed',
    });
    await second.done;
    await lease.release();
  });
  test(
    'release is idempotent and prevents use of its opaque capability',
    () async {
      var releases = 0;
      mock((call) async {
        if (call.method == 'register') return 'brighton-cache://${'d' * 48}';
        if (call.method == 'release') releases++;
        return null;
      });
      final lease = await BrightonAndroidSharedCache().register(
        source(),
        contentLength: 1000000,
      );
      expect(() => lease.prefetch(length: 300000), throwsArgumentError);
      await lease.release();
      await lease.release();
      expect(releases, 1);
      expect(() => lease.prefetch(), throwsStateError);
      await expectLater(lease.stats(), throwsStateError);
    },
  );
  test(
    'malformed or mismatched native counters cannot become cache evidence',
    () async {
      final media = source();
      Map<String, Object?> value = stats(media);
      mock((call) async {
        if (call.method == 'register') return 'brighton-cache://${'e' * 48}';
        if (call.method == 'stats') return value;
        return null;
      });
      final lease = await BrightonAndroidSharedCache().register(
        media,
        contentLength: 1000000,
      );
      for (final change in [
        {'cachedBytes': 1000001},
        {'playbackCachedBytes': -1},
        {'totalBytes': 5},
        {'resourceDigest': 'b' * 64},
        {'playbackUpstreamBytes': double.nan},
      ]) {
        value = {...stats(media), ...change};
        await expectLater(lease.stats(), throwsStateError);
      }
      await lease.release();
    },
  );
  test(
    'prewarm registers, prefetches leading bytes, releases lease, and honours cancellation',
    () async {
      final calls = <MethodCall>[];
      Completer<Map<String, Object?>>? prefetchGate;
      mock((call) async {
        calls.add(call);
        if (call.method == 'register') return 'brighton-cache://${'b' * 48}';
        if (call.method == 'prefetch') {
          if (prefetchGate case final gate?) return gate.future;
          return {'outcome': 'completed'};
        }
        return null;
      });
      final ok = await BrightonAndroidSharedCache().prewarm(
        source(),
        contentLength: 1000000,
      );
      expect(ok, isTrue);
      expect(calls.map((c) => c.method), ['register', 'prefetch', 'release']);
      final prefetchArgs = calls[1].arguments as Map;
      expect(prefetchArgs['offset'], 0);
      expect(prefetchArgs['length'], 256 * 1024);

      calls.clear();
      final gate = Completer<Map<String, Object?>>();
      prefetchGate = gate;
      final cancel = Completer<void>();
      final cancelledRun = BrightonAndroidSharedCache().prewarm(
        source(),
        contentLength: 1000000,
        cancelled: cancel.future,
      );
      while (!calls.any((c) => c.method == 'prefetch')) {
        await Future<void>.delayed(Duration.zero);
      }
      cancel.complete();
      await Future<void>.delayed(Duration.zero);
      expect(calls.any((c) => c.method == 'cancel'), isTrue);
      gate.complete({'outcome': 'cancelled'});
      expect(await cancelledRun, isFalse);
      expect(calls.last.method, 'release');
    },
  );
}
