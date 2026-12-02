import 'dart:convert';
import 'dart:math' as math;

import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart'
    as backend;
import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'fifteen startup and tail windows survive body traffic beyond the unchanged 32MiB limit',
    (tester) async {
      backend.AVFoundationVideoPlayer.registerWith();
      final sample = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      ).first;
      final run = DateTime.now().microsecondsSinceEpoch;
      MediaSource source(int i, {bool expired = false}) => MediaSource(
        key: ResourceKey(
          tenant: 'cache-pressure',
          permissionScope: 'allowed',
          contentId: '$run-$i',
          assetVersion: 'v1',
        ),
        uri: Uri.parse(sample.url),
        expectedETag: sample.etag,
        requestExpiresAt: expired
            ? DateTime.now().subtract(const Duration(seconds: 1))
            : null,
      );
      final leases = <BrightonIOSRangeLease>[];
      final report = <String, Object?>{
        'scenario': 'metadata_cache_pressure',
        'passed': false,
        'sources': 15,
        'memoryLimitBytes': 32 * 1024 * 1024,
      };
      var traffic = 0;
      final tail = ((sample.contentLength! - 256 * 1024) ~/ 65536) * 65536;
      Future<void> fetch(
        BrightonIOSRangeLease lease,
        int offset,
        int length,
      ) async {
        await lease.prefetch(offset: offset, length: length).done;
        traffic += length;
      }

      try {
        for (var i = 0; i < 15; i++) {
          final lease = await BrightonIOSRangeCache().register(
            source(i),
            contentLength: sample.contentLength!,
          );
          leases.add(lease);
          for (var offset = 0; offset < 1024 * 1024; offset += 256 * 1024) {
            await fetch(lease, offset, 256 * 1024);
          }
          for (
            var offset = tail;
            offset < sample.contentLength!;
            offset += 65536
          ) {
            await fetch(
              lease,
              offset,
              math.min(65536, sample.contentLength! - offset),
            );
          }
        }
        for (final lease in leases) {
          for (
            var offset = 2 * 1024 * 1024;
            offset < 5 * 1024 * 1024;
            offset += 256 * 1024
          ) {
            await fetch(lease, offset, 256 * 1024);
          }
        }
        expect(traffic, greaterThan(32 * 1024 * 1024));
        var resident = 0;
        for (final lease in leases) {
          resident +=
              (await lease.stats()).toJson()['memoryCachedBytes'] as int;
        }
        expect(resident, lessThanOrEqualTo(32 * 1024 * 1024));
        final checked = <Map<String, Object?>>[];
        for (var i = 0; i < 15; i++) {
          final probe = await BrightonIOSRangeCache().register(
            source(i, expired: true),
            contentLength: sample.contentLength!,
          );
          try {
            await probe.prefetch(length: 256 * 1024).done;
            final last = (sample.contentLength! - 1) ~/ 65536 * 65536;
            await probe
                .prefetch(offset: last, length: sample.contentLength! - last)
                .done;
            final stats = await probe.stats();
            expect(stats.prefetchUpstreamBytes, 0);
            expect(
              stats.prefetchCachedBytes,
              256 * 1024 + sample.contentLength! - last,
            );
            checked.add({'index': i, 'stats': stats.toJson()});
          } finally {
            await probe.release();
          }
        }
        report.addAll({
          'passed': true,
          'trafficBytes': traffic,
          'residentBytes': resident,
          'checked': checked,
        });
      } catch (e) {
        report['error'] = e.toString();
        rethrow;
      } finally {
        for (final lease in leases) {
          await lease.release();
        }
        report['closed'] = true;
        debugPrintSynchronously(
          'BRIGHTON_CACHE_PRESSURE_JSON=${jsonEncode(report)}',
        );
      }
    },
  );
}
