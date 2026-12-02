import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:brighton_native_android/feed_playback.dart';
import 'package:brighton_native_android/frame_source.dart';
import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/native_feed_demo_page.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

import 'feed_demo_probe.dart';

/// Test-only metadata API inside the app process. Video bytes use the supplied
/// URLs. This is an HTTP-boundary fixture, not a connected business service.
class _Metadata {
  _Metadata(this.samples, this.run);
  final List<VideoSample> samples;
  final int run;
  late HttpServer server;
  final client = HttpClient();
  var epoch = -1, refreshes = 0, pages = 0, tails = 0, cancellations = 0;
  var failPage = true, failRefresh = false, holdPage = false;
  final pageStarted = Completer<void>(), releasePage = Completer<void>();
  final calls = <Map<String, Object?>>[];

  List<Map<String, Object?>> items(int start, int end, int version) => [
    for (var i = start; i < end; i++)
      {
        'id': 'fixture46-$run-$version-$i',
        'title': '${samples[i % samples.length].title} · ${i + 1}',
        'url': samples[i % samples.length].url,
        'contentLength': samples[i % samples.length].contentLength,
        'etag': samples[i % samples.length].etag,
      },
  ];

  Future<void> open() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) => unawaited(_serve(request)));
  }

  Future<void> _serve(HttpRequest request) async {
    request.response.done.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    final q = request.uri.queryParameters;
    final refresh = q['refresh'] == '1', tail = q['tail'] == '1';
    final cursor = int.tryParse(q['cursor'] ?? '0') ?? 0;
    final call = <String, Object?>{
      'refresh': refresh,
      'tail': tail,
      'cursor': cursor,
    };
    calls.add(call);
    try {
      Map<String, Object?> body;
      if (refresh) {
        refreshes++;
        if (failRefresh) {
          failRefresh = false;
          request.response.statusCode = 503;
          body = {'error': 'fixture_refresh_failure'};
        } else {
          epoch++;
          body = {
            'items': items(0, 5, epoch),
            'hasMore': true,
            'nextCursor': 5,
          };
        }
      } else if (tail && cursor >= 7) {
        tails++;
        final append = cursor == 7 && tails == 2;
        body = {
          'items': append ? items(7, 8, epoch) : <Object?>[],
          'hasMore': false,
          'nextCursor': append ? 8 : cursor,
        };
      } else {
        pages++;
        final version = epoch;
        if (holdPage) {
          if (!pageStarted.isCompleted) pageStarted.complete();
          await releasePage.future;
        }
        if (failPage) {
          failPage = false;
          request.response.statusCode = 503;
          body = {'error': 'fixture_page_failure'};
        } else {
          body = {
            'items': items(5, 7, version),
            'hasMore': false,
            'nextCursor': 7,
          };
        }
      }
      call['status'] = request.response.statusCode;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(body));
      await request.response.close();
      call['responseCompleted'] = true;
    } catch (error) {
      call['responseFailureType'] = error.runtimeType.toString();
    }
  }

  Future<BrightonFeedPage<VideoSample>> load(
    BrightonFeedRequest request,
  ) async {
    final uri = Uri.parse('http://127.0.0.1:${server.port}/feed').replace(
      queryParameters: {
        'refresh': request.isRefresh ? '1' : '0',
        'tail': request.isTailCheck ? '1' : '0',
        if (request.cursor != null) 'cursor': '${request.cursor}',
      },
    );
    final transport = await client.getUrl(uri);
    var cancelled = false;
    request.cancelled.then((_) {
      cancelled = true;
      cancellations++;
      transport.abort(StateError('fixture_request_cancelled'));
    }).ignore();
    final response = await transport.close();
    final text = await utf8.decoder.bind(response).join();
    if (cancelled) throw StateError('fixture_request_cancelled');
    if (response.statusCode != 200) {
      throw HttpException('Fixture HTTP ${response.statusCode}');
    }
    final body = jsonDecode(text) as Map<String, dynamic>;
    return BrightonFeedPage(
      items: decodeVideoSamples(jsonEncode(body['items'])),
      hasMore: body['hasMore'] as bool,
      nextCursor: body['nextCursor'],
    );
  }

  Future<void> close() async {
    if (!releasePage.isCompleted) releasePage.complete();
    client.close(force: true);
    await server.close(force: true);
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'host page HTTP paging, overlays, route visibility and native release',
    (t) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final samples = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      );
      expect(samples.length, 5);
      final fixture = _Metadata(samples, DateTime.now().microsecondsSinceEpoch);
      await fixture.open();
      final observer = RouteObserver<PageRoute<dynamic>>();
      late BrightonFeedPlayback playback;
      final output = Platform.isIOS
          ? BrightonAVFrameSource()
          : BrightonAndroidFrameSource();
      var ticket = 46000, opened = 0;
      final report = <String, Object?>{
        'scenario': 'host_page_acceptance',
        'platform': Platform.operatingSystem,
        'metadataSource': 'in_process_HTTP_fixture_not_business_API',
        'physicalDeviceAcceptance': false,
        'passed': false,
        'frames': <Map<String, Object?>>[],
      };
      final frames = report['frames']! as List<Map<String, Object?>>;
      Future<void> tick() async {
        await t.pump();
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }

      Future<void> until(bool Function() done) async {
        final watch = Stopwatch()..start();
        while (!done() && watch.elapsedMilliseconds < 25000) {
          await tick();
        }
        expect(done(), true);
      }

      Future<void> wait(int ms) async {
        final watch = Stopwatch()..start();
        while (watch.elapsedMilliseconds < ms) {
          await tick();
        }
      }

      Future<void> snapshot() async {
        if (playback is BrightonIOSFeedPlayback) {
          await (playback as BrightonIOSFeedPlayback).snapshot();
        }
        if (playback is BrightonAndroidFeedPlayback) {
          await (playback as BrightonAndroidFeedPlayback).snapshot();
        }
      }

      VideoPlayerController player() =>
          t.widget<VideoPlayer>(find.byType(VideoPlayer)).controller;
      int nativeId(VideoPlayerController controller) {
        // Same pinned, test-only identifier boundary as the frame adapters.
        // ignore: invalid_use_of_visible_for_testing_member
        return controller.playerId;
      }

      Future<bool> nativeArm(int id, BrightonFrameRequest r) async =>
          await MethodChannel(
            Platform.isIOS
                ? 'brighton.dev/frame_evidence'
                : 'brighton.dev/android_frame_evidence',
          ).invokeMethod<bool>('arm', {'playerId': id, ...r.toJson()}) ??
          false;
      BrightonFrameRequest request(String digest, Duration target) =>
          BrightonFrameRequest(
            ticket: ++ticket,
            resourceDigest: digest,
            sessionId: 46,
            generation: 1,
            operationId: ticket,
            surfaceGeneration: 1,
            target: target,
          );
      Future<void> observe(String phase) async {
        final feed = demoFeed(t)!;
        final video = player();
        final position = (await video.position)!;
        final r = request(
          feed.mediaBuilder(feed.currentItem!).source.key.digest,
          position + const Duration(milliseconds: 160),
        );
        final result = Completer<BrightonOutputFrame>();
        final sub = output.watch(video).listen((frame) {
          if (!result.isCompleted && r.accepts(frame)) result.complete(frame);
        });
        try {
          expect(await output.arm(video, r), true);
          await until(() => result.isCompleted);
          frames.add({'phase': phase, ...(await result.future).toJson()});
        } finally {
          await sub.cancel();
          await output.disarm(video, r.ticket);
        }
        await snapshot();
        final native = playback.diagnostics['native'] as Map;
        expect((native['players'] as List).length, lessThanOrEqualTo(3));
        expect(native['audioOwnerPlayerId'], native['activePlayerId']);
      }

      final pager = find.byKey(const ValueKey('brighton-feed-pages'));
      Future<void> drag(int direction) async {
        final h = t.getSize(pager).height;
        final gesture = await t.startGesture(t.getCenter(pager));
        await gesture.moveBy(Offset(0, -direction * h * .25));
        await t.pump(const Duration(milliseconds: 16));
        await gesture.moveBy(Offset(0, -direction * h * .55));
        await gesture.up();
      }

      Future<void> pull() async {
        final pages = t.widget<PageView>(pager).controller!;
        await until(() => !pages.position.isScrollingNotifier.value);
        // RefreshIndicator keeps its completion animation after the HTTP
        // callback returns; another pull is accepted only after dismissal.
        await until(
          () => find.byType(RefreshProgressIndicator).evaluate().isEmpty,
        );
        await t.timedDragFrom(
          t.getTopLeft(pager) + const Offset(120, 100),
          Offset(0, math.min(600, t.getSize(pager).height - 130)),
          const Duration(milliseconds: 500),
        );
      }

      Future<void> open() async {
        await t.tap(find.byKey(const ValueKey('host-open')));
        await until(() => demoReady(t));
      }

      try {
        await t.pumpWidget(
          MaterialApp(
            navigatorObservers: [observer],
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  key: const ValueKey('host-open'),
                  onPressed: () {
                    opened++;
                    playback = Platform.isIOS
                        ? BrightonIOSFeedPlayback()
                        : BrightonAndroidFeedPlayback();
                    unawaited(
                      Navigator.of(context).push(
                        MaterialPageRoute<bool>(
                          builder: (_) => NativeFeedDemoPage(
                            samples: samples,
                            playback: playback,
                            snapshot: snapshot,
                            disableL3: () async {},
                            loadPage: fixture.load,
                            routeObserver: observer,
                          ),
                        ),
                      ),
                    );
                  },
                  child: const Text('Open videos'),
                ),
              ),
            ),
          ),
        );
        await open();
        await observe('initial');
        final feed = demoFeed(t)!;
        final coveredPlayer = player();
        final nav = t.state<NavigatorState>(find.byType(Navigator));
        unawaited(
          nav.push(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('Property details')),
            ),
          ),
        );
        await until(() => !playback.playingIntent);
        final pausedAt = (await coveredPlayer.position)!;
        await wait(500);
        expect(
          ((await coveredPlayer.position)! - pausedAt).inMilliseconds.abs(),
          lessThan(150),
        );
        final pausedProbe = request(
          feed.mediaBuilder(feed.currentItem!).source.key.digest,
          pausedAt,
        );
        expect(await output.arm(coveredPlayer, pausedProbe), true);
        await output.disarm(coveredPlayer, pausedProbe.ticket);
        report['pausedNativeArmPositiveControl'] = true;
        nav.pop();
        await t.pumpAndSettle();
        await until(
          () => find
              .byKey(const ValueKey('native-feed-play-toggle'))
              .evaluate()
              .isNotEmpty,
        );
        expect(playback.playingIntent, false);
        await t.tap(find.byKey(const ValueKey('native-feed-play-toggle')));
        await until(
          () =>
              playback.playingIntent &&
              playback.progress.value.position >=
                  pausedAt + const Duration(milliseconds: 500),
        );
        await observe('explicit_resume');

        for (var i = 0; i < 4; i++) {
          await drag(1);
          await wait(100);
        }
        await until(
          () => feed.index == 4 && demoReady(t) && feed.pageError != null,
        );
        final beforeAppend = player();
        await t.tap(find.text('下一页加载失败，点击重试'));
        await until(() => feed.items.length == 7 && !feed.loadingMore);
        expect(identical(beforeAppend, player()), true);
        await observe('page_retry_append');
        for (var i = 0; i < 2; i++) {
          await drag(1);
          await wait(100);
        }
        await until(() => feed.index == 6 && demoReady(t));
        final atTail = player();
        await drag(1);
        await until(() => feed.tailChecked && !feed.loadingMore);
        expect(identical(atTail, player()), true);
        await drag(1);
        await until(() => feed.items.length == 8 && !feed.loadingMore);
        final tailPages = t.widget<PageView>(pager).controller!;
        await until(() => !tailPages.position.isScrollingNotifier.value);
        report['tailAppendIndex'] = feed.index;
        // A response arriving during the continuing upward gesture can expose
        // the newly appended page before that gesture settles.
        expect(feed.index, isIn([6, 7]));
        if (feed.index == 6) {
          expect(identical(atTail, player()), true);
          await drag(1);
        }
        await until(() => feed.index == 7 && demoReady(t));
        expect(find.text('8 / 8'), findsOneWidget);
        await observe('tail_new_item');

        for (var i = 0; i < 7; i++) {
          await drag(-1);
          await wait(100);
        }
        for (var extra = 0; extra < 3 && feed.index > 0; extra++) {
          await drag(-1);
          await wait(150);
        }
        await until(() => feed.index == 0 && demoReady(t));
        await observe('reverse_burst');
        final reversePages = t.widget<PageView>(pager).controller!;
        await until(() => !reversePages.position.isScrollingNotifier.value);
        await t.pump();
        expect(
          t
              .widget<IconButton>(
                find.byKey(const ValueKey('native-feed-play-toggle')),
              )
              .onPressed,
          isNotNull,
        );
        await t.tap(find.byKey(const ValueKey('native-feed-play-toggle')));
        await until(() => !playback.playingIntent);
        final beforeRefresh = player();
        final beforeRefreshId = nativeId(beforeRefresh);
        final oldDigest = feed
            .mediaBuilder(feed.currentItem!)
            .source
            .key
            .digest;
        fixture.failRefresh = true;
        await pull();
        await until(() => feed.refreshError != null && !feed.refreshing);
        expect(feed.items.length, 8);
        expect(identical(beforeRefresh, player()), true);
        await pull();
        await until(
          () =>
              !feed.refreshing &&
              demoReady(t) &&
              feed.items.length == 5 &&
              feed.refreshError == null,
        );
        expect(playback.playingIntent, false);
        expect(
          await nativeArm(beforeRefreshId, request(oldDigest, Duration.zero)),
          false,
        );
        report['oldPlayerRejectedAfterRefresh'] = true;
        await t.tap(find.byKey(const ValueKey('native-feed-play-toggle')));
        await until(() => playback.playingIntent);
        await observe('refresh_new_player');

        fixture.holdPage = true;
        for (var i = 0; i < 2; i++) {
          await drag(1);
          await wait(100);
        }
        await until(
          () =>
              fixture.pageStarted.isCompleted &&
              feed.index == 2 &&
              demoReady(t),
        );
        final exitingPlayer = player();
        final exitingId = nativeId(exitingPlayer);
        final exitingDigest = feed
            .mediaBuilder(feed.currentItem!)
            .source
            .key
            .digest;
        await t.tap(find.byIcon(Icons.arrow_back));
        await until(
          () => find.byKey(const ValueKey('host-open')).evaluate().isNotEmpty,
        );
        await t.pumpAndSettle();
        expect(feed.closed, true);
        expect(fixture.cancellations, greaterThanOrEqualTo(1));
        expect(
          await nativeArm(exitingId, request(exitingDigest, Duration.zero)),
          false,
        );
        report['oldPlayerRejectedAfterExit'] = true;

        fixture.holdPage = false;
        await open();
        fixture.releasePage.complete();
        await wait(500);
        expect(demoFeed(t)!.items.length, 5);
        expect(demoFeed(t)!.index, 0);
        await observe('reopened_after_cancel');
        await t.tap(find.byIcon(Icons.arrow_back));
        await until(
          () => find.byKey(const ValueKey('host-open')).evaluate().isNotEmpty,
        );
        expect(opened, 2);
        expect(
          t.view.physicalSize.height,
          greaterThan(t.view.physicalSize.width),
        );
        report.addAll({
          'passed': true,
          'opened': opened,
          'metadataRequests': fixture.calls,
          'refreshCalls': fixture.refreshes,
          'pageCalls': fixture.pages,
          'tailCalls': fixture.tails,
          'cancelledMetadataRequests': fixture.cancellations,
          'portrait': true,
        });
      } catch (error) {
        report['failureType'] = error.runtimeType.toString();
        if (opened > 0) {
          report['playingIntentAtFailure'] = playback.playingIntent;
          try {
            await snapshot();
            report['failureDiagnostics'] = playback.diagnostics;
          } catch (_) {}
        }
        rethrow;
      } finally {
        final current = demoFeed(t);
        if (current != null) await current.close();
        await t.pumpWidget(const SizedBox());
        await fixture.close();
        report['metadataRequests'] = fixture.calls;
        report['closed'] = true;
        debugPrintSynchronously(
          'BRIGHTON_HOST_PAGE_JSON=${jsonEncode(report)}',
        );
      }
    },
  );
}
