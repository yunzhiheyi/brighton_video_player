import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_video_player/brighton_feed.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';
// Unmodified transitive official implementation, explicitly selected for A/B.
// ignore: depend_on_referenced_packages
import 'package:video_player_avfoundation/video_player_avfoundation.dart'
    as official;

final _clock = DynamicLibrary.process()
    .lookupFunction<Uint64 Function(Int32), int Function(int)>(
      'clock_gettime_nsec_np',
    );
double _uptime() => _clock(8) / 1e6;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final samples = decodeVideoSamples(
    const String.fromEnvironment('VIDEO_SAMPLES'),
  );
  final run = DateTime.now().microsecondsSinceEpoch;
  const pilot = bool.fromEnvironment('COMPARE_PILOT');
  const blocks = int.fromEnvironment('COMPARE_BLOCKS', defaultValue: 2);
  final root = Directory('${Directory.systemTemp.path}/brighton-compare-$run');

  testWidgets('official direct versus native supply, image observation', (
    tester,
  ) async {
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    await root.create(recursive: true);
    final rows = <Map<String, Object?>>[];
    var sequence = 0;
    for (var block = 0; block < (pilot ? 1 : blocks); block++) {
      for (final route
          in pilot
              ? ['official', 'native']
              : ['official', 'native', 'native', 'official']) {
        var indices = List.generate(pilot ? 1 : samples.length, (i) => i);
        if (block.isOdd) indices = indices.reversed.toList();
        for (final index in indices) {
          final source = samples[index];
          final sample = VideoSample(
            id: '$run-${++sequence}-${source.id}',
            title: source.title,
            url: source.url,
            contentLength: source.contentLength,
            etag: source.etag,
          );
          final row = <String, Object?>{
            'sequence': sequence,
            'block': block + 1,
            'route': route,
            'source': index + 1,
            'passed': false,
            'CDNColdControlled': false,
            'OSMediaCacheControlled': false,
            'imageEvidence': 'flutter_raster_snapshot_not_physical_display',
          };
          rows.add(row);
          final key = GlobalKey();
          BrightonIOSFeedPlayback? playback;
          VideoPlayerController? player;
          var initialized = false, done = false;
          Object? failure;
          double? start;
          Future<void>? work;
          Future<void> tick() async {
            await tester.pump();
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }

          try {
            if (route == 'official') {
              official.AVFoundationVideoPlayer.registerWith();
              player = VideoPlayerController.networkUrl(
                Uri.parse(sample.url),
                httpHeaders: {
                  'Accept-Encoding': 'identity',
                  if (sample.etag != null) 'If-Match': sample.etag!,
                },
              );
            } else {
              playback = BrightonIOSFeedPlayback();
              await playback.open();
              final media = BrightonFeedMedia(
                source: sample.toDemoSource(),
                contentLength: sample.contentLength!,
              );
              final lease = await BrightonIOSRangeCache().register(
                media.source,
                contentLength: media.contentLength,
                selectedStartup: true,
              );
              row['cachedBeforeBytes'] = (await lease.stats()).cachedBytes;
              await lease.release();
              expect(row['cachedBeforeBytes'], 0);
            }
            Widget video() {
              if (playback != null) {
                return playback.buildVideo(tester.element(find.byKey(key)));
              }
              if (!player!.value.isInitialized) return const SizedBox();
              return AspectRatio(
                aspectRatio: player.value.aspectRatio,
                child: VideoPlayer(player),
              );
            }

            await tester.pumpWidget(
              MaterialApp(
                home: Scaffold(
                  body: Center(
                    child: RepaintBoundary(
                      key: key,
                      child: SizedBox(
                        width: 240,
                        height: 360,
                        child: ColoredBox(
                          color: Colors.black,
                          child: AnimatedBuilder(
                            animation: playback ?? player!,
                            builder: (context, _) {
                              if (playback != null) {
                                return playback.buildVideo(context);
                              }
                              return Center(child: video());
                            },
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tick();
            start = _uptime();
            row['startUptimeMs'] = start;
            work =
                () async {
                  if (playback != null) {
                    final committed = await playback.select(
                      sample.id,
                      BrightonFeedMedia(
                        source: sample.toDemoSource(),
                        contentLength: sample.contentLength!,
                      ),
                    );
                    // Do not call Flutter's guarded expect while pump is active.
                    if (!committed) {
                      throw StateError('Selection did not commit');
                    }
                  } else {
                    await player!.initialize();
                    initialized = true;
                    row['initializeMs'] = _uptime() - start!;
                    await player!.play();
                  }
                  row['operationDoneMs'] = _uptime() - start!;
                }().then<void>(
                  (_) => done = true,
                  onError: (Object e, StackTrace _) {
                    failure = e;
                    done = true;
                  },
                );
            final observations = <Map<String, Object?>>[];
            row['observations'] = observations;
            double lastImage = -1000;
            double? firstImage, firstPosition;
            double lastPositionPoll = -1000;
            var maximumPosition = 0;
            while (_uptime() - start < 20000) {
              await tick();
              final now = _uptime() - start;
              if (failure != null) throw failure!;
              if (now - lastImage >= 100 &&
                  (firstImage == null || now >= firstImage + 650)) {
                lastImage = now;
                final boundary =
                    key.currentContext!.findRenderObject()!
                        as RenderRepaintBoundary;
                if (boundary.debugNeedsPaint) continue;
                final image = await boundary.toImage(pixelRatio: .5);
                final bytes = (await image.toByteData(
                  format: ui.ImageByteFormat.rawRgba,
                ))!.buffer.asUint8List();
                var bright = 0, sum = 0;
                for (var i = 0; i < bytes.length; i += 4) {
                  final value = bytes[i] + bytes[i + 1] + bytes[i + 2];
                  sum += value;
                  if (value > 90) bright++;
                }
                final fraction = bright / (bytes.length / 4);
                final positive = fraction > .05;
                final stamp = _uptime() - start;
                final observation = <String, Object?>{
                  'captureStartedMs': now,
                  'captureCompletedMs': stamp,
                  'brightFraction': fraction,
                  'meanRGB': sum / (bytes.length / 4) / 3,
                  'nonBlack': positive,
                };
                observations.add(observation);
                if (positive &&
                    (firstImage == null || stamp >= firstImage + 650)) {
                  final png = await image.toByteData(
                    format: ui.ImageByteFormat.png,
                  );
                  final file = File(
                    '${root.path}/$sequence-${observations.length}.png',
                  );
                  await file.writeAsBytes(png!.buffer.asUint8List());
                  observation['imagePath'] = file.path;
                }
                if (positive) firstImage ??= stamp;
                image.dispose();
              }
              if (now - lastPositionPoll >= 100) {
                lastPositionPoll = now;
                final videoPlayer =
                    player ??
                    (find.byType(VideoPlayer).evaluate().isEmpty
                        ? null
                        : tester
                              .widget<VideoPlayer>(find.byType(VideoPlayer))
                              .controller);
                if (videoPlayer != null && videoPlayer.value.isInitialized) {
                  final position = (await videoPlayer.position.timeout(
                    const Duration(seconds: 1),
                  ))!.inMilliseconds;
                  if (position > maximumPosition) maximumPosition = position;
                  if (position >= 100) firstPosition ??= _uptime() - start;
                }
              }
              if (done &&
                  firstImage != null &&
                  maximumPosition >= 1000 &&
                  _uptime() - start >= firstImage + 700) {
                break;
              }
            }
            row.addAll({
              'firstNonBlackSnapshotMs': firstImage,
              'firstPosition100Ms': firstPosition,
              'maximumPositionMs': maximumPosition,
              'initialized': route == 'official' ? initialized : null,
            });
            if (playback != null) {
              await playback.snapshot(includeRanges: true);
              row['diagnostics'] = playback.diagnostics;
            }
            expect(done, true);
            expect(
              firstImage,
              isNotNull,
              reason: 'Raster capture must contain video pixels',
            );
            expect(maximumPosition, greaterThanOrEqualTo(1000));
            row['passed'] = true;
          } catch (e) {
            row['failureType'] = e.runtimeType.toString();
            if (e is FlutterError) {
              row['failureDetail'] = e.toString().split('\n').first;
            }
            row['failedAfterMs'] = start == null ? null : _uptime() - start;
          } finally {
            await tester.pumpWidget(const SizedBox());
            if (playback != null) {
              await playback.close();
              playback.dispose();
            }
            if (player != null) await player.dispose();
            if (work != null) await work;
            row['closed'] = true;
            debugPrintSynchronously('BRIGHTON_COMPARE_ROW=${jsonEncode(row)}');
            await File(
              '${root.path}/rows.json',
            ).writeAsString(jsonEncode(rows));
          }
        }
      }
    }
    expect(rows.every((r) => r['passed'] == true), true);
    debugPrintSynchronously(
      'BRIGHTON_COMPARE_COMPLETE=${jsonEncode({'rows': rows.length, 'root': root.path})}',
    );
  }, timeout: const Timeout(Duration(minutes: 30)));
}
