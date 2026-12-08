import 'dart:io';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Remote manifest & subtitle loaders', () {
    test(
      'BrightonHlsManifestLoader loads and parses remote master playlist',
      () async {
        final masterUri = Uri.parse('asset:///cdn/vod/master.m3u8');
        final tracks = await BrightonHlsManifestLoader.load(
          masterUri,
          fetcher: (uri, {headers = const {}}) async => '''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=4500000,RESOLUTION=1920x1080
high.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=1280x720
mid.m3u8
''',
        );

        expect(tracks.length, 3);
        expect(tracks[0].isAuto, isTrue);
        expect(tracks[1].label, '1080P');
        expect(tracks[1].uri.path, '/cdn/vod/high.m3u8');
        expect(tracks[2].label, '720P');
      },
    );

    test(
      'BrightonSubtitleLoader loads and parses remote WebVTT subtitle',
      () async {
        final track = await BrightonSubtitleLoader.loadFromUrl(
          id: 'en',
          label: 'English',
          language: 'en',
          uri: Uri.parse('asset:///cdn/sub/en.vtt'),
          fetcher: (uri, {headers = const {}}) async => '''
WEBVTT

00:01.000 --> 00:03.000
Loaded remotely
''',
        );

        expect(track.id, 'en');
        expect(track.cues.length, 1);
        expect(track.cues.single.text, 'Loaded remotely');
      },
    );
  });

  group('Track selector bottom sheets', () {
    testWidgets('showBrightonQualitySheet returns chosen track', (
      tester,
    ) async {
      final tracks = [
        BrightonQualityTrack(
          id: 'auto',
          label: 'Auto',
          uri: Uri.parse('asset:///master.m3u8'),
          isAuto: true,
        ),
        BrightonQualityTrack(
          id: '1080p',
          label: '1080P',
          uri: Uri.parse('asset:///1080p.m3u8'),
          width: 1920,
          height: 1080,
          bandwidth: 5000000,
        ),
      ];
      BrightonQualityTrack? picked;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  picked = await showBrightonQualitySheet(
                    context,
                    tracks: tracks,
                    selected: tracks.first,
                  );
                },
                child: const Text('Open Quality'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Quality'));
      await tester.pumpAndSettle();
      expect(find.text('1080P'), findsOneWidget);
      await tester.tap(find.text('1080P'));
      await tester.pumpAndSettle();

      expect(picked?.id, '1080p');
    });

    testWidgets(
      'showBrightonSubtitleSheet distinguishes Off vs track selection',
      (tester) async {
        final track = BrightonSubtitleTrack(
          id: 'en',
          label: 'English',
          language: 'en',
          cues: const [
            BrightonSubtitleCue(
              start: Duration(seconds: 1),
              end: Duration(seconds: 3),
              text: 'Hi',
            ),
          ],
        );
        BrightonSubtitleSelection? selection;

        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: ElevatedButton(
                  onPressed: () async {
                    selection = await showBrightonSubtitleSheet(
                      context,
                      tracks: [track],
                      selected: track,
                    );
                  },
                  child: const Text('Open Subtitles'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open Subtitles'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Off'));
        await tester.pumpAndSettle();

        expect(selection, isNotNull);
        expect(selection!.isOff, isTrue);
      },
    );
  });

  group('Cleartext HTTP sensitive-header guard', () {
    test(
      'fetchBrightonRemoteText blocks sensitive headers over non-loopback http unless opted in',
      () async {
        await expectLater(
          fetchBrightonRemoteText(
            Uri.parse('http://cdn.example/master.m3u8'),
            headers: const {'Authorization': 'Bearer secret'},
          ),
          throwsStateError,
        );

        // Passing allowCleartextAuthHeaders: true or targeting loopback passes
        // the cleartext header guard and reaches the HTTP transport (which
        // returns mock HTTP 400 under TestWidgetsFlutterBinding).
        await expectLater(
          fetchBrightonRemoteText(
            Uri.parse('http://127.0.0.1:8080/sub.vtt'),
            headers: const {'Authorization': 'Bearer local-secret'},
          ),
          throwsA(isA<HttpException>()),
        );
        await expectLater(
          fetchBrightonRemoteText(
            Uri.parse('http://cdn.example/master.m3u8'),
            headers: const {'Authorization': 'Bearer secret'},
            allowCleartextAuthHeaders: true,
          ),
          throwsA(isA<HttpException>()),
        );
      },
    );

    test(
      'DartIoRangeTransport blocks sensitive headers over non-loopback http by default',
      () async {
        final blockedTransport = DartIoRangeTransport();
        addTearDown(blockedTransport.close);
        final source = MediaSource(
          key: ResourceKey(
            tenant: 't',
            permissionScope: 's',
            contentId: 'c',
            assetVersion: 'v1',
          ),
          uri: Uri.parse('http://cdn.example/video.mp4'),
          headers: const {'Cookie': 'session=secret'},
        );
        final blockedOp = blockedTransport.open(source, ByteRange(0, 64));
        await expectLater(blockedOp.response, throwsStateError);

        // Opt-in transport bypasses the cleartext guard and proceeds to HTTP.
        final optInTransport = DartIoRangeTransport(
          allowCleartextAuthHeaders: true,
        );
        addTearDown(optInTransport.close);
        final optInOp = optInTransport.open(source, ByteRange(0, 64));
        final response = await optInOp.response;
        expect(response.statusCode, 400);
      },
    );
  });
}
