import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

class _NoopCache implements VideoCacheAdapter {
  @override
  Future<void> init() async {}

  @override
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  }) async => Uri.parse(original);

  @override
  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  }) async => false;

  @override
  Future<void> preCache(
    String original, {
    Map<String, String>? headers,
    bool downloadNow = true,
  }) async {}

  @override
  Future<void> downloadInBackground(
    String original, {
    Map<String, String>? headers,
  }) async {}

  @override
  Future<void> removeCache(String original, {bool singleFile = false}) async {}
}

class _FakeTrackPlayer extends VideoPlayerController {
  _FakeTrackPlayer(
    super.uri, {
    this.videoTracksSupported = true,
    this.videoTracks = const [],
    this.audioTracks = const [],
  }) : super.networkUrl();

  final bool videoTracksSupported;
  final List<VideoTrack> videoTracks;
  final List<VideoAudioTrack> audioTracks;

  final List<VideoTrack?> selectedVideoTracks = [];
  final List<String> selectedAudioTrackIds = [];
  int disposeCalls = 0;

  @override
  Future<void> initialize() async {
    value = const VideoPlayerValue(
      duration: Duration(seconds: 60),
      isInitialized: true,
      size: Size(1920, 1080),
    );
  }

  @override
  Future<void> play() async => value = value.copyWith(isPlaying: true);

  @override
  Future<void> pause() async => value = value.copyWith(isPlaying: false);

  @override
  Future<void> setVolume(double volume) async =>
      value = value.copyWith(volume: volume);

  @override
  Future<void> setPlaybackSpeed(double speed) async =>
      value = value.copyWith(playbackSpeed: speed);

  @override
  Future<void> setLooping(bool looping) async =>
      value = value.copyWith(isLooping: looping);

  @override
  Future<void> seekTo(Duration position) async =>
      value = value.copyWith(position: position);

  @override
  bool isVideoTrackSupportAvailable() => videoTracksSupported;

  @override
  Future<List<VideoTrack>> getVideoTracks() async => videoTracks;

  @override
  Future<void> selectVideoTrack(VideoTrack? track) async {
    selectedVideoTracks.add(track);
  }

  @override
  bool isAudioTrackSupportAvailable() => true;

  @override
  Future<List<VideoAudioTrack>> getAudioTracks() async => audioTracks;

  @override
  Future<void> selectAudioTrack(String trackId) async {
    selectedAudioTrackIds.add(trackId);
    for (var i = 0; i < audioTracks.length; i++) {
      final t = audioTracks[i];
      audioTracks[i] = VideoAudioTrack(
        id: t.id,
        label: t.label,
        language: t.language,
        isSelected: t.id == trackId,
        bitrate: t.bitrate,
        sampleRate: t.sampleRate,
        channelCount: t.channelCount,
        codec: t.codec,
      );
    }
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    await super.dispose();
  }
}

