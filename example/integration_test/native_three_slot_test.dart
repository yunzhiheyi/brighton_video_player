import 'feed_demo_probe.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:brighton_native_android/brighton_native_android.dart'
    as android;
import 'package:brighton_native_android/feed_session.dart';
import 'package:brighton_native_android/shared_cache.dart';
import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart'
    as ios;
import 'package:brighton_native_avfoundation/feed_session.dart';
import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_video_player_example/ios_feed_demo_page.dart';
import 'package:brighton_video_player_example/android_feed_demo_page.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

class _Entry {
  _Entry(this.source, this.length);
  final MediaSource source;
  final int length;
  BrightonIOSFeedEntry get i =>
      BrightonIOSFeedEntry(source: source, contentLength: length);
  BrightonAndroidFeedEntry get a =>
      BrightonAndroidFeedEntry(source: source, contentLength: length);
}

class _Feed {
  BrightonIOSFeedSession? i;
  BrightonAndroidFeedSession? a;
  Future<void> open() async {
    if (Platform.isIOS) {
      i = await BrightonIOSFeedSession.open(maxPlayers: 3);
    } else {
      a = await BrightonAndroidFeedSession.open(maxPlayers: 3);
    }
  }

  VideoPlayerController? get player => i?.player ?? a?.player;
  Widget get view => MaterialApp(
    theme: ThemeData.dark(),
    home: Scaffold(
      body: AnimatedBuilder(
        animation: i ?? a!,
        builder: (_, _) {
          final p = player;
          if (p == null || !p.value.isInitialized) return const SizedBox();
          return Platform.isIOS
              ? VideoPlayer(p)
              : BrightonAndroidFeedView(session: a!);
        },
      ),
    ),
  );
  Future<Map<String, Object?>?> activate(_Entry e) =>
      i?.activate(e.i) ?? a!.activate(e.a);
  Future<void> warm(_Entry e) => i?.warm(e.i) ?? a!.warm(e.a);
  Future<Map<String, Object?>> snapshot() => i?.snapshot() ?? a!.snapshot();
  Future<void> pause() => i?.setPlaying(false) ?? a!.setPlaying(false);
  Future<void> degrade() => i?.disableL3() ?? a!.disableL3();
  Future<void> close() => i?.close() ?? a!.close();
  Map<String, Object?> get diagnostics => i?.toJson() ?? a!.toJson();
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final samples = decodeVideoSamples(
    const String.fromEnvironment('VIDEO_SAMPLES'),
  );
  final run =
      '${Platform.operatingSystem}-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';
  String tag(String id) => '$run-$id';
  final rows = <Map<String, Object?>>[];
  final report = <String, Object?>{
    'schema': 1,
    'platform': Platform.operatingSystem,
    'scenario': 'three_slots_and_supply_recovery',
    'planned': Platform.isAndroid ? 9 : 8,
    'rows': rows,
    'visibleFrameAcceptance': 'not_evaluated',
    'physicalDeviceAcceptance': false,
  };
  void save() =>
      debugPrintSynchronously('BRIGHTON_THREE_SLOT_JSON=${jsonEncode(report)}');
  _Entry entry(String id, {String mode = ''}) {
    final sample = samples.first;
    final url = Uri.parse(sample.url).replace(
      queryParameters: {'tag': tag(id), if (mode.isNotEmpty) 'mode': mode},
    );
    return _Entry(
      MediaSource(
        key: ResourceKey(
          tenant: 'batch14',
          permissionScope: 'fixtures',
          contentId: tag(id),
          assetVersion: 'v1',
        ),
        uri: url,
        expectedETag: sample.etag,
      ),
      sample.contentLength!,
    );
  }

