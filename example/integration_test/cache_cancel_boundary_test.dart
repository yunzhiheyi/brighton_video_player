import 'dart:convert';
import 'dart:io';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
// Default cache SDK inspected only by this diagnostic.
// ignore: depend_on_referenced_packages
import 'package:flutter_video_caching/flutter_video_caching.dart' as legacy;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final scenario in [
    'cancel_queued',
    'cancel_headers',
    'remove_headers',
  ]) {
    testWidgets('single-player cache $scenario', (t) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      const base = String.fromEnvironment('CACHE_FIXTURE_BASE');
      final group = 'b53-${DateTime.now().microsecondsSinceEpoch}';
      final origin = '$base/02.mp4?group=$group';
      final client = HttpClient();
      final adapter = FlutterVideoCacheAdapter();
      final controller = BrightonVideoController(
        sourceUrl: origin,
        cacheAdapter: adapter,
      );
      final row = <String, Object?>{
        'platform': Platform.operatingSystem,
        'scenario': scenario,
        'passed': false,
      };
      Future<Map<String, dynamic>> fixture(String path) async {
        final response = await (await client.getUrl(Uri.parse('$base$path')))
            .close();
        return jsonDecode(await response.transform(utf8.decoder).join())
            as Map<String, dynamic>;
      }

      Future<Map<String, dynamic>> stats() => fixture('/_stats?group=$group');
      Future<void> until(Future<bool> Function() ready, {int ms = 7000}) async {
        final watch = Stopwatch()..start();
        while (!await ready()) {
          expect(watch.elapsedMilliseconds, lessThan(ms));
          await t.pump();
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      }

      List<Map<String, Object?>> tasks() => legacy
          .VideoProxy
          .downloadManager
          .allTasks
          .where((task) => task.url == origin)
          .map(
            (task) => <String, Object?>{
              'id': task.id,
              'start': task.startRange,
              'end': task.endRange,
              'status': task.status.name,
              'hasCancelToken': task.cancelToken != null,
            },
          )
          .toList();
      try {
        await BrightonVideoBootstrap.ensureInitialized(
          config: const BrightonVideoCacheConfig(
            segmentSize: 1,
            maxMemoryCacheSize: 4,
            maxStorageCacheSize: 16,
          ),
        );
        await adapter.removeCache(origin);
        if (scenario == 'cancel_queued') {
          await controller.preCache(downloadNow: false);
          row['tasksAtReturn'] = tasks();
          await controller.cancelBackgroundDownload();
          await Future<void>.delayed(const Duration(milliseconds: 400));
          await t.pump();
          row['lateTasks'] = tasks();
          expect(row['lateTasks'], isEmpty);
        } else {
          await fixture('/_control?group=$group&mode=headers');
          await controller.downloadInBackground();
          await until(() async {
            final state = await stats();
            return state['active'] > 0 && state['heldHeaders'] > 0;
          });
          row['blocked'] = await stats();
          row['tasksBeforeCancel'] = tasks();
          expect(
            (row['tasksBeforeCancel'] as List).any(
              (e) => e['hasCancelToken'] == true,
            ),
            true,
          );
          final watch = Stopwatch()..start();
          if (scenario == 'remove_headers') {
            await controller.removeCache();
          } else {
            await controller.cancelBackgroundDownload();
          }
          while ((await stats())['active'] > 0 &&
              watch.elapsedMilliseconds < 1500) {
            await t.pump();
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          row['cancelToObservationMs'] = watch.elapsedMilliseconds;
          row['afterCancelBeforeRelease'] = await stats();
          row['lateTasks'] = tasks();
          expect((row['afterCancelBeforeRelease'] as Map)['mode'], 'headers');
          expect((row['afterCancelBeforeRelease'] as Map)['active'], 0);
          expect(row['lateTasks'], isEmpty);
          await fixture('/_control?group=$group&mode=good');
          await Future<void>.delayed(const Duration(milliseconds: 350));
          await until(() async => (await stats())['active'] == 0);
          row['afterRelease'] = await stats();
          if (scenario == 'remove_headers') {
            final metadata = legacy.DownloadTask(
              uri: Uri.parse(origin),
              startRange: 0,
              endRange: 1,
            ).matchUrl;
            row['metadataAfterRemove'] = legacy.LruCacheSingleton()
                .storageMap()
                .containsKey(metadata);
            row['cachedAfterRemove'] = await adapter.isCached(
              origin,
              checkFull: true,
            );
            row['hintAfterRemove'] = adapter.hasFullCacheHint(origin);
            row['controllerCacheState'] = controller.cacheStateText;
            expect(row['metadataAfterRemove'], false);
            expect(row['cachedAfterRemove'], false);
            expect(row['hintAfterRemove'], false);
            expect(row['controllerCacheState'], 'NOT_CACHED');
          }
        }
        await controller.preCache(downloadNow: false);
        await until(() async => tasks().length == 2);
        row['restartQueuedTasks'] = tasks().length;
        row['passed'] = true;
      } finally {
        await fixture('/_control?group=$group&mode=good');
        await adapter.cancelDownloads(origin);
        await until(() async => (await stats())['active'] == 0);
        await adapter.removeCache(origin);
        await controller.close();
        row['fixtureAtClose'] = await stats();
        client.close(force: true);
        debugPrintSynchronously('BRIGHTON_CACHE_BOUNDARY=${jsonEncode(row)}');
      }
    }, timeout: const Timeout(Duration(minutes: 1)));
  }
}
