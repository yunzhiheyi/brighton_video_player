import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('BrightonSubtitleParser', () {
    test('parses SRT with BOM, comma ms, multi-line text, and HTML tags', () {
      const srt =
          '\uFEFF1\r\n'
          '00:00:01,500 --> 00:00:04,250\r\n'
          '<i>Hello</i> &amp; welcome\r\n'
          'Second line\r\n\r\n'
          '2\r\n'
          '00:00:05,000 --> 00:00:08,000\r\n'
          '<b>Brighton</b> Player\r\n';

      final cues = BrightonSubtitleParser.parseSrt(srt);
      expect(cues.length, 2);
      expect(cues[0].start, const Duration(milliseconds: 1500));
      expect(cues[0].end, const Duration(milliseconds: 4250));
      expect(cues[0].text, 'Hello & welcome\nSecond line');
      expect(cues[1].start, const Duration(seconds: 5));
      expect(cues[1].text, 'Brighton Player');
    });

    test(
      'parses WebVTT with header, NOTE blocks, short timestamps, and cue settings',
      () {
        const vtt = '''
WEBVTT

NOTE This is a comment block that should be ignored.

00:02.000 --> 00:05.500 align:middle line:90%
<c.yellow>First cue</c>

intro-2
00:01:02.100 --> 00:01:05.000
Long timestamp cue
''';

        final track = BrightonSubtitleTrack.parse(
          id: 'en',
          label: 'English',
          language: 'en',
          content: vtt,
        );
        expect(track.cues.length, 2);
        expect(track.cues[0].start, const Duration(seconds: 2));
        expect(track.cues[0].end, const Duration(milliseconds: 5500));
        expect(track.cues[0].text, 'First cue');
        expect(
          track.cues[1].start,
          const Duration(minutes: 1, seconds: 2, milliseconds: 100),
        );
        expect(
          track.activeCuesAt(const Duration(seconds: 3)).single.text,
          'First cue',
        );
        expect(track.activeCuesAt(const Duration(milliseconds: 5500)), isEmpty);
      },
    );
  });

  group('BrightonSubtitleOverlay', () {
    testWidgets(
      'renders active cues, reacts to position & offset, and hides when invisible',
      (tester) async {
        final controller = _SubtitleStubController();
        final track = BrightonSubtitleTrack.parse(
          id: 'zh',
          label: '中文',
          content: '''
WEBVTT

00:01.000 --> 00:04.000
欢迎使用 Brighton 播放器
''',
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonSubtitleOverlay(
                controller: controller,
                track: track,
                visible: true,
              ),
            ),
          ),
        );

        expect(find.text('欢迎使用 Brighton 播放器'), findsNothing);

        controller.setFakePosition(const Duration(seconds: 2));
        await tester.pumpAndSettle();
        expect(find.text('欢迎使用 Brighton 播放器'), findsOneWidget);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonSubtitleOverlay(
                controller: controller,
                track: track,
                visible: true,
                offset: const Duration(seconds: 3),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('欢迎使用 Brighton 播放器'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
      },
    );
  });
}

class _SubtitleStubController extends BrightonVideoController {
  _SubtitleStubController()
    : super(sourceUrl: 'asset:///assets/subtitle_demo.mp4');

  Duration _fakePosition = Duration.zero;

  @override
  Duration get position => _fakePosition;

  void setFakePosition(Duration pos) {
    _fakePosition = pos;
    notifyListeners();
  }
}
