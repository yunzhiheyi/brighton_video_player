import 'dart:async';

import 'package:brighton_native_android/brighton_native_android.dart'
    as backend;
import 'package:brighton_native_android/feed_playback.dart';
import 'package:brighton_native_android/feed_session.dart';
import 'package:brighton_native_android/src/messages.g.dart' as wire;
import 'package:brighton_video_player/brighton_feed.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';
// The optional adapter deliberately pins and tests this upstream boundary.
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

const _feed = MethodChannel('brighton.dev/android_feed');
const _range = MethodChannel('brighton.dev/android_shared_cache');
BrightonAndroidFeedEntry _entry(
  String id, {
  String scope = 'user',
  String? etag,
  int size = 1000000,
  int target = 0,
  String signature = 'private',
}) => BrightonAndroidFeedEntry(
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

Map<String, Object?> evidence(int target) => {
  'surfaceGeneration': 1,
  'outputEpoch': 1,
  'surfaceAvailable': true,
  'metadata': {
    'evidence': 'video_frame_about_to_render',
    'ptsMs': target,
    'nativeUptimeMs': 1,
    'surfaceGeneration': 1,
    'outputEpoch': 1,
    'privateDebug': 'private',
  },
  'renderer': {
    'evidence': 'rendered_first_frame',
    'nativeUptimeMs': 2,
    'surfaceGeneration': 1,
    'outputEpoch': 1,
  },
};

class _Harness {
  int limit = 2;
  int next = 0, sources = 0, generation = 0, controlRevision = 0;
  int? active;
  bool play = true, allowL3 = true;
  final digests = <String, String>{};
  final players = <int, String>{};
  final prepared = <int, Map<String, Object?>>{};
  final disposed = <int>[];
  final released = <String>[];
  final calls = <String>[];
  bool failRelease = false, wrongPrepare = false, wrongCommit = false;
  Completer<void>? createGate, takeGate, prepareGate, committedReplyGate;
  Completer<void>? seekGate;
  final seeks = <int>[];
  bool holdActive = false;
  final blockInitialization = <int>{};
  final blockedStreams = <int, StreamController<wire.PlatformVideoEvent>>{};
  final liveStreams = <int, StreamController<wire.PlatformVideoEvent>>{};
  final bufferPositionCalls = <int, int>{};
  bool keepEventStreamsOpen = false;
  Completer<Map<String, Object?>>? prefetchGate;
  bool rendererHasPTS = false;
  int? lastIntentRevision;
  Map<String, Object?> state() => {
    'generation': generation,
    'controlRevision': controlRevision,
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
    'focusHeld': play && active != null,
    'playingIntent': play,
    'foreground': true,
    'allowL3': allowL3,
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
        final uri =
            'brighton-cache://${(++sources).toRadixString(16).padLeft(48, '0')}';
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
          'backend': 'android_media3',
          'output': 'surface_texture',
        };
      }
      if (call.method != 'snapshot' &&
          call.method != 'close' &&
          (args['controlRevision'] ?? 0) != controlRevision) {
        return {...state(), 'outcome': 'stale_control'};
      }
      if (args['generation'] is int) generation = args['generation'] as int;
      if (call.method == 'intent') {
        holdActive = args['holdActive'] == true;
        lastIntentRevision = args['controlRevision'] as int?;
        play = args['playing'] == true && args['suspended'] != true;
      }
      if (call.method == 'budget') {
        allowL3 = false;
      }
      if (call.method == 'snapshot' ||
          call.method == 'intent' ||
          call.method == 'budget' ||
          call.method == 'resume') {
        return state();
      }
      if (call.method == 'prepare') {
        await prepareGate?.future;
        final id = args['playerId'] as int;
        if (!players.containsKey(id)) return {'outcome': 'cancelled'};
        final deep = args['deep'] == true;
        final result = <String, Object?>{
          'outcome': 'ready',
          'generation': args['generation'],
          'playerId': id,
          'textureId': id + 100,
          'resourceDigest': wrongPrepare ? 'f' * 64 : digests[players[id]],
          'targetMs': args['targetMs'],
          'playWhenReady': false,
          'volume': 0,
          'level': deep ? 'l3_renderer_surface' : 'cold',
          ...evidence(args['targetMs'] as int),
          'privateDebug': 'private',
        };
        if (rendererHasPTS) {
          (result['renderer'] as Map)['ptsMs'] = args['targetMs'];
        }
        prepared[id] = result;
        return result;
      }
      if (call.method == 'take') {
        final id = args['playerId'] as int;
        await takeGate?.future;
        if (!players.containsKey(id)) return {'outcome': 'cancelled'};
        if (args['oldPlayerId'] != active) return {'outcome': 'unavailable'};
        active = id;
        await committedReplyGate?.future;
        return {
          ...prepared[id]!,
          'outcome': 'committed',
          'generation': args['generation'],
          ...evidence(wrongCommit ? 999999 : args['targetMs'] as int),
          'oldStopped': true,
          'evidence': 'renderer_surface_and_flutter_attachment',
          'attachment': {
            'evidence': 'flutter_texture_attachment_ack',
            'generation': args['generation'],
            'surfaceGeneration': 1,
            'textureId': id + 100,
            'nativeUptimeMs': 3,
          },
          'playingIntent': play,
          'audioOwnerPlayerId': play ? id : null,
          'focusHeld': play,
        };
      }
      return null;
    });
    VideoPlayerPlatform.instance = backend.AndroidVideoPlayer(
      pluginApi: _API(this),
      playerApiProvider: (id) => _PlayerAPI(this, id),
      videoEventStreamProvider: (id) {
        final pid = int.parse(id);
        if (blockInitialization.contains(pid)) {
          return (blockedStreams[pid] =
                  StreamController<wire.PlatformVideoEvent>.broadcast())
              .stream;
        }
        if (keepEventStreamsOpen) {
          final controller =
              StreamController<wire.PlatformVideoEvent>.broadcast(
                onListen: () {
                  liveStreams[pid]!.add(
                    wire.InitializationEvent(
                      duration: 8000,
                      width: 640,
                      height: 360,
                      rotationCorrection: 0,
                    ),
                  );
                },
              );
          liveStreams[pid] = controller;
          return controller.stream;
        }
        return Stream.value(
          wire.InitializationEvent(
            duration: 8000,
            width: 640,
            height: 360,
            rotationCorrection: 0,
          ),
        );
      },
    );
  }
}