void main() {
  test(
    'switchQuality selects native HLS track and Auto in-place without reopening player',
    () async {
      final created = <_FakeTrackPlayer>[];
      final nativeTracks = [
        const VideoTrack(
          id: '0_1',
          label: '720p',
          width: 1280,
          height: 720,
          bitrate: 2400000,
          isSelected: false,
        ),
        const VideoTrack(
          id: '0_0',
          label: '1080p',
          width: 1920,
          height: 1080,
          bitrate: 5200000,
          isSelected: true,
        ),
      ];
      final audioTracks = [
        const VideoAudioTrack(
          id: '1_0',
          label: 'English',
          language: 'en',
          isSelected: true,
        ),
        const VideoAudioTrack(
          id: '1_1',
          label: '中文配音',
          language: 'zh',
          isSelected: false,
        ),
      ];

      final controller = BrightonVideoController(
        sourceUrl: 'https://cdn.example/master.m3u8',
        playbackStrategy: BrightonPlaybackStrategy.directOnly,
        cacheAdapter: _NoopCache(),
        playerFactory: (uri, headers, viewType) {
          final player = _FakeTrackPlayer(
            uri,
            videoTracks: nativeTracks,
            audioTracks: audioTracks,
          );
          created.add(player);
          return player;
        },
      );
      addTearDown(controller.close);

      await controller.initialize();
      expect(created, hasLength(1));
      expect(controller.isNativeVideoTrackSelectionSupported, isTrue);
      expect(controller.isNativeAudioTrackSelectionSupported, isTrue);

      final qualities = await controller.getNativeQualityTracks();
      expect(qualities.map((t) => t.id), ['auto', '0_0', '0_1']);

      // Switch to 720p in-place (no new player created).
      await controller.switchQuality(qualities[2]);
      expect(created, hasLength(1));
      expect(created.single.disposeCalls, 0);
      expect(created.single.selectedVideoTracks.single?.id, '0_1');
      expect(controller.activeQualityTrack?.id, '0_1');

      // Switch back to Auto in-place (`selectVideoTrack(null)`).
      await controller.switchQuality(qualities.first);
      expect(created, hasLength(1));
      expect(created.single.selectedVideoTracks, hasLength(2));
      expect(created.single.selectedVideoTracks.last, isNull);
      expect(controller.activeQualityTrack?.isAuto, isTrue);

      // Matching parsed manifest variant against native tracks also runs in-place.
      final parsed720 = BrightonQualityTrack(
        id: '720_2400000',
        label: '720P',
        uri: Uri.parse('https://cdn.example/720p.m3u8'),
        width: 1280,
        height: 720,
        bandwidth: 2400000,
      );
      await controller.switchQuality(parsed720);
      expect(created, hasLength(1));
      expect(created.single.selectedVideoTracks.last?.id, '0_1');

      // Audio tracks stay intact and switch in-place.
      final audios = await controller.getAudioTracks();
      expect(audios.map((a) => a.id), ['1_0', '1_1']);
      expect(controller.activeAudioTrack?.id, '1_0');
      expect(await controller.selectAudioTrack('1_1'), isTrue);
      expect(created.single.selectedAudioTrackIds, ['1_1']);
      expect(controller.activeAudioTrack?.id, '1_1');
    },
  );

  test(
    'switchQuality falls back to reopening URL when native track selection is unavailable',
    () async {
      final createdUris = <Uri>[];
      final controller = BrightonVideoController(
        sourceUrl: 'https://cdn.example/1080p.mp4',
        playbackStrategy: BrightonPlaybackStrategy.directOnly,
        cacheAdapter: _NoopCache(),
        playerFactory: (uri, headers, viewType) {
          createdUris.add(uri);
          return _FakeTrackPlayer(uri, videoTracksSupported: false);
        },
      );
      addTearDown(controller.close);

      await controller.initialize();
      expect(controller.isNativeVideoTrackSelectionSupported, isFalse);

      final track720 = BrightonQualityTrack(
        id: '720p',
        label: '720P',
        uri: Uri.parse('https://cdn.example/720p.mp4'),
      );
      await controller.switchQuality(track720);
      expect(createdUris, [
        Uri.parse('https://cdn.example/1080p.mp4'),
        Uri.parse('https://cdn.example/720p.mp4'),
      ]);
      expect(controller.activeQualityTrack?.id, '720p');
    },
  );

  testWidgets('showBrightonAudioTrackSheet returns chosen audio track', (
    tester,
  ) async {
    const tracks = [
      BrightonAudioTrack(
        id: '1_0',
        label: 'English',
        language: 'en',
        bitrate: 128000,
        codec: 'aac',
        isSelected: true,
      ),
      BrightonAudioTrack(
        id: '1_1',
        label: 'Japanese',
        language: 'ja',
        bitrate: 192000,
      ),
    ];
    BrightonAudioTrack? picked;

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () async {
                picked = await showBrightonAudioTrackSheet(
                  context,
                  tracks: tracks,
                  selected: tracks.first,
                );
              },
              child: const Text('Open Audio'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open Audio'));
    await tester.pumpAndSettle();
    expect(find.text('Japanese'), findsOneWidget);
    await tester.tap(find.text('Japanese'));
    await tester.pumpAndSettle();
    expect(picked?.id, '1_1');
  });
}
