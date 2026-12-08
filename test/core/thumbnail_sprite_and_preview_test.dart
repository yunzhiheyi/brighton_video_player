import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('BrightonThumbnailSpriteParser & BrightonThumbnailTrack', () {
    test(
      'parses WebVTT sprite sheet with #xywh crop rects and relative URIs',
      () {
        const vtt = '''
WEBVTT

NOTE Thumbnail sprite sheet

00:00.000 --> 00:05.000
sprites/sheet1.jpg#xywh=0,0,160,90

00:05.000 --> 00:10.000
sprites/sheet1.jpg#xywh=160,0,160,90

00:10.000 --> 00:15.000
sprites/frame3.jpg
''';
        final track = BrightonThumbnailTrack.parseWebVtt(
          vtt,
          baseUri: Uri.parse('asset:///cdn/vod/thumbs.vtt'),
        );

        expect(track.cues.length, 3);
        expect(track.cues[0].imageUri.path, '/cdn/vod/sprites/sheet1.jpg');
        expect(track.cues[0].cropRect, const Rect.fromLTWH(0, 0, 160, 90));
        expect(track.cues[1].cropRect, const Rect.fromLTWH(160, 0, 160, 90));
        expect(track.cues[2].imageUri.path, '/cdn/vod/sprites/frame3.jpg');
        expect(track.cues[2].cropRect, isNull);

        expect(
          track.cueAt(const Duration(seconds: 7))?.cropRect,
          const Rect.fromLTWH(160, 0, 160, 90),
        );
        // Past EOF falls back to last cue by default.
        expect(
          track.cueAt(const Duration(seconds: 40))?.imageUri.path,
          '/cdn/vod/sprites/frame3.jpg',
        );
        expect(
          track.cueAt(const Duration(seconds: 40), fallbackToNearest: false),
          isNull,
        );
      },
    );

    test('loads remote WebVTT sprite track via injectable fetcher', () async {
      final track = await BrightonThumbnailTrack.loadFromUrl(
        Uri.parse('asset:///cdn/vod/thumbs.vtt'),
        fetcher: (uri, {headers = const {}}) async => '''
WEBVTT

00:00.000 --> 00:10.000
tile.jpg#xywh=0,0,120,68
''',
      );
      expect(track.cues.length, 1);
      expect(track.cues.single.cropRect, const Rect.fromLTWH(0, 0, 120, 68));
    });
  });

  group('BrightonSeekThumbnailOverlay', () {
    testWidgets('renders matching cue and formatted timestamp when visible', (
      tester,
    ) async {
      final track = BrightonThumbnailTrack.parseWebVtt('''
WEBVTT

00:00.000 --> 00:30.000
sheet.jpg#xywh=0,0,160,90

00:30.000 --> 01:00.000
sheet.jpg#xywh=160,0,160,90
''', baseUri: Uri.parse('asset:///cdn/thumbs.vtt'));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 360,
              height: 200,
              child: BrightonSeekThumbnailOverlay(
                visible: true,
                previewPosition: const Duration(seconds: 42),
                duration: const Duration(seconds: 60),
                track: track,
                thumbnailBuilder: (_, cue) =>
                    Center(child: Text('x=${cue.cropRect?.left.toInt()}')),
              ),
            ),
          ),
        ),
      );

      expect(find.text('x=160'), findsOneWidget);
      expect(find.text('00:42'), findsOneWidget);
    });
  });
}
