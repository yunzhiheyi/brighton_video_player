import 'dart:async';

import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart'
    as backend;
import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_native_avfoundation/feed_session.dart';
import 'package:brighton_native_avfoundation/src/messages.g.dart' as wire;
import 'package:brighton_video_player/brighton_feed.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// The optional adapter deliberately pins and tests this upstream boundary.
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

const _feed = MethodChannel('brighton.dev/ios_feed');
const _range = MethodChannel('brighton.dev/ios_ranges');
BrightonIOSFeedEntry _entry(
  String id, {
  String scope = 'user',
  String? etag,
  int size = 1000000,
  int target = 0,
  String signature = 'private',
}) => BrightonIOSFeedEntry(
  source: MediaSource(
    key: ResourceKey(
      tenant: 'test',
      permissionScope: scope,
      contentId: id,
      assetVersion: 'v1',
    ),
    uri: Uri.parse('https://cdn.example/$id.mp4?signature=$signature'),
    expectedETag: etag ?? '"v1"',
    headers: const {'Authorization': 'private'},
  ),
  contentLength: size,
  target: Duration(milliseconds: target),
);

class _Harness {
  int limit = 2;
  int next = 0, sources = 0, rotation = 0;
  int? active;
  bool play = true, allowL3 = true;
  final digests = <String, String>{};
  final players = <int, String>{};
  final prepared = <int, Map<String, Object?>>{};
  final disposed = <int>[];
  final released = <String>[];
  final calls = <String>[];
  final startupHints = <bool>[];
  bool failRelease = false, wrongPrepare = false, wrongCommit = false;
  Completer<void>? createGate, takeGate, prepareGate;
  Completer<void>? committedReplyGate, nativeCommitted;
  Completer<void>? seekGate;
  final seeks = <int>[];
  bool holdActive = false;
  bool mayPrefetchData = true;
  final blockInitialization = <int>{};
  final blockedStreams = <int, StreamController<wire.PlatformVideoEvent>>{};
  Completer<Map<String, Object?>>? prefetchGate;
  Map<String, Object?> state() => {
    'generation': 1,
    'activePlayerId': active,
    'audioOwnerPlayerId': play ? active : null,
    'preparedSlots': [
      for (final e in prepared.entries)
        if (e.key != active)
          {'playerId': e.key, 'targetMs': e.value['targetMs'], 'ready': true},
    ],
    'preparedPlayerId': prepared.keys.lastOrNull,
    'preparedReady': prepared.isNotEmpty,
    'preparedTargetMs': prepared.values.lastOrNull?['targetMs'],
    'playingIntent': play,
    'foreground': true,
    'allowL3': allowL3,
    'mayPrefetchData': mayPrefetchData,
    'players': [
      for (final id in players.keys)
        {
          'playerId': id,
          'resourceDigest': digests[players[id]],
          'privateDebug': 'private',
        },
    ],
    'events': <Object?>[],
    'droppedEvents': 0,
    'privateDebug': 'private',
  };
  void install() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_range, (call) async {
      calls.add(call.method);
      final args = call.arguments as Map;
      if (call.method == 'register') {
        startupHints.add(args['selectedStartup'] == true);
        final uri =
            'brighton-ios-range://${(++sources).toRadixString(16).padLeft(48, '0')}/media.mp4';
        digests[uri] = args['resourceDigest'] as String;
        return uri;
      }
      if (call.method == 'release') {
        released.add(args['token'] as String);
      }
      if (call.method == 'prefetch') {
        if (prefetchGate != null) return prefetchGate!.future;
        return {'outcome': 'completed'};
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_feed, (call) async {
      calls.add(call.method);
      final args = (call.arguments as Map?) ?? {};
      if (call.method == 'open') {
        return {
          'feedToken': 'private-capability',
          'maxPlayers': limit = (args['maxPlayers'] as int?) ?? 2,
          'backend': 'ios_avfoundation',
          'output': 'texture',
        };
      }
      if (call.method == 'intent') {
        holdActive = args['holdActive'] == true;
        play = args['playing'] == true && args['suspended'] != true;
      }
      if (call.method == 'budget') {
        allowL3 = false;
      }
      if (call.method == 'dataWater') {
        return {'mayPrefetchData': mayPrefetchData};
      }
      if (call.method == 'snapshot' ||
          call.method == 'intent' ||
          call.method == 'budget' ||
          call.method == 'resume') {
        return state();
      }
      if (call.method == 'prepare') {
        final id = args['playerId'] as int;
        await prepareGate?.future;
        if (!players.containsKey(id)) return {'outcome': 'cancelled'};
        final deep = args['deep'] == true;
        final result = <String, Object?>{
          'outcome': 'ready',
          'generation': args['generation'],
          'playerId': id,
          'textureId': id + 100,
          'resourceDigest': wrongPrepare ? 'f' * 64 : digests[players[id]],
          'targetMs': args['targetMs'],
          'rate': 0,
          'muted': true,
          'level': deep ? 'l3_decoded_texture' : 'cold',
          if (deep)
            'ptsMs': args['targetMs']
          else
            'evidence': 'source_ready_not_output',
          'privateDebug': 'private',
        };
        prepared[id] = result;
        return result;
      }
      if (call.method == 'take') {
        await takeGate?.future;
        final id = args['playerId'] as int;
        if (!players.containsKey(id)) return {'outcome': 'cancelled'};
        if (args['oldPlayerId'] != active) {
          return {'outcome': 'unavailable', 'generation': args['generation']};
        }
        active = id;
        final delayed = committedReplyGate;
        if (delayed != null) {
          if (nativeCommitted?.isCompleted == false) {
            nativeCommitted!.complete();
          }
          await delayed.future;
        }
        return {
          ...prepared[id]!,
          'outcome': 'committed',
          'generation': args['generation'],
          'ptsMs': wrongCommit ? 999999 : args['targetMs'],
          'oldStopped': true,
          'evidence': prepared[id]!['level'] == 'cold'
              ? 'cold_texture_buffer_provided'
              : 'prepared_texture_buffer_provided',
          'capturedUptimeMs': 1.0,
          'providedUptimeMs': 2.0,
          'preparedPlayerId': prepared.keys.lastOrNull,
          'preparedReady': prepared.isNotEmpty,
          'preparedTargetMs': prepared.values.lastOrNull?['targetMs'],
          'playingIntent': play,
          'audioOwnerPlayerId': play ? id : null,
        };
      }
      return null;
    });
    VideoPlayerPlatform.instance = backend.AVFoundationVideoPlayer(
      pluginApi: _API(this),
      playerApiProvider: (id) => _PlayerAPI(this, id),
      videoEventStreamProvider: (id) {
        final pid = int.parse(id);
        if (blockInitialization.contains(pid)) {
          return (blockedStreams[pid] =
                  StreamController<wire.PlatformVideoEvent>.broadcast())
              .stream;
        }
        return Stream.value(
          wire.InitializationEvent(
            durationMilliseconds: 8000,
            width: 640,
            height: 360,
            rotationCorrection: rotation,
          ),
        );
      },
    );
  }
}