  Future<Map<String, dynamic>> counts() async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(
        Uri.parse(samples.first.url).resolve('/_stats'),
      );
      return jsonDecode(
            await (await request.close()).transform(utf8.decoder).join(),
          )
          as Map<String, dynamic>;
    } finally {
      client.close(force: true);
    }
  }

  setUpAll(() async {
    if (Platform.isIOS) ios.AVFoundationVideoPlayer.registerWith();
    if (Platform.isAndroid) android.AndroidVideoPlayer.registerWith();
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  });
  Future<void> tick(WidgetTester tester, [int ms = 30]) async {
    await tester.pump(Duration(milliseconds: ms));
    await Future<void>.delayed(Duration(milliseconds: ms));
  }

  Future<T> settle<T>(WidgetTester tester, Future<T> pending) async {
    var done = false;
    pending.then<void>(
      (_) {
        done = true;
      },
      onError: (Object _, StackTrace _) {
        done = true;
      },
    );
    final clock = Stopwatch()..start();
    while (!done && clock.elapsedMilliseconds < 20000) {
      await tick(tester);
    }
    expect(done, isTrue, reason: 'native work did not settle');
    return pending;
  }

  void safety(Map<String, Object?> state) {
    expect(state['maxPlayers'], 3);
    final players = (state['players'] as List).cast<Map>();
    expect(players.length, lessThanOrEqualTo(3));
    for (final p in players.where(
      (p) => p['playerId'] != state['activePlayerId'],
    )) {
      expect(
        Platform.isIOS ? p['muted'] : p['volume'],
        Platform.isIOS ? true : 0,
      );
      expect(
        Platform.isIOS ? p['rate'] : p['playWhenReady'],
        Platform.isIOS ? 0 : false,
      );
    }
  }

  testWidgets(
    'three native slots keep independent neighbours and reuse previous decoder',
    (tester) async {
      final row = <String, Object?>{'case': 'pool', 'passed': false};
      rows.add(row);
      final feed = _Feed();
      await feed.open();
      await tester.pumpWidget(feed.view);
      try {
        final a = entry('pool-a'), b = entry('pool-b'), c = entry('pool-c');
        final first = await settle(tester, feed.activate(a));
        expect(first!['outcome'], 'committed');
        await settle(tester, feed.warm(b));
        final bState = await feed.snapshot();
        final bId = ((bState['players'] as List).cast<Map>().singleWhere(
          (p) => p['resourceDigest'] == b.source.key.digest,
        ))['playerId'];
        await settle(tester, feed.warm(c));
        final both = await feed.snapshot();
        row['bothNeighbours'] = both;
        safety(both);
        expect((both['players'] as List).length, 3);
        expect(
          (both['preparedSlots'] as List)
              .where((p) => (p as Map)['ready'] == true)
              .length,
          2,
        );
        final next = await settle(tester, feed.activate(b));
        expect(next!['path'], 'l3_reuse');
        expect(next['playerId'], bId);
        await settle(tester, feed.warm(a));
        final reverseReady = await feed.snapshot();
        row['reverseReady'] = reverseReady;
        safety(reverseReady);
        final other = await settle(tester, feed.activate(c));
        expect(other!['path'], 'l3_reuse');
        final reverse = await settle(tester, feed.activate(a));
        expect(reverse!['path'], 'l3_reuse');
        expect(reverse['playerId'], first['playerId']);
        final reused = await feed.snapshot();
        safety(reused);
        expect(
          (reused['events'] as List)
              .where((e) => (e as Map)['type'] == 'enrolled')
              .length,
          3,
        );
        await settle(tester, feed.warm(entry('pool-d')));
        final replaced = await feed.snapshot();
        safety(replaced);
        await feed.degrade();
        final reduced = await feed.snapshot();
        safety(reduced);
        expect((reduced['players'] as List).length, 1);
        row.addAll({
          'states': [both, reverseReady, reused, replaced, reduced],
          'receipts': [first, next, other, reverse],
          'passed': true,
        });
      } finally {
        row['diagnostics'] = feed.diagnostics;
        await feed.close();
        await tester.pumpWidget(const SizedBox());
        save();
      }
    },
  );

  testWidgets('completed fragments survive cancellation of a larger fetch', (
    tester,
  ) async {
    final row = <String, Object?>{
      'case': 'fragment_retention',
      'passed': false,
    };
    rows.add(row);
    final e = entry('fragment-retention', mode: 'burst_stall');
    BrightonIOSRangeLease? i;
    BrightonNativeCacheLease? a;
    final feed = _Feed();
    await feed.open();
    await tester.pumpWidget(feed.view);
    Future<Map<String, Object?>> stats() async =>
        i != null ? (await i.stats()).toJson() : (await a!.stats()).toJson();
    try {
      if (Platform.isIOS) {
        i = await BrightonIOSRangeCache().register(
          e.source,
          contentLength: e.length,
        );
      } else {
        a = await BrightonAndroidSharedCache().register(
          e.source,
          contentLength: e.length,
        );
      }
      expect((await settle(tester, feed.activate(e)))!['outcome'], 'committed');
      await feed.close();
      final before = (await counts())[tag('fragment-retention')];
      expect(
        (await stats())['cachedBytes'] as int,
        greaterThanOrEqualTo(65536),
      );
      await (i?.prefetch(length: 65536).done ??
          a!.prefetch(length: 65536).done);
      final after = (await counts())[tag('fragment-retention')];
      expect(
        after,
        before,
        reason:
            'complete fragments must be reused without downloading their prefix again',
      );
      row.addAll({
        'requestsBefore': before,
        'requestsAfter': after,
        'stats': await stats(),
        'passed': true,
      });
    } finally {
      await feed.close();
      await i?.release();
      await a?.release();
      await tester.pumpWidget(const SizedBox());
      save();
    }
  });

  for (final supersede in [false, true]) {
    testWidgets(
      'selected page recovery ${supersede ? 'yields to a new swipe' : 'reopens once'}',
      (tester) async {
        final row = <String, Object?>{
          'case': supersede ? 'recovery_superseded' : 'selected_recovery',
          'passed': false,
        };
        rows.add(row);
        final bad = entry(
          'ui-${supersede ? 'supersede' : 'retry'}',
          mode: 'status_three',
        );
        final good = entry('ui-good-${supersede ? 'supersede' : 'retry'}');
        VideoSample sample(_Entry e, String id) => VideoSample(
          id: id,
          title: id,
          url: e.source.uri.toString(),
          etag: e.source.expectedETag,
          contentLength: e.length,
        );
        final pageSamples = [
          sample(bad, tag('ui-bad-$supersede')),
          sample(good, tag('ui-good-$supersede')),
        ];
        bool? released;
        Future<void> until(bool Function() ready) async {
          final clock = Stopwatch()..start();
          while (!ready() && clock.elapsedMilliseconds < 20000) {
            await tick(tester);
          }
          expect(ready(), true);
        }

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(),
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () async {
                    released = await Navigator.of(context).push<bool>(
                      MaterialPageRoute(
                        builder: (_) => Platform.isIOS
                            ? IOSFeedDemoPage(samples: pageSamples)
                            : AndroidFeedDemoPage(samples: pageSamples),
                      ),
                    );
                  },
                  child: const Text('Open recovery'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open recovery'));
        await tester.pump();
        try {
          var target = 0;
          if (supersede) {
            await until(
              () => (demoFeed(tester)?.selectedRecoveryAttempts == 1),
            );
            final pager = find.byKey(const ValueKey('brighton-feed-pages'));
            await tester.drag(
              pager,
              Offset(0, -tester.getSize(pager).height * .8),
            );
            await tester.pump();
            target = 1;
          }
          await until(
            () =>
                find
                    .byKey(ValueKey('brighton-feed-video-$target'))
                    .evaluate()
                    .isNotEmpty &&
                demoReady(tester),
          );
          await Clipboard.setData(const ClipboardData(text: ''));
          await tester.tap(find.byTooltip('复制接管记录'));
          Map<String, dynamic>? diagnostics;
          final copied = Stopwatch()..start();
          while (diagnostics == null && copied.elapsedMilliseconds < 2000) {
            await tick(tester, 40);
            final data = await Clipboard.getData(Clipboard.kTextPlain);
            if (data?.text?.isNotEmpty == true) {
              diagnostics = jsonDecode(data!.text!) as Map<String, dynamic>;
            }
          }
          expect(diagnostics, isNotNull);
          expect(diagnostics!['selectedRecoveryAttempts'], supersede ? 0 : 1);
          final id = supersede ? 'ui-supersede' : 'ui-retry';
          final requested = (await counts())[tag(id)];
          expect(requested, supersede ? 3 : 4);
          await tick(tester, 400);
          expect((await counts())[tag(id)], requested);
          row.addAll({
            'requests': requested,
            'diagnostics': diagnostics,
            'finalIndex': target,
            'passed': true,
          });
        } finally {
          if (find.byIcon(Icons.arrow_back).evaluate().isNotEmpty) {
            await tester.tap(find.byIcon(Icons.arrow_back));
            await until(() => released == true);
          }
          await tester.pumpWidget(const SizedBox());
          save();
        }
      },
    );
  }

  if (Platform.isAndroid) {
    testWidgets('cold target stays parked through a late Flutter attachment', (
      tester,
    ) async {
      final row = <String, Object?>{'case': 'cold_hold', 'passed': false};
      rows.add(row);
      final feed = _Feed();
      await feed.open();
      await tester.pumpWidget(const SizedBox());
      try {
        final pending = feed.activate(entry('cold-hold'));
        pending.ignore();
        Map<String, Object?> state = await feed.snapshot();
        final clock = Stopwatch()..start();
        while (state['pendingPlayerId'] == null &&
            clock.elapsedMilliseconds < 5000) {
          await tick(tester);
          state = await feed.snapshot();
        }
        expect(state['pendingPlayerId'], isNotNull);
        final held = Stopwatch()..start();
        while (held.elapsedMilliseconds < 600) {
          await tick(tester);
        }
        final before = await feed.snapshot();
        safety(before);
        final candidate = (before['players'] as List).cast<Map>().single;
        expect(candidate['positionMs'] as num, lessThanOrEqualTo(200));
        expect(candidate['playWhenReady'], false);
        expect(before['audioOwnerPlayerId'], isNull);
        await tester.pumpWidget(feed.view);
        final receipt = await settle(tester, pending);
        expect(receipt!['outcome'], 'committed');
        expect(receipt['level'], 'cold');
        row.addAll({
          'holdMs': held.elapsedMilliseconds,
          'before': before,
          'receipt': receipt,
          'passed': true,
        });
      } finally {
        await feed.close();
        await tester.pumpWidget(const SizedBox());
        save();
      }
    });
  }

  for (final mode in ['truncate_once', 'status_once', 'wrong_etag']) {
    testWidgets('validated supply $mode', (tester) async {
      final row = <String, Object?>{'case': mode, 'passed': false};
      rows.add(row);
      final feed = _Feed();
      await feed.open();
      await tester.pumpWidget(feed.view);
      final id = 'supply-$mode';
      final requestTag = tag(id);
      row['requestTag'] = requestTag;
      try {
        if (mode == 'wrong_etag') {
          Object? rejected;
          try {
            await settle(tester, feed.activate(entry(id, mode: mode)));
          } catch (error) {
            rejected = error;
          }
          expect(rejected, isNotNull);
          expect(feed.player, isNull);
          expect(
            (await counts())[requestTag],
            1,
            reason: 'identity failures must never retry',
          );
        } else {
          final result = await settle(
            tester,
            feed.activate(entry(id, mode: mode)),
          );
          expect(result!['outcome'], 'committed');
          final start = (await feed.player!.position)!.inMilliseconds;
          var end = start;
          final clock = Stopwatch()..start();
          while (end - start < 500 && clock.elapsedMilliseconds < 5000) {
            await tick(tester);
            end = (await feed.player!.position)!.inMilliseconds;
          }
          expect(end - start, greaterThanOrEqualTo(500));
          expect((await counts())[requestTag] as int, greaterThanOrEqualTo(2));
          row.addAll({'receipt': result, 'nativeAdvanceMs': end - start});
        }
        final state = await feed.snapshot();
        safety(state);
        row.addAll({
          'state': state,
          'requests': (await counts())[requestTag],
          'passed': true,
        });
      } finally {
        row['diagnostics'] = feed.diagnostics;
        await feed.close();
        await tester.pumpWidget(const SizedBox());
        save();
      }
    });
  }

  testWidgets('pause cancels transport retry without a late audio grant', (
    tester,
  ) async {
    final row = <String, Object?>{'case': 'cancel_retry', 'passed': false};
    rows.add(row);
    final feed = _Feed();
    await feed.open();
    await tester.pumpWidget(feed.view);
    try {
      await settle(tester, feed.activate(entry('cancel-active')));
      final pending = feed.activate(
        entry('cancel-retry', mode: 'status_always'),
      );
      pending.ignore();
      final clock = Stopwatch()..start();
      while (((await counts())[tag('cancel-retry')] as int? ?? 0) == 0 &&
          clock.elapsedMilliseconds < 5000) {
        await tick(tester, 10);
      }
      expect(
        (await counts())[tag('cancel-retry')] as int,
        greaterThanOrEqualTo(1),
      );
      await settle(tester, feed.pause());
      await settle(tester, pending);
      await tick(tester, 400);
      final before = (await counts())[tag('cancel-retry')];
      final state = await feed.snapshot();
      safety(state);
      expect(state['playingIntent'], false);
      expect(state['audioOwnerPlayerId'], isNull);
      await tick(tester, 400);
      expect((await counts())[tag('cancel-retry')], before);
      row.addAll({
        'state': state,
        'requestsAfterCancellation': before,
        'passed': true,
      });
    } finally {
      await feed.close();
      await tester.pumpWidget(const SizedBox());
      save();
    }
  });
}
