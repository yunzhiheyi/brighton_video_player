import 'dart:async';

import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const channel = MethodChannel('brighton.dev/ios_ranges');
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
  'providedBytes': 32768,
  'playbackSharedBytes': 0,
  'loadingRequests': 1,
  'cancelledRequests': 0,
  'droppedRangeRecords': 0,
  'rangeRecords': [
    {
      'startOffset': 0,
      'endOffset': 65536,
      'respondedBytes': 65536,
      'status': 'completed',
    },
  ],
  'cacheScope': 'process_memory_only',
};
void mock(Future<Object?> Function(MethodCall) handler) =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, handler);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'per-attempt metrics preserve timing and strip private transport fields',
    () async {
      final media = source();
      final value = stats(media)
        ..['transportRecords'] = [
          {
            'requestId': 1,
            'attempt': 0,
            'startOffset': 0,
            'endOffset': 65536,
            'purpose': 'playback',
            'playbackAtStart': true,
            'queuedUptimeMs': 10.0,
            'startedUptimeMs': 12.0,
            'firstBodyUptimeMs': 50.0,
            'startedEpochMs': 1796031000000.0,
            'responseEpochMs': 1796031000050.0,
            'cdnResponse': {
              'ageSeconds': 123,
              'qnmCache': 'Hit',
              'qiniuRequestId': 'test_request_1',
              'qiniuMiddleRequestId': 'test_middle_1',
              'qiniuZone': '2',
              'set-cookie': 'private',
              'authorization': 'private',
              'url': media.uri.toString(),
            },
            'completedUptimeMs': 70.0,
            'bytesReceived': 65536,
            'statusCode': 206,
            'url': media.uri.toString(),
            'headers': media.headers,
            'transactions': [
              {
                'reusedConnection': true,
                'proxyConnection': false,
                'protocolName': 'h2',
                'fetchType': 1,
                'requestToResponseMs': 35.0,
                'requestUptimeMs': 13.0,
                'responseUptimeMs': 48.0,
                'privateField': 'private',
                'tlsMs': -1.0,
              },
            ],
          },
        ];
      mock((call) async {
        if (call.method == 'register') {
          return 'brighton-ios-range://${'d' * 48}/media.mp4';
        }
        if (call.method == 'stats') return value;
        return null;
      });
      final lease = await BrightonIOSRangeCache().register(
        media,
        contentLength: 1000000,
      );
      final report = (await lease.stats()).toJson();
      final records = report['transportRecords'] as List;
      expect(records.single['firstBodyUptimeMs'], 50.0);
      expect(records.single['startedEpochMs'], 1796031000000.0);
      expect(records.single['cdnResponse']['qnmCache'], 'Hit');
      expect(records.single['cdnResponse']['qiniuRequestId'], 'test_request_1');
      expect(records.single['cdnResponse']['ageSeconds'], 123);
      expect(records.single['transactions'].single['reusedConnection'], true);
      expect(records.single['transactions'].single.containsKey('tlsMs'), false);
      expect(report.toString(), isNot(contains('private')));
      value['transportRecords'] = List.filled(65, records.single);
      await expectLater(lease.stats(), throwsStateError);
      value['transportRecords'] = [
        {...records.single as Map, 'endOffset': 1000001},
      ];
      await expectLater(lease.stats(), throwsStateError);
      await lease.release();
    },
  );
  test(
    'persistent coverage and disk counters survive parsing without double counting memory',
    () async {
      final media = source();
      final value = stats(media)
        ..addAll({
          'cacheScope': 'memory_and_disk',
          'cachedBytes': 131072,
          'diskCachedBytes': 131072,
          'memoryCachedBytes': 65536,
          'diskReadBytes': 65536,
          'diskResidentBytes': 150000,
        });
      mock((call) async {
        if (call.method == 'register') {
          return 'brighton-ios-range://${'b' * 48}/media.mp4';
        }
        if (call.method == 'stats') return value;
        return null;
      });
      final lease = await BrightonIOSRangeCache().register(
        media,
        contentLength: 1000000,
      );
      final snapshot = await lease.stats();
      expect(snapshot.cachedBytes, 131072);
      expect(snapshot.toJson()['cacheScope'], 'memory_and_disk');
      expect(snapshot.toJson()['diskReadBytes'], 65536);
      value['diskReadBytes'] = -1;
      await expectLater(lease.stats(), throwsStateError);
      await lease.release();
    },
  );
  test(
    'controller adapter reports coverage without initializing a legacy proxy',
    () async {
      final media = source();
      mock((call) async {
        if (call.method == 'register') {
          return 'brighton-ios-range://${'f' * 48}/media.mp4';
        }
        if (call.method == 'stats') return stats(media);
        if (call.method == 'prefetch') return {'outcome': 'completed'};
        return null;
      });
      final lease = await BrightonIOSRangeCache().register(
        media,
        contentLength: 1000000,
      );
      final adapter = BrightonIOSVideoCacheAdapter(lease);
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
          return 'brighton-ios-range://${'a' * 48}/media.mp4';
        }
        if (call.method == 'stats') {
          return {...stats(media), 'ignoredPrivateField': 'private'};
        }
        return null;
      });
      final lease = await BrightonIOSRangeCache().register(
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
          BrightonIOSRangeCache().register(media, contentLength: 1000000),
          throwsA(anything),
        );
      }
      await expectLater(
        BrightonIOSRangeCache().register(source(), contentLength: 0),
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
          return 'brighton-ios-range://${'b' * 48}/media.mp4';
        }
        return null;
      });
      final expiry = DateTime(2000);
      final lease = await BrightonIOSRangeCache().register(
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
      if (call.method == 'register') {
        return 'brighton-ios-range://${'c' * 48}/media.mp4';
      }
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
    final lease = await BrightonIOSRangeCache().register(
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
        if (call.method == 'register') {
          return 'brighton-ios-range://${'d' * 48}/media.mp4';
        }
        if (call.method == 'release') releases++;
        return null;
      });
      final lease = await BrightonIOSRangeCache().register(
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
        if (call.method == 'register') {
          return 'brighton-ios-range://${'e' * 48}/media.mp4';
        }
        if (call.method == 'stats') return value;
        return null;
      });
      final lease = await BrightonIOSRangeCache().register(
        media,
        contentLength: 1000000,
      );
      for (final change in [
        {'cachedBytes': 1000001},
        {
          'rangeRecords': [
            {
              'startOffset': 0,
              'endOffset': 65536,
              'respondedBytes': 10,
              'status': 'completed',
            },
          ],
        },
        {'playbackCachedBytes': -1},
        {'totalBytes': 5},
        {'resourceDigest': 'b' * 64},
        {'playbackUpstreamBytes': double.nan},
        {'playbackHttpRequests': -1},
        {'prefetchHttpRequests': '1'},
        {'rangeMimeOverrides': double.infinity},
      ]) {
        value = {...stats(media), ...change};
        await expectLater(lease.stats(), throwsStateError);
      }
      await lease.release();
    },
  );
  test(
    'range diagnostics retain safe reason codes and omit transport secrets',
    () async {
      final media = source();
      mock((call) async {
        if (call.method == 'register') {
          return 'brighton-ios-range://${'f' * 48}/media.mp4';
        }
        if (call.method == 'stats') {
          return {
            ...stats(media),
            'playbackHttpRequests': 3,
            'prefetchHttpRequests': 1,
            'rangeMimeOverrides': 1,
            'rangeRecords': [
              for (final reason in [
                'invalid_content_type',
                media.uri.toString(),
              ])
                {
                  'startOffset': 65536,
                  'endOffset': 131072,
                  'respondedBytes': 0,
                  'status': 'failed',
                  'failureReason': reason,
                  'headers': media.headers,
                },
            ],
          };
        }
        return null;
      });
      final lease = await BrightonIOSRangeCache().register(
        media,
        contentLength: 1000000,
      );
      final snapshot = (await lease.stats()).toJson();
      expect(snapshot['playbackHttpRequests'], 3);
      expect(snapshot['rangeMimeOverrides'], 1);
      final records = snapshot['rangeRecords'] as List;
      expect(records.first['failureReason'], 'invalid_content_type');
      expect(records.last.containsKey('failureReason'), isFalse);
      expect(snapshot.toString(), isNot(contains('private')));
      expect(snapshot.toString(), isNot(contains('Authorization')));
      await lease.release();
    },
  );
  test(
    'prewarm registers, fetches leading bytes with metadata, releases lease, and honours cancellation',
    () async {
      final calls = <MethodCall>[];
      Completer<Map<String, Object?>>? prefetchGate;
      mock((call) async {
        calls.add(call);
        if (call.method == 'register') {
          return 'brighton-ios-range://${'a' * 48}/media.mp4';
        }
        if (call.method == 'prefetch') {
          if (prefetchGate case final gate?) return gate.future;
          return {'outcome': 'completed'};
        }
        return null;
      });
      final ok = await BrightonIOSRangeCache().prewarm(
        source(),
        contentLength: 1000000,
      );
      expect(ok, isTrue);
      expect(calls.map((c) => c.method), ['register', 'prefetch', 'release']);
      final prefetchArgs = calls[1].arguments as Map;
      expect(prefetchArgs['offset'], 0);
      expect(prefetchArgs['length'], 256 * 1024);
      expect(prefetchArgs['includeMetadata'], isTrue);

      calls.clear();
      final gate = Completer<Map<String, Object?>>();
      prefetchGate = gate;
      final cancel = Completer<void>();
      final cancelledRun = BrightonIOSRangeCache().prewarm(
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

      calls.clear();
      final preCancelled = Completer<void>()..complete();
      expect(
        await BrightonIOSRangeCache().prewarm(
          source(),
          contentLength: 1000000,
          cancelled: preCancelled.future,
        ),
        isFalse,
      );
      expect(calls, isEmpty);
    },
  );
  test(
    'disk cache configuration validates bounds and forwards native failure',
    () async {
      final calls = <MethodCall>[];
      mock((call) async {
        calls.add(call);
        if ((call.arguments as Map)['maxStorageBytes'] == 128 * 1024 * 1024) {
          throw PlatformException(code: 'cache_already_initialized');
        }
        return null;
      });
      final cache = BrightonIOSRangeCache();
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
        256 * 1024 * 1024,
      );
      await expectLater(
        cache.configure(maxStorageBytes: 128 * 1024 * 1024),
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
}
