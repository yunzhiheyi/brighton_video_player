import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player/src/core/native_player_factory.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

void main() {
  group('BrightonMediaFormat detection & capabilities', () {
    test('infers progressive and adaptive formats from URL extensions', () {
      expect(
        resolveMediaFormat('asset:///assets/clip.mp4'),
        BrightonMediaFormat.mp4,
      );
      expect(
        resolveMediaFormat('asset:///assets/clip.MOV'),
        BrightonMediaFormat.mov,
      );
      expect(
        resolveMediaFormat('asset:///assets/stream/master.m3u8?token=abc'),
        BrightonMediaFormat.hls,
      );
      expect(
        resolveMediaFormat('asset:///assets/stream/manifest.mpd'),
        BrightonMediaFormat.dash,
      );
      expect(
        resolveMediaFormat('asset:///assets/clip.webm'),
        BrightonMediaFormat.webm,
      );
      expect(
        resolveMediaFormat('asset:///assets/clip.mkv'),
        BrightonMediaFormat.mkv,
      );
      expect(
        resolveMediaFormat('asset:///assets/signed-endpoint?id=42'),
        BrightonMediaFormat.other,
      );
    });

    test('explicit declared format overrides extension-less URLs', () {
      final resolved = resolveMediaFormat(
        'asset:///assets/signed-endpoint?id=42',
        declared: BrightonMediaFormat.hls,
      );
      expect(resolved, BrightonMediaFormat.hls);
      expect(resolved.isAdaptiveStream, isTrue);
      expect(resolved.supportsRangeProxy, isFalse);
      expect(resolved.videoFormatHint, VideoFormat.hls);
    });

    test('adaptive streams always bypass single-file proxy routing', () {
      final adapter = _NoopCacheAdapter();
      expect(
        shouldPreferProxyPlayback(
          strategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: adapter,
          sourceUrl: 'asset:///assets/live/master.m3u8',
          headers: const {},
        ),
        isFalse,
      );
      expect(
        shouldPreferProxyPlayback(
          strategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: adapter,
          sourceUrl: 'asset:///assets/video.mov',
          headers: const {},
        ),
        isTrue,
      );
    });
  });

  group('BrightonHlsManifestParser', () {
    test(
      'parses master playlist variants sorted descending with Auto track',
      () {
        const manifest = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2"
360p/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=5200000,RESOLUTION=1920x1080,FRAME-RATE=60.000
1080p/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=1280x720
720p/index.m3u8
''';
        final base = Uri.parse('asset:///cdn/vod/master.m3u8');
        final tracks = BrightonHlsManifestParser.parseMasterPlaylist(
          manifest,
          baseUri: base,
        );

        expect(tracks.length, 4);
        expect(tracks[0].isAuto, isTrue);
        expect(tracks[0].label, 'Auto');
        expect(tracks[0].uri, base);

        expect(tracks[1].label, '1080P');
        expect(tracks[1].height, 1080);
        expect(tracks[1].frameRate, 60.0);
        expect(tracks[1].uri.path, '/cdn/vod/1080p/index.m3u8');

        expect(tracks[2].label, '720P');
        expect(tracks[3].label, '360P');
        expect(tracks[3].codecs, 'avc1.4d401e,mp4a.40.2');
      },
    );

    test('returns empty list for media playlists without STREAM-INF', () {
      const mediaPlaylist = '''
#EXTM3U
#EXT-X-TARGETDURATION:6
#EXTINF:6.0,
seg0.ts
#EXT-X-ENDLIST
''';
      final tracks = BrightonHlsManifestParser.parseMasterPlaylist(
        mediaPlaylist,
        baseUri: Uri.parse('asset:///cdn/vod/720p.m3u8'),
      );
      expect(tracks, isEmpty);
    });
  });
}

class _NoopCacheAdapter implements VideoCacheAdapter {
  @override
  Future<void> downloadInBackground(
    String original, {
    Map<String, String>? headers,
  }) async {}

  @override
  Future<void> init() async {}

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
  Future<void> removeCache(String original, {bool singleFile = false}) async {}

  @override
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  }) async => Uri.parse(original);
}