class _API extends wire.AVFoundationVideoPlayerApi {
  _API(this.owner);
  final _Harness owner;
  @override
  Future<void> initialize() async {}
  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}
  @override
  Future<wire.TexturePlayerIds> createForTextureView(
    wire.CreationOptions creationOptions,
  ) async {
    await owner.createGate?.future;
    final id = ++owner.next;
    owner.players[id] = creationOptions.uri;
    return wire.TexturePlayerIds(playerId: id, textureId: id + 100);
  }
}

class _PlayerAPI extends wire.VideoPlayerInstanceApi {
  _PlayerAPI(this.owner, this.id);
  final _Harness owner;
  final int id;
  @override
  Future<void> setLooping(bool looping) async {}
  @override
  Future<void> seekTo(int position) async {
    owner.seeks.add(position);
    await owner.seekGate?.future;
  }

  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setPlaybackSpeed(double speed) async {}
  @override
  Future<void> setPreventsDisplaySleepDuringVideoPlayback(
    bool preventsDisplaySleepDuringVideoPlayback,
  ) async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> dispose() async {
    if (owner.failRelease) throw StateError('release failure');
    owner.players.remove(id);
    owner.disposed.add(id);
    if (owner.active == id) owner.active = null;
  }
}

void main() {
  for (final expire in [false, true]) {
    test(
      'native-committed take with a delayed reply cannot poison the next selection, expire=$expire',
      () async {
        final h = _Harness()..install();
        final feed = await BrightonIOSFeedSession.open(maxPlayers: 3);
        await feed.activate(_entry('race-a'));
        final gate = h.committedReplyGate = Completer<void>();
        h.nativeCommitted = Completer<void>();
        final b = feed.activate(
          _entry('race-b'),
          holdPrevious: true,
          selectionTimeout: expire ? const Duration(milliseconds: 150) : null,
        );
        b.ignore();
        await h.nativeCommitted!.future;
        expect(h.active, 2);
        h.committedReplyGate = null;
        Future<Map<String, Object?>?>? next;
        if (expire) {
          await expectLater(b, throwsA(isA<FeedSupplyFailure>()));
          next = feed.activate(_entry('race-c'), holdPrevious: true);
        } else {
          next = feed.activate(_entry('race-c'), holdPrevious: true);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
        gate.complete();
        try {
          expect((await next)?['outcome'], 'committed');
          expect(h.active, 3);
          expect(feed.activeEntry?.source.key.contentId, 'race-c');
          expect(h.players.length, lessThanOrEqualTo(3));
        } finally {
          if (!expire) await b;
          await feed.close();
        }
      },
    );
  }

  for (final phase in ['initialize', 'prepare', 'take']) {
    test(
      'selection budget retires a stalled $phase before a new item owns output',
      () async {
        final h = _Harness()..install();
        final feed = await BrightonIOSFeedSession.open(maxPlayers: 3);
        await feed.activate(_entry('budget-a'));
        if (phase == 'initialize') h.blockInitialization.add(2);
        if (phase == 'prepare') h.prepareGate = Completer<void>();
        if (phase == 'take') h.takeGate = Completer<void>();
        final gate = h.prepareGate ?? h.takeGate;
        final watch = Stopwatch()..start();
        await expectLater(
          feed.activate(
            _entry('budget-b'),
            holdPrevious: true,
            selectionTimeout: const Duration(milliseconds: 150),
          ),
          throwsA(isA<FeedSupplyFailure>()),
        );
        expect(watch.elapsedMilliseconds, lessThan(1000));
        expect(h.disposed, contains(2));
        expect(h.released, hasLength(1));
        expect(feed.activeEntry!.source.key.contentId, 'budget-a');
        h.prepareGate = h.takeGate = null;
        expect(
          (await feed.activate(_entry('budget-c')))?['outcome'],
          'committed',
        );
        gate?.complete();
        await Future<void>.delayed(Duration.zero);
        expect(feed.activeEntry!.source.key.contentId, 'budget-c');
        expect(h.active, 3);
        expect(h.players.length, lessThanOrEqualTo(3));
        await feed.close();
        expect(h.players, isEmpty);
      },
    );
  }

  test(
    'startup read hint is limited to newly selected time-zero sources',
    () async {
      final h = _Harness()..install();
      final feed = await BrightonIOSFeedSession.open(maxPlayers: 3);
      try {
        await feed.activate(_entry('startup-selected'));
        await feed.warm(_entry('startup-neighbour'));
        await feed.activate(_entry('startup-seek', target: 1000));
        expect(h.startupHints, [true, false, false]);
      } finally {
        await feed.close();
      }
    },
  );

  test(
    'seek is clamped, keeps pause, and a newer selection cancels a pending seek',
    () async {
      final h = _Harness()..install();
      final feed = await BrightonIOSFeedSession.open(maxPlayers: 3);
      await feed.activate(_entry('seek-a'));
      await feed.setPlaying(false);
      expect(await feed.seek(const Duration(seconds: 99)), isTrue);
      expect(h.seeks.last, 7950);
      expect(feed.playingIntent, isFalse);
      h.seekGate = Completer<void>();
      final stale = feed.seek(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      await feed.activate(_entry('seek-b'), holdPrevious: true);
      expect(await stale, isFalse);
      expect(h.holdActive, isTrue);
      expect(feed.activeEntry!.source.key.contentId, 'seek-b');
      h.seekGate!.complete();
      await feed.close();
    },
  );

  test(
    'three slots retain both neighbours and reuse either prepared player',
    () async {
      final h = _Harness()..install();
      final feed = await BrightonIOSFeedSession.open(maxPlayers: 3);
      final a = _entry('three-a'), b = _entry('three-b'), c = _entry('three-c');
      await feed.activate(a);
      await feed.warm(b);
      await feed.warm(c);
      expect(h.players.length, 3);
      expect(h.sources, 3);
      expect((await feed.activate(b))!['path'], 'l3_reuse');
      expect(h.players.length, 3);
      await feed.warm(a);
      expect(
        h.sources,
        3,
        reason: 'previous player is re-prepared without another initialization',
      );
      expect((await feed.activate(c))!['path'], 'l3_reuse');
      expect(
        h.sources,
        3,
        reason: 'preparing A must not erase the independent C receipt',
      );
      await feed.setPlaying(false);
      expect(h.players.length, 1);
      await feed.close();
      expect(h.players, isEmpty);
    },
  );

  test(
    'warming the opposite neighbour preserves the prepared prediction',
    () async {
      final h = _Harness()..install();
      final feed = await BrightonIOSFeedSession.open(maxPlayers: 3);
      final previous = _entry('previous');
      final current = _entry('current');
      final predicted = _entry('predicted');
      final opposite = _entry('opposite');
      await feed.activate(previous);
      await feed.activate(current);
      await feed.warm(predicted);
      final predictedId = h.prepared.keys.last;
      expect(feed.isReady(predicted), true);
      await feed.warm(opposite);
      expect(h.players.length, 3);
      expect(feed.isReady(predicted), true);
      expect(feed.isReady(opposite), true);
      expect((await feed.activate(predicted))!['playerId'], predictedId);
      expect(feed.history.last['path'], 'l3_reuse');
      await feed.close();
    },
  );

  test(
    'three slot replacement obeys failed release and L2 reduction',
    () async {
      final h = _Harness()..install();
      final feed = await BrightonIOSFeedSession.open(maxPlayers: 3);
      await feed.activate(_entry('pool-a'));
      await feed.warm(_entry('pool-b'));
      await feed.warm(_entry('pool-c'));
      h.failRelease = true;
      await feed.warm(_entry('pool-d'));
      await expectLater(feed.activate(_entry('pool-d')), throwsStateError);
      expect(h.sources, 3);
      h.failRelease = false;
      await feed.close();
    },
  );

  test('three slots retire both neighbours when L3 is disabled', () async {
    final h = _Harness()..install();
    final feed = await BrightonIOSFeedSession.open(maxPlayers: 3);
    await feed.activate(_entry('reduce-a'));
    await feed.warm(_entry('reduce-b'));
    await feed.warm(_entry('reduce-c'));
    await feed.disableL3();
    expect(h.players.length, 1);
    expect(feed.allowL3, isFalse);
    await feed.close();
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  late _Harness native;
  setUp(() {
    native = _Harness()..install();
  });
  tearDown(() async {
    for (final stream in native.blockedStreams.values) {
      await stream.close();
    }
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_feed, null);
    messenger.setMockMethodCallHandler(_range, null);
  });

  Future<void> blocked(_Harness native) async {
    for (var i = 0; i < 100 && !native.blockedStreams.containsKey(2); i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(native.blockedStreams.containsKey(2), isTrue);
  }

  test(
    'latest selection cancels stalled initialization and coalesces passed items',
    () async {
      final feed = await BrightonIOSFeedSession.open();
      await feed.activate(_entry('a'));
      native.blockInitialization.add(2);
      final old = feed.warm(_entry('slow-b'));
      await blocked(native);
      final c = feed.activate(_entry('passed-c'));
      final d = feed.activate(_entry('passed-d'));
      final latest = feed.activate(_entry('final-e'));
      expect(feed.toJson()['pendingWorkCount'], 1);
      expect(await c, isNull);
      expect(await d, isNull);
      final result = await latest.timeout(const Duration(seconds: 1));
      await old;
      expect(result?['outcome'], 'committed');
      expect(result?['resourceDigest'], _entry('final-e').source.key.digest);
      expect(native.next, 3);
      expect(native.sources, 3);
      expect(native.disposed, contains(2));
      expect(
        feed.history.any((e) => e['type'] == 'initialization_cancelled'),
        isTrue,
      );
      expect(native.players.length, 1);
      await feed.close();
    },
  );
  test('prediction cannot revoke an initializing selected item', () async {
    final feed = await BrightonIOSFeedSession.open();
    await feed.activate(_entry('a'));
    native.blockInitialization.add(2);
    final selected = feed.activate(_entry('b'));
    await blocked(native);
    final calls = native.calls.length;
    await feed.warm(_entry('prediction'));
    expect(native.calls.length, calls);
    final latest = feed.activate(_entry('final'));
    expect(await selected, isNull);
    expect((await latest)?['outcome'], 'committed');
    expect(native.next, 3);
    await feed.close();
  });
  test(
    'pause and close cancel initialization without waiting for its ready event',
    () async {
      final feed = await BrightonIOSFeedSession.open();
      await feed.activate(_entry('a'));
      native.blockInitialization.add(2);
      final warming = feed.warm(_entry('blocked'));
      await blocked(native);
      await feed.setPlaying(false).timeout(const Duration(seconds: 1));
      await warming;
      expect(feed.playingIntent, isFalse);
      expect(native.play, isFalse);
      expect(native.players.length, 1);
      expect(native.disposed, contains(2));
      await feed.close();
      expect(native.players, isEmpty);
    },
  );
  test(
    'cancelled initialization release failure still blocks replacement IO',
    () async {
      final feed = await BrightonIOSFeedSession.open();
      await feed.activate(_entry('a'));
      native.blockInitialization.add(2);
      final warming = feed.warm(_entry('blocked'));
      await blocked(native);
      native.failRelease = true;
      await expectLater(feed.activate(_entry('replacement')), throwsStateError);
      await warming;
      expect(native.next, 2);
      expect(feed.playingIntent, isFalse);
      native.failRelease = false;
      await feed.close();
    },
  );
  test('latest selection cancels a stalled data-only prefetch', () async {
    final feed = await BrightonIOSFeedSession.open(allowL3: false);
    await feed.activate(_entry('a'));
    native.prefetchGate = Completer<Map<String, Object?>>();
    final warming = feed.warm(_entry('prefetch-b'));
    while (!native.calls.contains('prefetch')) {
      await Future<void>.delayed(Duration.zero);
    }
    final latest = feed.activate(_entry('c'));
    expect(
      (await latest.timeout(const Duration(seconds: 1)))?['outcome'],
      'committed',
    );
    await warming;
    native.prefetchGate!.complete({'outcome': 'cancelled'});
    await Future<void>.delayed(Duration.zero);
    expect(native.next, 2);
    expect(feed.activeEntry!.source.key, _entry('c').source.key);
    await feed.close();
  });
  test(
    'matching binds permission version length and target while allowing renewed URL',
    () {
      final a = _entry('a');
      expect(a.matches(_entry('a', signature: 'renewed')), isTrue);
      for (final mismatch in [
        _entry('b'),
        _entry('a', scope: 'other'),
        _entry('a', etag: '"v2"'),
        _entry('a', size: 999999),
        _entry('a', target: 2000),
      ]) {
        expect(a.matches(mismatch), isFalse);
      }
    },
  );
  test(
    'L3 takes existing player and texture without a new native initialization',
    () async {
      final feed = await BrightonIOSFeedSession.open();
      await feed.activate(_entry('a'));
      await feed.warm(_entry('b', target: 2000));
      final result = await feed.activate(
        _entry('b', target: 2000, signature: 'renewed'),
      );
      expect(result?['path'], 'l3_reuse');
      expect(result?['playerId'], 2);
      expect(result?['textureId'], 102);
      expect(native.next, 2);
      expect(native.disposed, [1]);
      await feed.snapshot();
      expect(feed.toJson().toString(), isNot(contains('private')));
      await feed.close();
      expect(native.released, hasLength(2));
    },
  );
  test(
    'native texture rotation survives initialization and retained Feed reuse',
    () async {
      native.rotation = 90;
      final feed = await BrightonIOSFeedSession.open();
      try {
        await feed.activate(_entry('portrait'));
        expect(feed.player!.value.rotationCorrection, 90);
        await feed.warm(_entry('next-portrait'));
        final result = await feed.activate(_entry('next-portrait'));
        expect(result?['path'], 'l3_reuse');
        expect(feed.player!.value.rotationCorrection, 90);
        final event = wire.InitializationEvent(
          durationMilliseconds: 8000,
          width: 360,
          height: 640,
          rotationCorrection: 90,
        );
        expect(wire.InitializationEvent.decode(event.encode()), event);
      } finally {
        await feed.close();
      }
    },
  );
  test(
    'cold or displayed preparation is never advertised as next decoded video',
    () async {
      final feed = await BrightonIOSFeedSession.open();
      native.takeGate = Completer<void>();
      final taking = feed.activate(_entry('a'));
      while (!native.calls.contains('take')) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(feed.standbyReady, isFalse);
      native.takeGate!.complete();
      await taking;
      expect(feed.standbyReady, isFalse);
      await feed.warm(_entry('b'));
      expect(feed.standbyReady, isTrue);
      await feed.close();
    },
  );
  test('wrong native resource cannot become a prepared standby', () async {
    final feed = await BrightonIOSFeedSession.open();
    await feed.activate(_entry('a'));
    native.wrongPrepare = true;
    await feed.warm(_entry('b'));
    expect(feed.standbyReady, isFalse);
    expect(native.players, hasLength(1));
    expect(feed.history.last['type'], 'warm_unavailable');
    await feed.close();
  });
  test(
    'wrong target in committed reply suspends audio and rejects success',
    () async {
      final feed = await BrightonIOSFeedSession.open();
      await feed.activate(_entry('a'));
      await feed.warm(_entry('b'));
      native.wrongCommit = true;
      await expectLater(feed.activate(_entry('b')), throwsStateError);
      expect(native.play, isFalse);
      await feed.close();
    },
  );
  test(
    'release failure blocks replacement creation and revokes playing intent',
    () async {
      final feed = await BrightonIOSFeedSession.open(allowL3: false);
      await feed.activate(_entry('a'));
      native.failRelease = true;
      await expectLater(feed.activate(_entry('b')), throwsStateError);
      expect(native.next, 1);
      expect(feed.player, isNull);
      expect(feed.displayedEntry, isNull);
      expect(native.play, isFalse);
      await expectLater(feed.activate(_entry('c')), throwsStateError);
      native.failRelease = false;
      await feed.close();
    },
  );
  test(
    'close waits for an in-flight creation and retires it without taking output',
    () async {
      final feed = await BrightonIOSFeedSession.open();
      native.createGate = Completer<void>();
      final warming = feed.warm(_entry('b'));
      while (!native.calls.contains('register')) {
        await Future<void>.delayed(Duration.zero);
      }
      var closed = false;
      final closing = feed.close().then((_) {
        closed = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      native.createGate!.complete();
      await warming;
      await closing;
      expect(native.calls, isNot(contains('take')));
      expect(native.players, isEmpty);
    },
  );
  test(
    'L2 policy keeps no standby player and does not relabel cold output as L3',
    () async {
      final feed = await BrightonIOSFeedSession.open(allowL3: false);
      await feed.activate(_entry('a'));
      await feed.warm(_entry('b'));
      expect(native.next, 1);
      expect(native.calls, contains('prefetch'));
      final result = await feed.activate(_entry('b'));
      expect(result?['path'], 'data_only_reprepare');
      expect(result?['level'], 'cold');
      expect(result?['evidence'], 'cold_texture_buffer_provided');
      await feed.close();
    },
  );
  test(
    'optional startup tail never holds initialized faststart output',
    () async {
      final feed = await BrightonIOSFeedSession.open(maxPlayers: 3);
      native.prefetchGate = Completer<Map<String, Object?>>();
      final result = await feed.activate(
        _entry('large-faststart', size: 4194321),
      );
      expect(result?['outcome'], 'committed');
      expect(
        native.calls.indexOf('prefetch'),
        lessThan(native.calls.indexOf('prepare')),
      );
      expect(native.calls, contains('cancel'));
      final probe = feed.history.singleWhere(
        (e) => e['type'] == 'startup_tail_started',
      );
      expect(probe['bytes'] as int, inInclusiveRange(1, 256 * 1024));
      native.prefetchGate!.complete({'outcome': 'cancelled'});
      await feed.close();
    },
  );
  test(
    'three slot prediction cancels optional tail before preparation',
    () async {
      final feed = await BrightonIOSFeedSession.open(maxPlayers: 3);
      await feed.activate(_entry('current'));
      native.prefetchGate = Completer<Map<String, Object?>>();
      final predicted = _entry('large-prediction', size: 4194321);
      await feed.warm(predicted);
      expect(feed.isReady(predicted), true);
      expect(feed.activeEntry!.source.key.contentId, 'current');
      expect(native.startupHints, [true, false]);
      expect(native.calls, contains('cancel'));
      final tail = feed.history.singleWhere(
        (e) => e['type'] == 'startup_tail_started',
      );
      expect(tail['bytes'] as int, inInclusiveRange(1, 256 * 1024));
      native.prefetchGate!.complete({'outcome': 'cancelled'});
      await feed.close();
    },
  );

  test('new selection releases a prediction with a pending tail', () async {
    final feed = await BrightonIOSFeedSession.open(maxPlayers: 3);
    await feed.activate(_entry('current'));
    native.prefetchGate = Completer<Map<String, Object?>>();
    native.blockInitialization.add(2);
    final predicted = _entry('slow-prediction', size: 5 * 1024 * 1024);
    final warming = feed.warm(predicted);
    while (!native.calls.contains('prefetch')) {
      await Future<void>.delayed(Duration.zero);
    }
    final selected = feed.activate(_entry('latest'));
    await warming;
    expect((await selected)?['outcome'], 'committed');
    expect(feed.activeEntry!.source.key.contentId, 'latest');
    expect(native.released, hasLength(1));
    expect(native.calls, contains('cancel'));
    native.prefetchGate!.complete({'outcome': 'cancelled'});
    await feed.close();
  });

  test(
    'latest choice releases the pending startup tail with its old lease',
    () async {
      final feed = await BrightonIOSFeedSession.open(maxPlayers: 3);
      native.prefetchGate = Completer<Map<String, Object?>>();
      native.blockInitialization.add(1);
      final old = feed.activate(_entry('large-slow', size: 5 * 1024 * 1024));
      while (native.next == 0) {
        await Future<void>.delayed(Duration.zero);
      }
      final latest = feed.activate(_entry('latest-small'));
      expect(await old, isNull);
      expect((await latest)?['outcome'], 'committed');
      expect(feed.activeEntry!.source.key.contentId, 'latest-small');
      expect(native.calls, contains('cancel'));
      expect(native.released, hasLength(1));
      native.prefetchGate!.complete({'outcome': 'cancelled'});
      await feed.close();
    },
  );
  test('snapshot rejects more than two native sessions', () async {
    final feed = await BrightonIOSFeedSession.open();
    native.players.addAll({1: '', 2: '', 3: ''});
    await expectLater(feed.snapshot(), throwsStateError);
    await feed.close();
  });
  test(
    'BrightonIOSFeedPlayback keeps identity when revisiting item after >8 selections',
    () async {
      final playback = BrightonIOSFeedPlayback();
      BrightonFeedMedia mediaFor(String id) {
        final entry = _entry(id);
        return BrightonFeedMedia(
          source: entry.source,
          contentLength: entry.contentLength,
        );
      }

      for (var i = 0; i < 9; i++) {
        expect(await playback.select('item-$i', mediaFor('video-$i')), isTrue);
      }
      expect(await playback.select('item-0', mediaFor('video-0')), isTrue);
      expect(playback.activeItemId, 'item-0');
      expect(playback.displayedItemId, 'item-0');
      expect(playback.progress.value.itemId, 'item-0');

      await playback.close();
      playback.dispose();
    },
  );
  test(
    'BrightonIOSFeedPlayback prefetchData uses dataWater instead of snapshot and cancels on low water',
    () async {
      final playback = BrightonIOSFeedPlayback();
      final activeEntry = _entry('active');
      expect(
        await playback.select(
          'active-id',
          BrightonFeedMedia(
            source: activeEntry.source,
            contentLength: activeEntry.contentLength,
          ),
        ),
        isTrue,
      );
      native.calls.clear();
      native.prefetchGate = Completer<Map<String, Object?>>();
      final targetEntry = _entry('prefetch-target');
      final prefetchFuture = playback.prefetchData(
        BrightonFeedMedia(
          source: targetEntry.source,
          contentLength: targetEntry.contentLength,
        ),
        Completer<void>().future,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(native.calls, contains('dataWater'));
      expect(native.calls, isNot(contains('snapshot')));

      native.mayPrefetchData = false;
      await Future<void>.delayed(const Duration(milliseconds: 260));
      expect(native.calls, contains('cancel'));
      native.prefetchGate!.complete({'outcome': 'cancelled'});
      expect(await prefetchFuture, isFalse);

      await playback.close();
      playback.dispose();
    },
  );
}
