import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
// Original-byte verification only.
// ignore: depend_on_referenced_packages
import 'package:crypto/crypto.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final remove in [false, true]) {
    testWidgets(
      'single-player rapid ${remove ? 'remove' : 'cancel'} and restart',
      (t) async {
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.portraitUp,
        ]);
        const base = String.fromEnvironment('CACHE_FIXTURE_BASE');
        final group = 'b55-${DateTime.now().microsecondsSinceEpoch}';
        final origin = '$base/02.mp4?group=$group';
        final adapter = FlutterVideoCacheAdapter();
        final controller = BrightonVideoController(
          sourceUrl: origin,
          cacheAdapter: adapter,
        );
        final client = HttpClient();
        final row = <String, Object?>{
          'platform': Platform.operatingSystem,
          'scenario': remove ? 'rapid_remove_restart' : 'rapid_cancel_restart',
          'passed': false,
          'cycles': <Map<String, Object?>>[],
        };
        Future<Map<String, dynamic>> fixture(String path) async {
          final response = await (await client.getUrl(Uri.parse('$base$path')))
              .close();
          return jsonDecode(await response.transform(utf8.decoder).join())
              as Map<String, dynamic>;
        }

        Future<Map<String, dynamic>> stats() => fixture('/_stats?group=$group');
        Future<void> until(Future<bool> Function() ready) async {
          final watch = Stopwatch()..start();
          while (!await ready()) {
            expect(watch.elapsedMilliseconds, lessThan(12000));
            await t.pump();
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
        }

        try {
          await BrightonVideoBootstrap.ensureInitialized(
            config: const BrightonVideoCacheConfig(
              segmentSize: 1,
              maxMemoryCacheSize: 4,
              maxStorageCacheSize: 16,
            ),
          );
          for (var cycle = 0; cycle < 3; cycle++) {
            await fixture('/_cache_control?mode=good');
            await controller.removeCache();
            final before = await stats();
            await fixture('/_control?group=$group&mode=body');
            await controller.downloadInBackground();
            await until(
              () async => (await stats())['heldBody'] > before['heldBody'],
            );
            final result = <String, Object?>{
              'cycle': cycle,
              'blocked': await stats(),
            };
            if (remove) {
              await controller.removeCache();
            } else {
              await controller.cancelBackgroundDownload();
            }
            // Deliberately do not wait for the old server requests to drain.
            await fixture('/_control?group=$group&mode=good');
            await controller.downloadInBackground();
            await until(() => adapter.isCached(origin, checkFull: true));
            await controller.refreshCacheState();
            result['cacheStateAfterRestart'] = controller.cacheStateText;
            expect(controller.cacheState, BrightonVideoCacheState.fullCached);
            await fixture('/_cache_control?mode=offline');
            final offlineBefore = await fixture('/_cache_stats');
            final proxy = await adapter.resolvePlayableUri(
              origin,
              preferProxy: true,
            );
            final request = await client.getUrl(proxy);
            request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
            final response = await request.close().timeout(
              const Duration(seconds: 10),
            );
            final bytes = await response
                .fold<BytesBuilder>(
                  BytesBuilder(copy: false),
                  (b, chunk) => b..add(chunk),
                )
                .timeout(const Duration(seconds: 15));
            result['sha256'] = sha256.convert(bytes.takeBytes()).toString();
            final offlineAfter = await fixture('/_cache_stats');
            result['offlineHeadDelta'] =
                offlineAfter['heads'] - offlineBefore['heads'];
            result['offlineGetDelta'] =
                offlineAfter['gets'] - offlineBefore['gets'];
            expect(
              result['sha256'],
              const String.fromEnvironment('CACHE_EXPECTED_SHA256'),
            );
            expect(result['offlineHeadDelta'], 0);
            expect(result['offlineGetDelta'], 0);
            (row['cycles'] as List).add(result);
          }
          row['passed'] = true;
        } finally {
          await fixture('/_cache_control?mode=good');
          await fixture('/_control?group=$group&mode=good');
          await adapter.cancelDownloads(origin);
          await until(() async => (await stats())['active'] == 0);
          await adapter.removeCache(origin);
          await controller.close();
          row['fixtureAtClose'] = await stats();
          client.close(force: true);
          debugPrintSynchronously('BRIGHTON_CACHE_RESTART=${jsonEncode(row)}');
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
}