class _API extends wire.AndroidVideoPlayerApi {
  _API(this.owner);
  final _Harness owner;
  @override
  Future<void> initialize() async {}
  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}
  @override
  Future<void> dispose(int playerId) async {
    if (owner.failRelease) throw StateError('release failure');
    owner.players.remove(playerId);
    owner.disposed.add(playerId);
    if (owner.active == playerId) owner.active = null;
  }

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
  Future<void> pause() async {}
  @override
  Future<int> getCurrentPosition() async => 0;
  @override
  Future<int> getBufferedPosition() async {
    owner.bufferPositionCalls[id] = (owner.bufferPositionCalls[id] ?? 0) + 1;
    return 0;
  }
}

void main() {
  for (final phase in ['initialize', 'prepare', 'take']) {
    test(
      'selection budget retires a stalled $phase before a new item owns output',
      () async {
        final h = _Harness()..install();
        final feed = await BrightonAndroidFeedSession.open(maxPlayers: 3);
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
    'expired take reconciles a native commit before the next handoff',
    () async {
      final h = _Harness()..install();
      final feed = await BrightonAndroidFeedSession.open(maxPlayers: 3);
      await feed.activate(_entry('a'));
      final reply = h.committedReplyGate = Completer<void>();
      await expectLater(
        feed.activate(
          _entry('b'),
          holdPrevious: true,
          selectionTimeout: const Duration(milliseconds: 150),
        ),
        throwsA(isA<FeedSupplyFailure>()),
      );
      expect(h.disposed, contains(2));
      expect(h.active, isNull);
      expect(feed.activeEntry, isNull);
      h.committedReplyGate = null;
      expect((await feed.activate(_entry('c')))?['outcome'], 'committed');
      reply.complete();
      await Future<void>.delayed(Duration.zero);
      expect(feed.activeEntry!.source.key.contentId, 'c');
      expect(h.active, 3);
      await feed.close();
    },
  );

  test(
    'adapter exposes the shared budget after first selection and enforces selectWithin',
    () async {
      final h = _Harness()..install();
      final playback = BrightonAndroidFeedPlayback();
      BrightonFeedMedia media(String id) {
        final entry = _entry(id);
        return BrightonFeedMedia(
          source: entry.source,
          contentLength: entry.contentLength,
        );
      }

      expect(playback.selectionTimeout, isNull);
      expect(await playback.select('a', media('a')), isTrue);
      expect(playback.selectionTimeout, const Duration(seconds: 16));
      h.blockInitialization.add(2);
      await expectLater(
        playback.selectWithin(
          'b',
          media('b'),
          const Duration(milliseconds: 150),
        ),
        throwsA(isA<FeedSupplyFailure>()),
      );
      expect(h.disposed, contains(2));
      expect(playback.activeItemId, 'a');
      expect(
        await playback.selectWithin(
          'c',
          media('c'),
          const Duration(seconds: 1),
        ),
        isTrue,
      );
      await playback.close();
      playback.dispose();
    },
  );

  test(
    'queue wait consumes the selection budget without skipping old cleanup',
    () async {
      final h = _Harness()..install();
      final feed = await BrightonAndroidFeedSession.open(maxPlayers: 3);
      await feed.activate(_entry('a'));
      final gate = h.createGate = Completer<void>();
      final old = feed.activate(_entry('blocked'));
      // Registration precedes the gated native create call.
      while (h.sources < 2) {
        await Future<void>.delayed(Duration.zero);
      }
      await Future<void>.delayed(Duration.zero);
      final expired = feed.activate(
        _entry('queued'),
        selectionTimeout: const Duration(milliseconds: 50),
      );
      final failure = expectLater(expired, throwsA(isA<FeedSupplyFailure>()));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      // The old create must finish and be disposed before the expired item exits.
      h.createGate = null;
      gate.complete();
      await old;
      await failure;
      expect(h.sources, 2);
      expect(h.disposed, contains(2));
      expect(h.released, hasLength(1));
      expect((await feed.activate(_entry('next')))?['outcome'], 'committed');
      await feed.close();
    },
  );

  test(
    'seek is clamped, keeps pause, and a newer selection cancels a pending seek',
    () async {
      final h = _Harness()..install();
      final feed = await BrightonAndroidFeedSession.open(maxPlayers: 3);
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
      final feed = await BrightonAndroidFeedSession.open(maxPlayers: 3);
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
    'three-slot warm preserves the primary standby and evicts the stale reserve',
    () async {
      final h = _Harness()..install();
      final feed = await BrightonAndroidFeedSession.open(maxPlayers: 3);
      final a = _entry('evict-a'),
          b = _entry('evict-b'),
          c = _entry('evict-c'),
          d = _entry('evict-d');
      await feed.activate(a);
      await feed.activate(b);
      await feed.warm(c);
      await feed.warm(d);
      expect(feed.isReady(c), isTrue);
      expect(feed.isReady(d), isTrue);
      expect(feed.isReady(a), isFalse);
      expect(h.players.length, 3);
      await feed.close();
      expect(h.players, isEmpty);
    },
  );

  test(
    'three slot replacement obeys failed release and L2 reduction',
    () async {
      final h = _Harness()..install();
      final feed = await BrightonAndroidFeedSession.open(maxPlayers: 3);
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
    final feed = await BrightonAndroidFeedSession.open(maxPlayers: 3);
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
    for (final stream in native.liveStreams.values) {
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
      final feed = await BrightonAndroidFeedSession.open();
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
    final feed = await BrightonAndroidFeedSession.open();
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
      final feed = await BrightonAndroidFeedSession.open();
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
      final feed = await BrightonAndroidFeedSession.open();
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
    final feed = await BrightonAndroidFeedSession.open(allowL3: false);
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
      final feed = await BrightonAndroidFeedSession.open();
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
  test('wrong native resource cannot become a prepared standby', () async {
    final feed = await BrightonAndroidFeedSession.open();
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
      final feed = await BrightonAndroidFeedSession.open();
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
      final feed = await BrightonAndroidFeedSession.open(allowL3: false);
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
      final feed = await BrightonAndroidFeedSession.open();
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
      final feed = await BrightonAndroidFeedSession.open(allowL3: false);
      await feed.activate(_entry('a'));
      await feed.warm(_entry('b'));
      expect(native.next, 1);
      expect(native.calls, contains('prefetch'));
      final result = await feed.activate(_entry('b'));
      expect(result?['path'], 'data_only_reprepare');
      expect(result?['level'], 'cold');
      expect(result?['evidence'], 'renderer_surface_and_flutter_attachment');
      await feed.close();
    },
  );
  test('cold preparation never advertises the next slot as L3 ready', () async {
    final feed = await BrightonAndroidFeedSession.open();
    native.takeGate = Completer<void>();
    final taking = feed.activate(_entry('a'));
    while (!native.calls.contains('take')) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(feed.standbyReady, isFalse);
    native.takeGate!.complete();
    await taking;
    await feed.close();
  });
  test('renderer receipt carrying borrowed PTS cannot qualify as L3', () async {
    final feed = await BrightonAndroidFeedSession.open();
    await feed.activate(_entry('a'));
    native.rendererHasPTS = true;
    await feed.warm(_entry('b'));
    expect(feed.standbyReady, isFalse);
    expect(native.players, hasLength(1));
    await feed.close();
  });
  test(
    'native focus revocation updates intent retires standby and sends the new control revision',
    () async {
      final feed = await BrightonAndroidFeedSession.open();
      await feed.activate(_entry('a'));
      await feed.warm(_entry('b'));
      native.controlRevision = 1;
      native.play = false;
      final delivered = Completer<void>();
      // Exercise an inbound native MethodChannel event, not an outbound mock.
      // ignore: deprecated_member_use
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            _feed.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('stateChanged', {
                'feedToken': 'private-capability',
                'state': native.state(),
              }),
            ),
            (_) => delivered.complete(),
          );
      await delivered.future;
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(feed.playingIntent, isFalse);
      expect(feed.standbyReady, isFalse);
      await feed.setPlaying(true);
      expect(native.lastIntentRevision, 1);
      expect(feed.playingIntent, isTrue);
      await feed.close();
    },
  );
  test(
    'a missed native revocation cancels queued old intent instead of retrying playback',
    () async {
      final feed = await BrightonAndroidFeedSession.open();
      await feed.activate(_entry('a'));
      native.controlRevision = 1;
      native.play = false;
      expect(await feed.activate(_entry('b')), isNull);
      expect(native.next, 1);
      expect(feed.playingIntent, isFalse);
      await feed.setPlaying(true);
      expect(native.lastIntentRevision, 1);
      await feed.close();
    },
  );
  test(
    'initial native capability fallback keeps the first selected activation',
    () async {
      native.allowL3 = false;
      final feed = await BrightonAndroidFeedSession.open();
      expect(feed.allowL3, isFalse);
      final result = await feed.activate(_entry('a'));
      expect(result?['outcome'], 'committed');
      expect(result?['path'], 'data_only_reprepare');
      expect(native.next, 1);
      await feed.close();
    },
  );
  test('snapshot rejects more than two native sessions', () async {
    final feed = await BrightonAndroidFeedSession.open();
    native.players.addAll({1: '', 2: '', 3: ''});
    await expectLater(feed.snapshot(), throwsStateError);
    await feed.close();
  });
  test(
    'BrightonAndroidFeedPlayback publishes duration on select and surfaces mid-playback errors',
    () async {
      native.keepEventStreamsOpen = true;
      final playback = BrightonAndroidFeedPlayback();
      final entry = _entry('android-err');
      final media = BrightonFeedMedia(
        source: entry.source,
        contentLength: entry.contentLength,
      );
      expect(await playback.select('item-1', media), isTrue);
      expect(playback.progress.value.itemId, 'item-1');
      expect(
        playback.progress.value.duration,
        const Duration(milliseconds: 8000),
      );
      expect(playback.progress.value.error, isNull);

      native.liveStreams[1]!.addError(
        PlatformException(
          code: 'VideoError',
          message: 'mid-playback decode error',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(playback.progress.value.itemId, 'item-1');
      expect(playback.progress.value.error, isNotNull);
      await playback.close();
      playback.dispose();
    },
  );
  test(
    'BrightonAndroidFeedPlayback keeps identity when revisiting item after >8 selections',
    () async {
      final playback = BrightonAndroidFeedPlayback();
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
    'AndroidVideoPlayer skips 1s buffer polling on paused/standby slots and polls only while playing',
    () async {
      native.keepEventStreamsOpen = true;
      final controller = VideoPlayerController.networkUrl(
        Uri.parse('https://cdn.example/standby.mp4'),
      );
      await controller.initialize();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final stream = native.liveStreams[1]!;
      final afterInit = native.bufferPositionCalls[1] ?? 0;
      expect(afterInit, 1);

      // Idle/paused standby slot must not poll repeatedly every 1s.
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(native.bufferPositionCalls[1], afterInit);

      // Active playback starts 1s polling.
      stream.add(wire.IsPlayingStateEvent(isPlaying: true));
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      final whilePlaying = native.bufferPositionCalls[1]!;
      expect(whilePlaying, greaterThan(afterInit));

      // Pausing stops 1s polling again.
      stream.add(wire.IsPlayingStateEvent(isPlaying: false));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final afterPause = native.bufferPositionCalls[1]!;
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(native.bufferPositionCalls[1], afterPause);

      await controller.dispose();
    },
  );
}
