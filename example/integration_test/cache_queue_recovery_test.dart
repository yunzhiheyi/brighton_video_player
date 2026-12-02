import 'dart:convert';
import 'dart:io';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
// Default-cache SDK inspected by this diagnostic only.
// ignore: depend_on_referenced_packages
import 'package:flutter_video_caching/flutter_video_caching.dart' as legacy;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final scenario in [
    'cancel_active_wakes_waiting',
    'remove_active_wakes_waiting',
    'cancel_unknown_keeps_deferred',
    'cancel_queued_keeps_deferred',
    'cancel_then_restart_same_url',
  ]) {
    testWidgets('single-player cache queue $scenario', (t) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      const base = String.fromEnvironment('CACHE_FIXTURE_BASE');
      final id = 'b54-${DateTime.now().microsecondsSinceEpoch}';
      final groupA = '$id-a', groupB = '$id-b';
      final urlA = '$base/01.mp4?group=$groupA';
      final urlB = '$base/02.mp4?group=$groupB';
      final client = HttpClient();
      final adapter = FlutterVideoCacheAdapter();
      final a = BrightonVideoController(sourceUrl: urlA, cacheAdapter: adapter);
      final b = BrightonVideoController(sourceUrl: urlB, cacheAdapter: adapter);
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

      Future<Map<String, dynamic>> stats(String group) =>
          fixture('/_stats?group=$group');
      Future<void> until(Future<bool> Function() ready, {int ms = 7000}) async {
        final watch = Stopwatch()..start();
        while (!await ready()) {
          expect(watch.elapsedMilliseconds, lessThan(ms));
          await t.pump();
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      }

      List<Map<String, Object?>> tasks(String url) => legacy
          .VideoProxy
          .downloadManager
          .allTasks
          .where((task) => task.url == url)
          .map(
            (task) => <String, Object?>{
              'start': task.startRange,
              'end': task.endRange,
              'status': task.status.name,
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
        await adapter.removeCache(urlA);
        await adapter.removeCache(urlB);
        final deferred = scenario.endsWith('keeps_deferred');
        if (deferred) {
          // Completion in the preceding case can leave the SDK's 500ms pump
          // timer alive. Drain that timer before testing an otherwise quiet
          // queue; its normal completion wake-up is not caused by this cancel.
          await Future<void>.delayed(const Duration(milliseconds: 650));
          await t.pump();
          if (scenario == 'cancel_queued_keeps_deferred') {
            await a.preCache(downloadNow: false);
          }
          await b.preCache(downloadNow: false);
          await until(() async => tasks(urlB).length == 2);
          row['bBeforeCancel'] = tasks(urlB);
          await a.cancelBackgroundDownload();
          await Future<void>.delayed(const Duration(milliseconds: 500));
          await t.pump();
          row['bAfterCancel'] = tasks(urlB);
          row['bServerAfterCancel'] = await stats(groupB);
          expect((row['bServerAfterCancel'] as Map)['started'], 0);
          expect(tasks(urlB).length, 2);
          expect(tasks(urlB).every((task) => task['status'] == 'IDLE'), true);
        } else {
          await fixture('/_control?group=$groupA&mode=headers');
          await a.downloadInBackground();
          await until(() async => (await stats(groupA))['heldHeaders'] == 2);
          row['aBlocked'] = await stats(groupA);
          if (scenario == 'cancel_then_restart_same_url') {
            await a.cancelBackgroundDownload();
            await until(() async => (await stats(groupA))['active'] == 0);
            await fixture('/_control?group=$groupA&mode=good');
            await a.downloadInBackground();
            await until(() => adapter.isCached(urlA, checkFull: true));
            row['aFullAfterRestart'] = true;
          } else {
            await b.downloadInBackground();
            // Positive premise: B was submitted to the scheduler, not merely
            // deferred by preCache(downloadNow:false).
            await until(
              () async =>
                  tasks(urlB).length == 5 &&
                  tasks(urlB).every(
                    (task) =>
                        task['status'] == 'PAUSED' || task['status'] == 'IDLE',
                  ),
            );
            // The SDK leaves queued work IDLE while both slots are occupied.
            // Let its existing 500ms debounce run before cancelling A, so a
            // still-pending scheduler timer cannot mask a missing wake-up.
            await Future<void>.delayed(const Duration(milliseconds: 650));
            expect((await stats(groupA))['active'], 2);
            row['bBeforeCancel'] = tasks(urlB);
            row['bServerBeforeCancel'] = await stats(groupB);
            expect((row['bServerBeforeCancel'] as Map)['started'], 0);
            final watch = Stopwatch()..start();
            if (scenario == 'remove_active_wakes_waiting') {
              await a.removeCache();
            } else {
              await a.cancelBackgroundDownload();
            }
            while ((await stats(groupB))['started'] == 0 &&
                watch.elapsedMilliseconds < 1500) {
              await t.pump();
              await Future<void>.delayed(const Duration(milliseconds: 25));
            }
            row['cancelToBStartObservedMs'] = watch.elapsedMilliseconds;
            row['bAfterCancel'] = tasks(urlB);
            row['bServerAfterCancel'] = await stats(groupB);
            row['aAfterCancel'] = await stats(groupA);
            expect((row['aAfterCancel'] as Map)['mode'], 'headers');
            expect(
              (row['bServerAfterCancel'] as Map)['started'],
              greaterThan(0),
            );
            await until(() => adapter.isCached(urlB, checkFull: true));
            row['bFullCached'] = true;
            if (scenario == 'remove_active_wakes_waiting') {
              final key = legacy.DownloadTask(
                uri: Uri.parse(urlA),
                startRange: 0,
                endRange: 1,
              ).matchUrl;
              row['aMetadataAfterRemove'] = legacy.LruCacheSingleton()
                  .storageMap()
                  .containsKey(key);
              row['aHintAfterRemove'] = adapter.hasFullCacheHint(urlA);
              expect(row['aMetadataAfterRemove'], false);
              expect(row['aHintAfterRemove'], false);
            }
          }
        }
        row['passed'] = true;
      } finally {
        await fixture('/_control?group=$groupA&mode=good');
        await adapter.cancelDownloads(urlA);
        await adapter.cancelDownloads(urlB);
        await until(
          () async =>
              (await stats(groupA))['active'] == 0 &&
              (await stats(groupB))['active'] == 0,
        );
        await adapter.removeCache(urlA);
        await adapter.removeCache(urlB);
        await a.close();
        await b.close();
        row['aAtClose'] = await stats(groupA);
        row['bAtClose'] = await stats(groupB);
        client.close(force: true);
        debugPrintSynchronously('BRIGHTON_CACHE_QUEUE=${jsonEncode(row)}');
      }
    }, timeout: const Timeout(Duration(minutes: 1)));
  }
}
